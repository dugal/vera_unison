#!/usr/bin/env bash
# Test script: `--plain-peer <name>` declares a name's
# other side a plain directory, container-to-plain needs it, and a plain
# peer side with no state vault needs `--allow-unvaulted-peer`.
#
# COVERS: sync.supported-pairings
# COVERS: sync.additional-dirs
# COVERS: general.strict-flags
#
# Since v3.0.0 a name whose root here is a mounted container, synced into a
# plain directory on the other side (an SSH peer, or the SSD), is refused
# unless `--plain-peer <name>` says that is intended (v2.4.0 warned and
# synced). The claim is verified: a symlink on the other side -- a container
# mount point, mounted or not -- is refused. `-X` and `-p` were removed
# in v3.0.0: a peer without veracrypt on its non-interactive PATH is an empty
# mounted list, and plaintext unison state on a vault-less plain peer takes
# the explicit `--allow-unvaulted-peer`, which every such refusal names.
# Flags that do not apply in the current mode are errors.
#
# Harness from the container-to-plain warning test: synthetic $HOME, PATH-injected dscl /
# veracrypt / ssh / unison mocks, --dry-run (print, do not execute), SSD mode
# against a scratch "Volumes" tree via VERA_SYNC_VOLUMES_DIR. No sudo, no
# network, no real containers. The ssh mock matches command strings and
# never evaluates them: it proves what is asked and sent, not what a live
# responder does (that is the issue's live check).

set -u

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1

FAILED=0
fail() { echo "Test failed: $*"; FAILED=1; }
pass() { echo "  ok: $*"; }

TEST_DIR=$(mktemp -d /tmp/vu104_test.XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
BIN="$TEST_DIR/bin"
SSH_LOG="$TEST_DIR/ssh.log"
VOLS="$TEST_DIR/Volumes"
mkdir -p "$BIN"

cat > "$BIN/dscl" <<MOCK
#!/usr/bin/env bash
case "\$*" in
  *NFSHomeDirectory*) echo "NFSHomeDirectory: $H" ;;
  *) exit 0 ;;
esac
MOCK

# box is mounted here. Its container path is outside /Users etc., so remote
# mode discovers it only under -a; otherwise it is synced because of -d box.
cat > "$BIN/veracrypt" <<MOCK
#!/usr/bin/env bash
case "\$*" in
  *"--list"*)
    echo "1: $H/volume/box.hc /dev/disk9 $H/mount/box"
    echo "3: $H/volume/vera-state.hc /dev/disk11 $H/mount/vera-state"
    [ "\${MOCK_SSD_BOX:-0}" = 1 ] && echo "2: $VOLS/SSD/volume/box /dev/disk10 $VOLS/SSD/mount/box"
    ;;
esac
exit 0
MOCK

cat > "$BIN/unison" <<'MOCK'
#!/usr/bin/env bash
case "${1:-}" in
  -version) echo "unison version 2.54.0 (ocaml 5.4.1)" ;;
  *) exit 0 ;;
esac
MOCK

# ssh mock. Knobs:
#   MOCK_PEER_MOUNTED  1 = the peer has a container 'box' mounted
#   MOCK_KIND          the peer's $HOME/<name> kind for the one-round-trip
#                      peer probe (default dir -- a plain peer)
#   MOCK_VAULT         the peer's $HOME/vera-state (default link: a mounted
#                      vault with a state dir, since v3.0.0 refuses a plain
#                      peer side without one); link also lists vera-state as
#                      mounted on the peer; none = the peer has no vault
#   MOCK_NO_VC         1 = veracrypt is not installed on the peer
#   MOCK_SSH_DOWN      1 = every ssh round trip fails (exit 255)
#   MOCK_TEST_L_RC     exit status of the remote `test -L` checks (default 1)
#   MOCK_SSH_REPLY     reply to remote_state_probe
cat > "$BIN/ssh" <<MOCK
#!/usr/bin/env bash
if [ "\${1:-}" = "-G" ]; then
  shift; target="\$1"; user="\$(id -un)"
  if [[ "\$target" == *@* ]]; then user="\${target%@*}"; target="\${target##*@}"; fi
  echo "user \$user"; echo "hostname \$target"; echo "port 22"; exit 0
fi
[ "\${MOCK_SSH_DOWN:-0}" = 1 ] && exit 255
cmd=""; for cmd; do :; done
printf '%s\n' "--- \$cmd" >> "$SSH_LOG"
case "\$cmd" in
  *"vk=other"*) echo "\${MOCK_KIND:-dir} \${MOCK_VAULT:-link} 1 0 0"; exit 0 ;;
  *"command -v veracrypt"*) [ "\${MOCK_NO_VC:-0}" = 1 ] && exit 1; exit 0 ;;
  *"veracrypt --text --list"*)
    [ "\${MOCK_PEER_MOUNTED:-0}" = 1 ] && echo "1 /home/peer/volume/box 1G /home/peer/mount/box"
    [ "\${MOCK_VAULT:-link}" = link ] && echo "2 /home/peer/volume/vera-state 256M /home/peer/mount/vera-state"
    exit 0 ;;
  *"unison -version"*) echo "unison version 2.54.0 (ocaml 5.4.1)"; exit 0 ;;
  *"test -L "*) exit "\${MOCK_TEST_L_RC:-1}" ;;
  *) printf '%s\n' "\${MOCK_SSH_REPLY:-}"; exit 0 ;;
esac
MOCK
chmod +x "$BIN"/dscl "$BIN"/veracrypt "$BIN"/unison "$BIN"/ssh

BOXROOT="$H/mount/box/box"
STATE="$H/mount/box/.unison"

# Fresh fixture. box: mounted, `vera mount` layout, relocated state dir.
# home: a plain directory. vera-state: this node's mounted state vault with
# its state directory, so a plain side here is placed rather than refused
# (since v3.0.0).
setup() {
  rm -rf "$H" "$VOLS"
  mkdir -p "$H/.unison" "$H/.vera-sync" "$H/volume" "$BOXROOT" "$STATE" "$H/home"
  : > "$H/volume/box.hc"
  : > "$STATE/ar1111box"
  ln -s "$BOXROOT" "$H/box"
  mkdir -p "$H/mount/vera-state/vera-state" "$H/mount/vera-state/.unison"
  : > "$H/volume/vera-state.hc"
  ln -s "$H/mount/vera-state/vera-state" "$H/vera-state"
}

run_sync() {
  : > "$SSH_LOG"
  PATH="$BIN:$PATH" HOME="$H" VERA_SYNC_VOLUMES_DIR="$VOLS" env -u UNISON \
    "$PROJECT_ROOT/bin/sync_volumes.sh" "$@" 2>&1 </dev/null
}
unison_lines() { grep -F "Would run" <<< "$1" | grep -F "unison vera-sync" | grep -F "$H/$2 " || true; }
summary_line() { sed -n '/^Per-repository outcomes:/,$p' <<< "$1" | grep -E "  $2\$" || true; }
ran() { [ -n "$(unison_lines "$1" "$2")" ]; }
refused_cp() { summary_line "$1" "$2" | grep -qF "skipped: container to plain needs --plain-peer"; }
not_plain() { summary_line "$1" "$2" | grep -qF "skipped: peer not plain"; }
noted() { grep -qF "this sync writes its decrypted content" <<< "$1"; }
state_probed() { grep -qF "ex=1; sc=" "$SSH_LOG"; }
dictated_vault() { grep -qF -- "-servercmd" <<< "$1" && grep -qF "vera-state/../.unison" <<< "${1#*-servercmd}"; }

#############################################################################
# 1. --plain-peer marks a name already in the run; it never adds one.
#############################################################################
setup
out=$(run_sync --dry-run -r user@peer -d home --plain-peer ghost); rc=$?
if [ "$rc" -eq 1 ] && grep -qF -- "--plain-peer ghost: 'ghost' is not in this run" <<< "$out" \
   && [ -z "$(grep -F 'Would run' <<< "$out" | grep -F 'unison vera-sync')" ]; then
  pass "-p for a name not in the run: exit 1 before any sync, naming it"
else
  fail "-p ghost: rc=$rc"; echo "$out"
fi

# Membership is literal: a glob-shaped --plain-peer name never matches a
# name in the run (the pattern is double-quoted inside [[ ]]).
for g in 'b*' 'bo?' '[b]ox'; do
  out=$(run_sync --dry-run -r user@peer -d box --plain-peer "$g"); rc=$?
  if [ "$rc" -eq 1 ] && grep -qF -- "--plain-peer $g: '$g' is not in this run" <<< "$out" && ! ran "$out" box; then
    pass "--plain-peer '$g' with -d box: not in the run (matched literally, not as a glob)"
  else
    fail "--plain-peer '$g' matched as a glob: rc=$rc"; echo "$out"
  fi
done

#############################################################################
# 2. SSH host: container to plain needs -p.
#############################################################################
setup
out=$(run_sync --dry-run -r user@peer -d box); rc=$?
if refused_cp "$out" box && ! ran "$out" box && [ "$rc" -ne 0 ] \
   && grep -qF "add '--plain-peer box'" <<< "$out" && grep -qF "user@peer:\$HOME/box" <<< "$out"; then
  pass "SSH C->P without -p: refused, naming --plain-peer box and the remote directory (rc=$rc)"
else
  fail "SSH C->P without -p: not refused"; echo "$out"
fi

out=$(run_sync --dry-run -r user@peer -d box --plain-peer box); rc=$?
bl=$(unison_lines "$out" box)
if [ -n "$bl" ] && [ "$rc" -eq 0 ] && noted "$out" && ! grep -qF "Refusing" <<< "$out" \
   && ! grep -qF "box/../.unison" <<< "${bl#*-servercmd}" && ! state_probed; then
  pass "SSH C->P with -p: syncs with one info line; no container state probed or dictated"
else
  fail "SSH C->P with -p: rc=$rc / $bl"; echo "$out"
fi

out=$(MOCK_VAULT=link run_sync --dry-run -r user@peer -d box --plain-peer box)
if dictated_vault "$(unison_lines "$out" box)"; then
  pass "SSH C->P with -p, peer vault mounted: the peer's side goes to its vault"
else
  fail "SSH C->P with -p, peer vault: $(unison_lines "$out" box)"
fi
out=$(MOCK_VAULT=none run_sync --dry-run -r user@peer -d box --plain-peer box); rc=$?
if [ "$rc" -eq 1 ] && ! ran "$out" box \
   && summary_line "$out" box | grep -qF "refused: no state vault on user@peer"; then
  pass "SSH C->P with -p, peer runs veracrypt but has no vault: refused (lock close)"
else
  fail "SSH C->P with -p, no peer vault: rc=$rc $(summary_line "$out" box)"; echo "$out"
fi

# Unchanged pairings need no -p.
out=$(run_sync --dry-run -r user@peer -d home)
if ran "$out" home && ! grep -qF "Refusing" <<< "$out"; then
  pass "SSH P->P: syncs without -p"
else
  fail "SSH P->P: $out"
fi
out=$(MOCK_PEER_MOUNTED=1 MOCK_KIND=link MOCK_SSH_REPLY="1 1 0 0 0" run_sync --dry-run -r user@peer -d box)
if ran "$out" box && ! grep -qF "Refusing" <<< "$out"; then
  pass "SSH C->C with -d: syncs without -p"
else
  fail "SSH C->C with -d: $out"
fi

#############################################################################
# 3. --plain-peer is verified: a symlink on the peer, mounted or not, is refused.
#############################################################################
out=$(MOCK_PEER_MOUNTED=1 MOCK_KIND=link run_sync --dry-run -r user@peer -d box --plain-peer box)
if not_plain "$out" box && ! ran "$out" box && grep -qF "declared plain on user@peer (--plain-peer box)" <<< "$out"; then
  pass "-p against a peer container mount: refused as not plain"
else
  fail "-p vs mounted peer container: $(summary_line "$out" box)"; echo "$out"
fi
out=$(MOCK_KIND=dangling run_sync --dry-run -r user@peer -d box --plain-peer box)
if not_plain "$out" box && ! ran "$out" box; then
  pass "-p against an unmounted peer mount point: refused (would be shadowed on mount)"
else
  fail "-p vs dangling peer symlink: $(summary_line "$out" box)"
fi

#############################################################################
# 4. --plain-peer on a discovered container (no -d): skips the peer's mount-symlink
#    and mounted-list checks, which refuse it otherwise with a hint.
#############################################################################
out=$(run_sync --dry-run -a -r user@peer)
if summary_line "$out" box | grep -qF "skipped: remote symlink missing" \
   && grep -qF "add '--plain-peer box'" <<< "$out"; then
  pass "discovered container, plain peer, no --plain-peer: refused with a --plain-peer hint"
else
  fail "discovered container without -p: $(summary_line "$out" box)"; echo "$out"
fi
out=$(run_sync --dry-run -a -r user@peer --plain-peer box)
if ran "$out" box && noted "$out" && ! grep -qF "not mounted on remote" <<< "$out"; then
  pass "discovered container with -p: syncs into the plain peer directory"
else
  fail "discovered container with -p: $(summary_line "$out" box)"; echo "$out"
fi

#############################################################################
# 5. -X and -p are gone; a peer without veracrypt is an empty mount
#    list, never an abort; plaintext state on a vault-less plain peer is the
#    explicit --allow-unvaulted-peer, named by every such refusal.
#############################################################################
out=$(run_sync --dry-run -X -r user@peer -d home); rc=$?
if [ "$rc" -eq 1 ] && grep -qF -- "-X was removed in v3.0.0" <<< "$out" \
   && grep -qF -- "--plain-peer <name>" <<< "$out" && ! ran "$out" home; then
  pass "-X: exit 1 before any sync, naming --plain-peer"
else
  fail "-X not refused: rc=$rc"; echo "$out"
fi
out=$(run_sync --dry-run -r user@peer -d box -p box); rc=$?
if [ "$rc" -eq 1 ] && grep -qF -- "-p was removed in v3.0.0: use '--plain-peer <name>'" <<< "$out" \
   && ! ran "$out" box; then
  pass "-p: exit 1 before any sync, naming --plain-peer"
else
  fail "-p not refused: rc=$rc"; echo "$out"
fi

out=$(MOCK_NO_VC=1 MOCK_VAULT=none MOCK_TEST_L_RC=0 run_sync --dry-run -a -r user@peer); rc=$?
if grep -qF "veracrypt not found on remote 'user@peer'" <<< "$out" \
   && summary_line "$out" box | grep -qF "skipped: remote unmounted" \
   && grep -qF "Synchronization complete." <<< "$out" && ! grep -qF "ERROR" <<< "$out"; then
  pass "peer without veracrypt: info line, empty mount list; the container skips as remote-unmounted, the run continues"
else
  fail "no-veracrypt peer: rc=$rc"; echo "$out"
fi
out=$(MOCK_NO_VC=1 MOCK_VAULT=none run_sync --dry-run -r user@peer -d box --plain-peer box -d home --allow-unvaulted-peer); rc=$?
if [ "$rc" -eq 0 ] && ran "$out" box && ran "$out" home && noted "$out" \
   && ! grep -qF "Refusing" <<< "$out" \
   && [ "$(grep -cF "user@peer has no state vault (--allow-unvaulted-peer)" <<< "$out")" -eq 1 ] \
   && grep -qF "'--plain-peer box': '\$HOME/box' is a VeraCrypt container here" <<< "$out"; then
  pass "peer without veracrypt, --plain-peer box + --allow-unvaulted-peer: C->P with a note and P->P both sync, warned once"
else
  fail "no-veracrypt peer with both flags: rc=$rc"; echo "$out"
fi

# No flag: refused, and every refusal names the flag -- a -d plain-to-plain
# name and a --plain-peer container-to-plain name alike, veracrypt or not.
for nvc in 1 0; do
  out=$(MOCK_NO_VC=$nvc MOCK_VAULT=none run_sync --dry-run -r user@peer -d home -d box --plain-peer box); rc=$?
  if [ "$rc" -eq 1 ] && ! ran "$out" home && ! ran "$out" box \
     && summary_line "$out" home | grep -qF "refused: no state vault on user@peer" \
     && summary_line "$out" box | grep -qF "refused: no state vault on user@peer" \
     && [ "$(grep -cF "add '--allow-unvaulted-peer'" <<< "$out")" -eq 2 ]; then
    pass "MOCK_NO_VC=$nvc, no vault, no flag: -d P->P and --plain-peer C->P refused, each naming --allow-unvaulted-peer"
  else
    fail "MOCK_NO_VC=$nvc no-flag refusal: rc=$rc"; echo "$out"
  fi
done
out=$(MOCK_VAULT=none run_sync --dry-run -r user@peer -d home --allow-unvaulted-peer); rc=$?
if [ "$rc" -eq 0 ] && ran "$out" home && ! grep -qF -- "-servercmd" <<< "$(unison_lines "$out" home)" \
   && [ "$(grep -cF "user@peer has no state vault (--allow-unvaulted-peer)" <<< "$out")" -eq 1 ]; then
  pass "veracrypt peer without vault, --allow-unvaulted-peer: -d P->P syncs, peer state plaintext, warned once"
else
  fail "veracrypt peer no vault with flag: rc=$rc"; echo "$out"
fi
out=$(MOCK_VAULT=link run_sync --dry-run -r user@peer -d home --allow-unvaulted-peer)
if dictated_vault "$(unison_lines "$out" home)" && ! grep -qF "(--allow-unvaulted-peer)" <<< "$out"; then
  pass "--allow-unvaulted-peer with a mounted peer vault: the vault still wins, no plaintext warning"
else
  fail "flag with peer vault: $(unison_lines "$out" home)"; echo "$out"
fi
out=$(MOCK_SSH_DOWN=1 run_sync --dry-run -r user@peer -d home); rc=$?
if [ "$rc" -eq 1 ] && grep -qF "SSH to 'user@peer' failed" <<< "$out"; then
  pass "ssh failure: still fatal"
else
  fail "ssh failure: rc=$rc"; echo "$out"
fi
# --plain-peer creates a missing peer directory (the -X no-create carve-out
# went with -X).
out=$(MOCK_KIND=none run_sync --dry-run -r user@peer -d box --plain-peer box)
if [ -n "$(unison_lines "$out" box)" ] && ! grep -qF "Refusing" <<< "$out"; then
  pass "--plain-peer box, nothing on the peer: the sync creates it"
else
  fail "--plain-peer missing peer path: $(summary_line "$out" box)"; echo "$out"
fi

#############################################################################
# 5b. Long-option parsing (bash 3.2): --name=value, --name value, unknown.
#############################################################################
out=$(run_sync --dry-run -r user@peer -d box --plain-peer=box)
if ran "$out" box && noted "$out"; then
  pass "--plain-peer=box (= form) works"
else
  fail "--plain-peer=box: $(summary_line "$out" box)"; echo "$out"
fi
out=$(run_sync --dry-run -r user@peer -d box --bogus); rc=$?
if [ "$rc" -eq 1 ] && grep -qF -- "Unknown option '--bogus'" <<< "$out" && grep -qF "Usage:" <<< "$out"; then
  pass "unknown long option: usage error, exit 1"
else
  fail "--bogus: rc=$rc"; echo "$out"
fi
out=$(run_sync --dry-run -r user@peer -d box --plain-peer); rc=$?
if [ "$rc" -eq 1 ] && grep -qF -- "--plain-peer requires a name" <<< "$out"; then
  pass "--plain-peer without a name: exit 1"
else
  fail "--plain-peer no arg: rc=$rc"; echo "$out"
fi
out=$(run_sync --dry-run -r user@peer -d home --allow-unvaulted-peer=yes); rc=$?
if [ "$rc" -eq 1 ] && grep -qF -- "--allow-unvaulted-peer takes no value" <<< "$out"; then
  pass "--allow-unvaulted-peer=yes: exit 1"
else
  fail "--allow-unvaulted-peer=yes: rc=$rc"; echo "$out"
fi
# --addversionno is long-only; -A is an unknown option.
out=$(run_sync --dry-run -A -r user@peer -d home); rc=$?
if [ "$rc" -eq 1 ] && grep -qF -- "Unknown option '-A'" <<< "$out" && ! ran "$out" home; then
  pass "-A: unknown option, exit 1 before any sync"
else
  fail "-A not refused: rc=$rc"; echo "$out"
fi
out=$(run_sync --dry-run -r user@peer -d home --addversionno=yes); rc=$?
if [ "$rc" -eq 1 ] && grep -qF -- "--addversionno takes no value" <<< "$out"; then
  pass "--addversionno=yes: exit 1"
else
  fail "--addversionno=yes: rc=$rc"; echo "$out"
fi
out=$(run_sync --dry-run -r user@peer -d home)
if ran "$out" home && ! grep -qF -- "-addversionno" <<< "$(unison_lines "$out" home)"; then
  pass "without --addversionno: unison gets no -addversionno"
else
  fail "-addversionno without the flag: $(unison_lines "$out" home)"
fi
out=$(run_sync --help); rc=$?
if [ "$rc" -eq 0 ] && grep -qF -- "--plain-peer <name>" <<< "$out" && grep -qF -- "--allow-unvaulted-peer" <<< "$out" \
   && grep -qF "remote mode only: -a, --addversionno, --allow-unvaulted-peer" <<< "$out"; then
  pass "--help: exit 0, lists the long options and the mode-specific set"
else
  fail "--help: rc=$rc"; echo "$out"
fi
out=$(run_sync --version); rc=$?
if [ "$rc" -eq 0 ] && grep -qE '^v[0-9]' <<< "$out"; then
  pass "--version: exit 0"
else
  fail "--version: rc=$rc $out"
fi
if out=$(PATH="$BIN:$PATH" HOME="$H" /bin/bash "$PROJECT_ROOT/bin/sync_volumes.sh" --dry-run -r user@peer -d box --plain-peer box 2>&1 </dev/null) \
   && grep -F "Would run" <<< "$out" | grep -qF "$H/box "; then
  pass "long options parse under /bin/bash $(/bin/bash -c 'echo $BASH_VERSION')"
else
  fail "/bin/bash long options"; echo "$out"
fi

#############################################################################
# 5c. Mode-inapplicable flags are errors.
#############################################################################
setup; mkdir -p "$VOLS/SSD"
for f in -a --addversionno --allow-unvaulted-peer; do
  out=$(run_sync --dry-run $f -d home SSD); rc=$?
  if [ "$rc" -eq 1 ] && grep -qF -- "$f applies only in remote mode" <<< "$out" \
     && [ -z "$(grep -F 'Would run' <<< "$out" | grep -F 'unison vera-sync')" ]; then
    pass "$f in SSD mode: error, exit 1, nothing synced"
  else
    fail "$f in SSD mode: rc=$rc"; echo "$out"
  fi
done
out=$(run_sync --dry-run -r user@peer -d home SSD); rc=$?
if [ "$rc" -eq 1 ] && grep -qF "SSD_NAME applies only in SSD mode" <<< "$out"; then
  pass "SSD_NAME in remote mode: error, exit 1"
else
  fail "SSD_NAME in remote mode: rc=$rc"; echo "$out"
fi
out=$(run_sync --dry-run -a --addversionno -r user@peer -d home)
if ran "$out" home && grep -qF -- "-addversionno" <<< "$(unison_lines "$out" home)"; then
  pass "-a and --addversionno in remote mode: accepted; unison gets -addversionno"
else
  fail "-a --addversionno remote: $out"
fi

#############################################################################
# 6. SSD: container to plain needs --plain-peer, which is verified.
#############################################################################
setup; mkdir -p "$VOLS/SSD"
out=$(run_sync --dry-run -d box SSD)
if refused_cp "$out" box && ! ran "$out" box && [ ! -e "$VOLS/SSD/box" ] \
   && grep -qF "'$VOLS/SSD/box' on the SSD" <<< "$out"; then
  pass "SSD C->P (absent) without -p: refused, nothing created"
else
  fail "SSD C->P (absent): $(summary_line "$out" box)"; echo "$out"
fi
mkdir -p "$VOLS/SSD/box"
out=$(run_sync --dry-run -d box SSD)
if refused_cp "$out" box; then
  pass "SSD C->P (plain dir) without -p: refused"
else
  fail "SSD C->P (plain dir): $(summary_line "$out" box)"
fi
rmdir "$VOLS/SSD/box"
out=$(run_sync --debug -d box --plain-peer box SSD)
if ran "$out" box && noted "$out" && [ -d "$VOLS/SSD/box" ]; then
  pass "SSD C->P with -p: syncs, SSD directory created, one info line"
else
  fail "SSD C->P with -p: $(summary_line "$out" box)"; echo "$out"
fi

setup; mkdir -p "$VOLS/SSD/mount/box/box"; ln -s "$VOLS/SSD/mount/box/box" "$VOLS/SSD/box"
out=$(MOCK_SSD_BOX=1 run_sync --dry-run -d box --plain-peer box SSD)
if not_plain "$out" box && ! ran "$out" box; then
  pass "SSD --plain-peer against the SSD's own mount symlink: refused as not plain"
else
  fail "SSD --plain-peer vs symlink: $(summary_line "$out" box)"
fi
out=$(MOCK_SSD_BOX=1 run_sync --dry-run -d box SSD)
if ran "$out" box && ! grep -qF "Refusing" <<< "$out"; then
  pass "SSD C->C with -d: syncs without -p"
else
  fail "SSD C->C with -d: $out"
fi

setup; mkdir -p "$VOLS/SSD"
out=$(run_sync --dry-run -d home SSD)
if ran "$out" home && ! grep -qF "Refusing" <<< "$out"; then
  pass "SSD P->P: syncs without -p"
else
  fail "SSD P->P: $out"
fi

if [ "$FAILED" -ne 0 ]; then
  echo "test_peer_plain: FAILED"
  exit 1
fi
echo "test_peer_plain: all checks passed"
