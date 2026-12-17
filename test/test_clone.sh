#!/usr/bin/env bash
# Unit test for vera create --clone: pull and push between two vera nodes,
# every refusal before anything is copied, the clone marker, the reset at
# the first mount, and the vera sync / vera delete / vera clean handling of
# a marker.
#
# Two canonical temp homes stand in for this machine and the peer. The ssh
# mock evaluates the remote command with sh under the peer's home, so the
# quoting of what vera sends is exercised rather than string-matched. A
# mock container file is a tar archive that the veracrypt mock unpacks at
# mount, so the block copy carries real bytes, including the source's
# .unison. Never touches real containers, real homes or any host.
#
# COVERS: create.container
# COVERS: create.clone

set -u

# make test runs each test with `sh`, which is bash in POSIX mode and cannot
# parse lib/common.sh (process substitution). Re-run as plain bash.
case ":${SHELLOPTS:-}:" in
  *:posix:*) exec bash "$0" "$@" ;;
esac

usage() {
  cat <<EOF
Usage: $0 [-h|--help]
  Unit test for vera create --clone (pull and push), the clone marker,
  the reset at the first vera mount, and how vera sync, vera delete and
  vera clean treat a marker. Mocked veracrypt, ssh, rsync and sudo.
  Example: $0
EOF
}
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1

FAILED=0
fail() { echo "Test failed: $*"; FAILED=1; }
pass() { echo "  ok: $*"; }

T=$(cd "$(mktemp -d /tmp/clone_test.XXXX)" && pwd -P)
trap 'rm -rf "$T"' EXIT

L="$T/local"         # this machine's home
R="$T/remote"        # the peer's home
BIN="$T/bin"         # on PATH for both sides
RBIN="$T/rbin"       # on the peer's PATH only
SSH_LOG="$T/ssh.log"
RSYNC_LOG="$T/rsync.log"
mkdir -p "$BIN" "$RBIN"

# veracrypt: a container file is a tar archive; --mount unpacks it at the
# mount point and records the mount in $HOME/.vcmock, which --list reads.
cat > "$BIN/veracrypt" <<'MOCK'
#!/usr/bin/env bash
state="$HOME/.vcmock"
case " $* " in
  *" --list "*)
    n=1
    if [ -f "$state" ]; then
      while read -r f mp; do echo "$n: $f /dev/disk$n $mp"; n=$((n + 1)); done < "$state"
    fi
    exit 0 ;;
  *" --mount "*)
    [ "${MOCK_MOUNT_FAIL:-0}" = 1 ] && { echo "Error: Operation failed due to one or more of the following: incorrect password" >&2; exit 1; }
    seen=0; f=""; mp=""
    for a in "$@"; do
      if [ "$seen" = 1 ] && [ "${a#-}" = "$a" ]; then
        if [ -z "$f" ]; then f="$a"; else mp="$a"; break; fi
      fi
      [ "$a" = --mount ] && seen=1
    done
    mkdir -p "$mp" && tar -xf "$f" -C "$mp" || exit 1
    echo "$f $mp" >> "$state"
    exit 0 ;;
  *" --dismount "*) exit 0 ;;
esac
exit 0
MOCK

# ssh: -G for canonicalization; otherwise run the command under the peer's
# home with sh, as a login shell would.
cat > "$BIN/ssh" <<MOCK
#!/usr/bin/env bash
if [ "\${1:-}" = -G ]; then echo "user u"; echo "hostname \$2"; echo "port 22"; exit 0; fi
[ "\${MOCK_SSH_DOWN:-0}" = 1 ] && exit 255
while [ \$# -gt 0 ]; do
  case "\$1" in -o) shift 2 ;; -*) shift ;; *) break ;; esac
done
shift   # the host
printf '%s\n' "\$*" >> "$SSH_LOG"
HOME="$R" PATH="$RBIN:$BIN:\$PATH" exec sh -c "\$*"
MOCK

# rsync: the last two arguments are source and destination; host:path is
# relative to the peer's home. Knobs: MOCK_RSYNC_FAIL=N fails the first N
# attempts after writing a partial file; MOCK_RSYNC_CORRUPT=1 appends a byte.
cat > "$BIN/rsync" <<MOCK
#!/usr/bin/env bash
src=""; dst=""
for a in "\$@"; do src="\$dst"; dst="\$a"; done
map() { case "\$1" in *:*) printf '%s\n' "$R/\${1#*:}" ;; *) printf '%s\n' "\$1" ;; esac; }
s=\$(map "\$src"); d=\$(map "\$dst")
echo "rsync \$*" >> "$RSYNC_LOG"
n=\$(cat "$T/rsync.count" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" > "$T/rsync.count"
if [ "\$n" -le "\${MOCK_RSYNC_FAIL:-0}" ]; then head -c 7 "\$s" > "\$d"; exit 23; fi
cp "\$s" "\$d" || exit 23
[ "\${MOCK_RSYNC_CORRUPT:-0}" = 1 ] && printf x >> "\$d"
exit 0
MOCK

# df: MOCK_DF_FREE_KB pins the free space both sides report.
cat > "$BIN/df" <<'MOCK'
#!/usr/bin/env bash
if [ -n "${MOCK_DF_FREE_KB:-}" ]; then
  echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
  echo "/dev/mock 100 0 $MOCK_DF_FREE_KB 0% /"
  exit 0
fi
exec /bin/df "$@"
MOCK

printf '#!/usr/bin/env bash\nexec "$@"\n' > "$BIN/sudo"

# The peer's vera: --version, and create --help with or without --clone.
cat > "$RBIN/vera" <<'MOCK'
#!/usr/bin/env bash
case "${1:-}" in
  --version) echo "${MOCK_PEER_VERSION:-v3.4.0}" ;;
esac
MOCK
cat > "$RBIN/uname" <<'MOCK'
#!/usr/bin/env bash
[ -n "${MOCK_PEER_OS:-}" ] && { echo "$MOCK_PEER_OS"; exit 0; }
exec /usr/bin/uname "$@"
MOCK
chmod +x "$BIN"/* "$RBIN"/*

# A mock container for <name> in <home>/volume/<name>.hc: a tar of the
# internal dir and a .unison holding the source's archives.
make_container() {  # <home> <name>
  local w="$T/build.$2"
  rm -rf "$w"; mkdir -p "$w/$2" "$w/.unison" "$1/volume"
  echo "content of $2" > "$w/$2/file.txt"
  : > "$w/.unison/ar1111source"
  : > "$w/.unison/fp1111source"
  tar -cf "$1/volume/$2.hc" -C "$w" "$2" .unison
  rm -rf "$w"
}

setup() {
  rm -rf "$L" "$R"
  mkdir -p "$L/volume" "$R/volume"
  make_container "$R" box
  make_container "$L" kit
  : > "$SSH_LOG"; : > "$RSYNC_LOG"; rm -f "$T/rsync.count"
}

run_create() {
  PATH="$BIN:$PATH" HOME="$L" VERA_PASSWORD=pw "$PROJECT_ROOT/bin/create_veracrypt.sh" "$@" 2>&1 </dev/null
}
run_mount_at() {  # <home> [args]
  local h="$1"; shift
  PATH="$BIN:$PATH" HOME="$h" VERA_PASSWORD=pw "$PROJECT_ROOT/bin/mount_veracrypt.sh" --stdin "$@" 2>&1 <<< "pw"
}
sha() { shasum -a 256 "$1" | awk '{ print $1 }'; }
nothing_copied() {  # <dir> <name>: no container, partial or marker for <name>
  [ -z "$(ls -A "$1" 2>/dev/null | grep -E "^($2(\\.hc)?|\\.$2\\.vera-(partial|clone))\$")" ]
}

expect_refusal() {  # <what> <pattern> <create args...>
  local what="$1" pat="$2" out rc
  shift 2
  out=$(run_create "$@"); rc=$?
  if [ "$rc" -ne 0 ] && grep -qF -- "$pat" <<< "$out" && ! [ -s "$RSYNC_LOG" ]; then
    pass "$what: refused before any copy"
  else
    fail "$what: rc=$rc, expected '$pat'"; echo "$out"
  fi
}

#############################################################################
echo "1. pull: copied, verified, mounted, pair state reset, linked"
#############################################################################
setup
src_sha=$(sha "$R/volume/box.hc")
out=$(run_create --clone peer:box); rc=$?
if [ "$rc" -eq 0 ] && [ "$(sha "$L/volume/box.hc")" = "$src_sha" ]; then
  pass "pull: exit 0, the copy matches the source"
else
  fail "pull: rc=$rc"; echo "$out"
fi
[ "$(readlink "$L/box")" = "$L/mount/box/box" ] && pass "pull: ~/box links to the internal dir" || fail "pull: link is '$(readlink "$L/box")'"
[ -d "$L/mount/box/.unison" ] && [ -z "$(ls -A "$L/mount/box/.unison")" ] && pass "pull: copied .unison emptied" || fail "pull: .unison not empty: $(ls -A "$L/mount/box/.unison" 2>&1)"
[ -f "$L/mount/box/box/file.txt" ] && pass "pull: content intact" || fail "pull: content missing"
[ ! -e "$L/volume/.box.vera-clone" ] && [ ! -e "$L/volume/.box.vera-partial" ] && pass "pull: no marker, no partial left" || fail "pull: leftovers: $(ls -A "$L/volume")"
[ "$(sha "$R/volume/box.hc")" = "$src_sha" ] && [ ! -e "$R/volume/.box.vera-clone" ] && pass "pull: source unchanged, unmarked" || fail "pull: source changed"
grep -qF "shares the source's master key" <<< "$out" && pass "pull: states the shared master key" || fail "pull: no master-key line"
grep -qF -- "rsync" "$RSYNC_LOG" && grep -qF -- "--partial" "$RSYNC_LOG" && pass "pull: rsync --partial" || fail "pull: rsync not --partial"

#############################################################################
echo "2. pull --dry-run: every check, the plan, nothing changed"
#############################################################################
setup
out=$(run_create --clone peer:box --dry-run); rc=$?
if [ "$rc" -eq 0 ] && grep -qF "Dry run: nothing was changed." <<< "$out" && grep -qF "reset    empty" <<< "$out" \
   && nothing_copied "$L/volume" box && [ ! -e "$L/box" ] && ! [ -s "$RSYNC_LOG" ] && grep -qF 'uname -s' "$SSH_LOG"; then
  pass "--dry-run: probes the peer, prints the plan, changes nothing"
else
  fail "--dry-run: rc=$rc"; echo "$out"
fi

#############################################################################
echo "3. pull refusals"
#############################################################################
setup; echo "$R/volume/box.hc $R/mount/box" > "$R/.vcmock"
expect_refusal "source mounted on the peer" "is mounted on peer" --clone peer:box
out=$(run_create --clone peer:box); grep -qF "vera unmount (on peer)" <<< "$out" && pass "names vera unmount on the peer" || fail "no unmount hint: $out"
setup; expect_refusal "no such container on the peer" "No container named 'nosuch'" --clone peer:nosuch
setup; make_container "$L" box; expect_refusal "container already here" "already exists on this machine" --clone peer:box
setup; mkdir -p "$L/box"; expect_refusal "~/box a real directory" "already exists; the clone's link needs that name" --clone peer:box
setup; ln -s "$L/mount/box/box" "$L/box"; expect_refusal "~/box a leftover link of ours" "vera clean" --clone peer:box
setup; ln -s "$T/elsewhere" "$L/box"; expect_refusal "~/box a foreign link" "is a link to '$T/elsewhere'" --clone peer:box
setup; mkdir -p "$L/mount/box"; : > "$L/mount/box/stray"; expect_refusal "~/mount/box not empty" "~/mount/box on this machine exists and is not empty" --clone peer:box
setup; MOCK_DF_FREE_KB=1 expect_refusal "not enough free space here" "Not enough free space" --clone peer:box
setup; MOCK_PEER_OS=Linux expect_refusal "peer not macOS" "is not macOS (Linux)" --clone peer:box
setup; MOCK_PEER_VERSION=v3.3.0 expect_refusal "peer vera v3.3.0" "is 'v3.3.0'; clone needs v3.4.0 or later" --clone peer:box
setup; MOCK_PEER_VERSION=dev-abc123 expect_refusal "peer vera unstamped dev build" "is 'dev-abc123'; clone needs v3.4.0" --clone peer:box
setup; VERA_REMOTE_VERA=/nonexistent/vera expect_refusal "no vera on the peer" "('/nonexistent/vera') is 'not found'" --clone peer:box
setup
out=$(MOCK_PEER_VERSION=v3.10.0 run_create --clone peer:box --dry-run); rc=$?
[ "$rc" -eq 0 ] && pass "peer vera v3.10.0 accepted (numeric, not string, compare)" || { fail "v3.10.0: rc=$rc"; echo "$out"; }
setup; MOCK_SSH_DOWN=1 expect_refusal "peer unreachable" "Could not reach peer" --clone peer:box

#############################################################################
echo "4. argument refusals"
#############################################################################
setup
expect_refusal "positional name differs" "keeps its source's name ('box')" --clone peer:box other
expect_refusal "name with ';'" "may hold only letters" --clone 'peer:b;x'
expect_refusal "name with '.'" "may hold only letters" --clone peer:b.x
expect_refusal "state vault" "never synced and never cloned" --clone peer:vera-state
expect_refusal "host starting with '-'" "is not a host" --clone '-oProxyCommand=x:box'
expect_refusal "host with a space" "is not a host" --clone 'pe er:box'
expect_refusal "-s with --clone" "-s does not apply to --clone" -s 1G --clone peer:box
expect_refusal "--from with --clone" "--from and --clone cannot be combined" --from "$T" --clone peer:box
expect_refusal "--vault with --clone" "never cloned" --vault --clone peer:box
expect_refusal "--on without --clone" "--on <host>: needs --clone <name>" --on peer: box
expect_refusal "pull with --on" "takes no --on" --clone peer:box --on other:
expect_refusal "push without --on" "needs a destination" --clone kit
expect_refusal "--on with a path" "takes no path after the ':'" --clone kit --on peer:/tmp
expect_refusal "--on an SSD that is not attached" "No SSD named 'mySSD' is attached" --clone kit --on mySSD
expect_refusal "--stdin on a push" "--stdin does not apply to a push" --clone kit --on peer: --stdin
expect_refusal "--replace with --clone" "apply only with --from" --replace --clone peer:box
expect_refusal "--unmount with --clone" "--unmount does not apply to --clone" --unmount --clone peer:box

#############################################################################
echo "5. pull: interrupted or corrupt copy leaves nothing at the final name"
#############################################################################
setup
out=$(MOCK_RSYNC_FAIL=99 run_create --clone peer:box); rc=$?
if [ "$rc" -ne 0 ] && nothing_copied "$L/volume" box && grep -qF "The source was not changed." <<< "$out" \
   && [ "$(grep -c '^rsync' "$RSYNC_LOG")" -eq 3 ]; then
  pass "rsync keeps failing: three attempts, partial removed, no container placed"
else
  fail "rsync failure: rc=$rc, volume: $(ls -A "$L/volume")"; echo "$out"
fi
setup
out=$(MOCK_RSYNC_FAIL=1 run_create --clone peer:box); rc=$?
[ "$rc" -eq 0 ] && grep -qF "resuming (attempt 2 of 3)" <<< "$out" && [ -f "$L/volume/box.hc" ] \
  && pass "one dropped attempt: resumed and finished" || { fail "resume: rc=$rc"; echo "$out"; }
setup
out=$(MOCK_RSYNC_CORRUPT=1 run_create --clone peer:box); rc=$?
[ "$rc" -ne 0 ] && grep -qF "does not match the source" <<< "$out" && nothing_copied "$L/volume" box \
  && pass "sha256 mismatch: refused, partial removed" || { fail "corrupt: rc=$rc"; echo "$out"; }

#############################################################################
echo "6. pull whose mount fails: the copy stays, marked; vera mount finishes it"
#############################################################################
setup
out=$(MOCK_MOUNT_FAIL=1 run_create --clone peer:box); rc=$?
if [ "$rc" -ne 0 ] && [ -f "$L/volume/box.hc" ] && [ -f "$L/volume/.box.vera-clone" ] \
   && grep -qF "run 'vera mount'" <<< "$out" && [ ! -e "$L/box" ]; then
  pass "mount failed: verified copy kept with its marker, operator told to run vera mount"
else
  fail "mount failure: rc=$rc"; echo "$out"
fi
out=$(run_mount_at "$L"); rc=$?
if [ ! -e "$L/volume/.box.vera-clone" ] && [ -z "$(ls -A "$L/mount/box/.unison")" ] \
   && [ "$(readlink "$L/box")" = "$L/mount/box/box" ] && grep -qF "is a clone" <<< "$out"; then
  pass "vera mount: reset the pair state, removed the marker, linked"
else
  fail "vera mount after failed pull: rc=$rc"; echo "$out"
fi

#############################################################################
echo "7. push: copied, verified, marked; nothing mounted"
#############################################################################
setup
src_sha=$(sha "$L/volume/kit.hc")
out=$(run_create --clone kit --on peer:); rc=$?
if [ "$rc" -eq 0 ] && [ "$(sha "$R/volume/kit.hc")" = "$src_sha" ] && [ -f "$R/volume/.kit.vera-clone" ] \
   && [ ! -e "$R/volume/.kit.vera-partial" ] && [ ! -e "$R/.vcmock" ] && [ ! -e "$L/.vcmock" ]; then
  pass "push: copy matches, marker written, no partial, nothing mounted"
else
  fail "push: rc=$rc, peer volume: $(ls -A "$R/volume")"; echo "$out"
fi
grep -qF "run 'vera mount' on peer" <<< "$out" && grep -qF "vera sync -r peer" <<< "$out" \
  && pass "push: says to run vera mount on the peer, then vera sync -r" || fail "push: next steps missing"
[ "$(sha "$L/volume/kit.hc")" = "$src_sha" ] && pass "push: source unchanged" || fail "push: source changed"

out=$(run_mount_at "$R"); rc=$?
if [ ! -e "$R/volume/.kit.vera-clone" ] && [ -z "$(ls -A "$R/mount/kit/.unison")" ] \
   && [ "$(readlink "$R/kit")" = "$R/mount/kit/kit" ]; then
  pass "first vera mount on the peer: pair state reset, marker removed, linked"
else
  fail "peer mount: rc=$rc"; echo "$out"
fi

#############################################################################
echo "8. push refusals and failures"
#############################################################################
setup; echo "$L/volume/kit.hc $L/mount/kit" > "$L/.vcmock"
expect_refusal "push of a mounted container" "is mounted on this machine" --clone kit --on peer:
setup; make_container "$R" kit; expect_refusal "peer already has it" "already exists on peer" --clone kit --on peer:
setup; mkdir -p "$R/kit"; expect_refusal "peer ~/kit occupied" "~/kit already exists on peer" --clone kit --on peer:
setup; ln -s /nowhere "$R/kit"; expect_refusal "peer ~/kit a link" "~/kit on peer is a link to '/nowhere'" --clone kit --on peer:
setup; mkdir -p "$R/mount/kit"; : > "$R/mount/kit/x"; expect_refusal "peer ~/mount/kit not empty" "~/mount/kit on peer exists and is not empty" --clone kit --on peer:
setup; expect_refusal "push of a missing container" "No container named 'nope' in ~/volume on this machine" --clone nope --on peer:
setup
out=$(MOCK_RSYNC_FAIL=99 run_create --clone kit --on peer:); rc=$?
[ "$rc" -ne 0 ] && nothing_copied "$R/volume" kit && pass "push, rsync failing: partial on the peer removed" || { fail "push rsync fail: rc=$rc, peer: $(ls -A "$R/volume")"; echo "$out"; }
setup
out=$(MOCK_RSYNC_CORRUPT=1 run_create --clone kit --on peer:); rc=$?
[ "$rc" -ne 0 ] && nothing_copied "$R/volume" kit && grep -qF "does not match" <<< "$out" \
  && pass "push, sha256 mismatch: partial on the peer removed, nothing placed" || { fail "push corrupt: rc=$rc"; echo "$out"; }

#############################################################################
echo "9. vera mount leaves a marker alone when the mount fails"
#############################################################################
setup
cp "$R/volume/box.hc" "$L/volume/box.hc"; : > "$L/volume/.box.vera-clone"
mkdir -p "$L/mount/box/.unison"; : > "$L/mount/box/.unison/plain-sentinel"
out=$(MOCK_MOUNT_FAIL=1 run_mount_at "$L")
[ -f "$L/volume/.box.vera-clone" ] && [ -f "$L/mount/box/.unison/plain-sentinel" ] \
  && pass "failed mount: marker kept, plaintext mount dir untouched" || { fail "failed mount touched state"; echo "$out"; }

#############################################################################
echo "10. vera delete removes a marker with its container; vera clean a stray one"
#############################################################################
setup
cp "$R/volume/box.hc" "$L/volume/box.hc"; : > "$L/volume/.box.vera-clone"
out=$(printf 'box\n' | PATH="$BIN:$PATH" HOME="$L" "$PROJECT_ROOT/bin/delete_veracrypt.sh" box 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ ! -e "$L/volume/box.hc" ] && [ ! -e "$L/volume/.box.vera-clone" ] \
  && pass "vera delete: container and marker removed" || { fail "delete: rc=$rc, volume: $(ls -A "$L/volume")"; echo "$out"; }
setup
: > "$L/volume/.gone.vera-clone"; : > "$L/volume/.kit.vera-clone"
out=$(PATH="$BIN:$PATH" HOME="$L" "$PROJECT_ROOT/bin/clean_state.sh" --dry-run 2>&1); rc=$?
grep -qF "$L/volume/.gone.vera-clone" <<< "$out" && grep -qF "clone marker for 'gone'" <<< "$out" \
  && ! grep -qF ".kit.vera-clone" <<< "$out" \
  && pass "vera clean: a marker whose container is gone is dead; a live one is not listed" \
  || { fail "clean --dry-run: rc=$rc"; echo "$out"; }

#############################################################################
echo "11. vera sync refuses a marked clone, here or on the peer"
#############################################################################
cat > "$BIN/dscl" <<MOCK
#!/usr/bin/env bash
echo "NFSHomeDirectory: \$HOME"
MOCK
cat > "$BIN/unison" <<'MOCK'
#!/usr/bin/env bash
case "${1:-}" in -version) echo "unison version 2.54.0 (ocaml 5.4.1)" ;; *) exit 0 ;; esac
MOCK
chmod +x "$BIN/dscl" "$BIN/unison"
sync_setup() {  # both sides: kit mounted and linked with a state dir, a mounted vault
  local h
  setup
  for h in "$L" "$R"; do
    mkdir -p "$h/mount/kit/kit" "$h/mount/kit/.unison" "$h/mount/vera-state/vera-state" "$h/mount/vera-state/.unison"
    : > "$h/volume/kit.hc"; : > "$h/volume/vera-state.hc"
    ln -s "$h/mount/kit/kit" "$h/kit"
    ln -s "$h/mount/vera-state/vera-state" "$h/vera-state"
    printf '%s\n' "$h/volume/kit.hc $h/mount/kit" "$h/volume/vera-state.hc $h/mount/vera-state" > "$h/.vcmock"
  done
  rm -f "$L/volume/box.hc" "$R/volume/box.hc"
}
run_sync() {
  PATH="$BIN:$PATH" HOME="$L" env -u UNISON "$PROJECT_ROOT/bin/sync_volumes.sh" --dry-run -a -r peer 2>&1 </dev/null
}
summary_kit() { sed -n '/^Per-repository outcomes:/,$p' <<< "$1" | grep -E '  kit$' || true; }
sync_setup
out=$(run_sync); rc=$?
if summary_kit "$out" | grep -qF "dry-run"; then
  pass "sync baseline: kit would sync with no marker"
else
  fail "sync baseline: rc=$rc"; echo "$out"
fi
sync_setup; : > "$L/volume/.kit.vera-clone"
out=$(run_sync); rc=$?
if [ "$rc" -ne 0 ] && summary_kit "$out" | grep -qF "refused: clone not reset (run vera mount)" && ! grep -q 'Would run.*unison vera-sync' <<< "$out"; then
  pass "marker here: refused, listed, exit non-zero, no unison run"
else
  fail "local marker: rc=$rc"; echo "$out"
fi
sync_setup; : > "$R/volume/.kit.vera-clone"
out=$(run_sync); rc=$?
if [ "$rc" -ne 0 ] && summary_kit "$out" | grep -qF "refused: clone not reset on peer (run vera mount there)"; then
  pass "marker on the peer: refused naming the peer, exit non-zero"
else
  fail "peer marker: rc=$rc"; echo "$out"
fi

#############################################################################
echo "12. onto an attached SSD: copied, verified, marked; mount resets; sync refuses until then"
#############################################################################
# The SSD lives under a stand-in /Volumes. cp is wrapped so a copy can fail
# part way (MOCK_CP_FAIL=1 writes a few bytes, then fails) or come out
# different (MOCK_CP_CORRUPT=1).
VOLS="$T/Volumes"
cat > "$BIN/cp" <<'MOCK'
#!/usr/bin/env bash
if [ "${MOCK_CP_FAIL:-0}" = 1 ]; then head -c 7 "$1" > "$2"; exit 1; fi
/bin/cp "$@" || exit 1
[ "${MOCK_CP_CORRUPT:-0}" = 1 ] && printf x >> "$2"
exit 0
MOCK
chmod +x "$BIN/cp"
S="$VOLS/mySSD"
ssd_setup() {
  setup
  rm -rf "$VOLS"; mkdir -p "$S/volume"
}
run_create_ssd() { VERA_SYNC_VOLUMES_DIR="$VOLS" run_create "$@"; }
expect_ssd_refusal() {  # <what> <pattern> <create args...>
  local what="$1" pat="$2" out rc
  shift 2
  out=$(run_create_ssd "$@"); rc=$?
  if [ "$rc" -ne 0 ] && grep -qF -- "$pat" <<< "$out" && nothing_copied "$S/volume" kit; then
    pass "ssd: $what: refused, nothing copied"
  else
    fail "ssd: $what: rc=$rc, expected '$pat', SSD volume: $(ls -A "$S/volume" 2>&1)"; echo "$out"
  fi
}

ssd_setup
src_sha=$(sha "$L/volume/kit.hc")
out=$(run_create_ssd --clone kit --on mySSD); rc=$?
if [ "$rc" -eq 0 ] && [ "$(sha "$S/volume/kit.hc")" = "$src_sha" ] && [ -f "$S/volume/.kit.vera-clone" ] \
   && [ ! -e "$S/volume/.kit.vera-partial" ] && [ ! -e "$L/.vcmock" ] && ! [ -s "$SSH_LOG" ]; then
  pass "ssd: copy matches, marker written, no partial, nothing mounted, no ssh"
else
  fail "ssd: rc=$rc, SSD volume: $(ls -A "$S/volume")"; echo "$out"
fi
grep -qF "vera mount mySSD" <<< "$out" && grep -qF "vera sync mySSD" <<< "$out" \
  && pass "ssd: names vera mount mySSD, then vera sync mySSD" || fail "ssd: next steps missing"
[ "$(sha "$L/volume/kit.hc")" = "$src_sha" ] && pass "ssd: source unchanged" || fail "ssd: source changed"

# vera sync refuses the marked name on the SSD side before its first mount.
mkdir -p "$S/mount/kit/kit" "$S/mount/kit/.unison" "$L/mount/kit/kit" "$L/mount/kit/.unison"
ln -s "$S/mount/kit/kit" "$S/kit"; ln -s "$L/mount/kit/kit" "$L/kit"
printf '%s\n' "$S/volume/kit.hc $S/mount/kit" "$L/volume/kit.hc $L/mount/kit" > "$L/.vcmock"
out=$(PATH="$BIN:$PATH" HOME="$L" VERA_SYNC_VOLUMES_DIR="$VOLS" env -u UNISON "$PROJECT_ROOT/bin/sync_volumes.sh" --dry-run mySSD 2>&1 </dev/null); rc=$?
if [ "$rc" -ne 0 ] && grep -qF "refused: clone not reset" <<< "$out" && ! grep -q 'Would run.*unison vera-sync' <<< "$out"; then
  pass "ssd: vera sync mySSD refuses the marked clone, no unison run"
else
  fail "ssd: sync with a marked clone on the SSD: rc=$rc"; echo "$out"
fi

# vera mount mySSD resets the pair state and drops the marker.
ssd_setup
run_create_ssd --clone kit --on mySSD >/dev/null
out=$(VERA_SYNC_VOLUMES_DIR="$VOLS" run_mount_at "$L" mySSD); rc=$?
if [ ! -e "$S/volume/.kit.vera-clone" ] && [ -d "$S/mount/kit/.unison" ] && [ -z "$(ls -A "$S/mount/kit/.unison")" ] \
   && [ "$(readlink "$S/kit")" = "$S/mount/kit/kit" ] && grep -qF "is a clone" <<< "$out"; then
  pass "ssd: vera mount mySSD reset the pair state, removed the marker, linked"
else
  fail "ssd: mount after clone: rc=$rc"; echo "$out"
fi

ssd_setup
out=$(run_create_ssd --clone kit --on mySSD --dry-run); rc=$?
[ "$rc" -eq 0 ] && grep -qF "Dry run: nothing was changed." <<< "$out" && nothing_copied "$S/volume" kit \
  && pass "ssd --dry-run: plan printed, nothing copied" || { fail "ssd --dry-run: rc=$rc"; echo "$out"; }

ssd_setup; echo "$L/volume/kit.hc $L/mount/kit" > "$L/.vcmock"
expect_ssd_refusal "source mounted" "is mounted on this machine" --clone kit --on mySSD
ssd_setup; expect_ssd_refusal "no such container" "No container named 'nope'" --clone nope --on mySSD
ssd_setup; make_container "$S" kit
out=$(run_create_ssd --clone kit --on mySSD); rc=$?
[ "$rc" -ne 0 ] && grep -qF "already exists on SSD 'mySSD'" <<< "$out" && [ ! -e "$S/volume/.kit.vera-clone" ] \
  && pass "ssd: container already on the SSD: refused" || { fail "ssd: existing: rc=$rc"; echo "$out"; }
ssd_setup; mkdir -p "$S/mount/kit"; : > "$S/mount/kit/x"; expect_ssd_refusal "mount dir not empty" "$S/mount/kit exists and is not empty" --clone kit --on mySSD
ssd_setup; mkdir -p "$S/kit"; expect_ssd_refusal "<SSD>/kit occupied" "$S/kit already exists" --clone kit --on mySSD
ssd_setup; ln -s /nowhere "$S/kit"; expect_ssd_refusal "<SSD>/kit a link" "$S/kit is a link to '/nowhere'" --clone kit --on mySSD
ssd_setup; MOCK_DF_FREE_KB=1 expect_ssd_refusal "not enough free space" "Not enough free space" --clone kit --on mySSD
ssd_setup; mkdir -p "$VOLS/mySSD 1"; expect_ssd_refusal "ordinal-suffixed mount" "ordinal-suffixed" --clone kit --on mySSD
ssd_setup; expect_ssd_refusal "SSD name with '/'" "is not an SSD name" --clone kit --on my/SSD
ssd_setup; expect_ssd_refusal "the vault" "never cloned" --clone vera-state --on mySSD
ssd_setup; expect_ssd_refusal "--stdin" "--stdin does not apply to a push" --clone kit --on mySSD --stdin
ssd_setup; expect_ssd_refusal "-s" "-s does not apply to --clone" -s 1G --clone kit --on mySSD
ssd_setup; expect_ssd_refusal "--unmount" "--unmount does not apply" --unmount --clone kit --on mySSD
ssd_setup; expect_ssd_refusal "another name" "keeps its source's name" --clone kit --on mySSD other

ssd_setup
src_sha=$(sha "$L/volume/kit.hc")
out=$(MOCK_CP_FAIL=1 run_create_ssd --clone kit --on mySSD); rc=$?
[ "$rc" -ne 0 ] && nothing_copied "$S/volume" kit && grep -qF "The source was not changed." <<< "$out" \
  && [ "$(sha "$L/volume/kit.hc")" = "$src_sha" ] \
  && pass "ssd: a copy failing part way leaves nothing at the temp or final name" || { fail "ssd cp fail: rc=$rc, $(ls -A "$S/volume")"; echo "$out"; }
ssd_setup
out=$(MOCK_CP_CORRUPT=1 run_create_ssd --clone kit --on mySSD); rc=$?
[ "$rc" -ne 0 ] && grep -qF "does not match the source" <<< "$out" && nothing_copied "$S/volume" kit \
  && pass "ssd: sha256 mismatch: refused, partial removed, nothing placed" || { fail "ssd corrupt: rc=$rc"; echo "$out"; }

if [ "$FAILED" -ne 0 ]; then
  exit 1
fi
echo "Test passed: vera create --clone and the clone marker behave as specified."
