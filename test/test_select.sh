#!/usr/bin/env bash
# Unit test for -c <name> container selection on vera mount, vera unmount
# and vera sync: only the named containers are acted on, a name with no
# container is refused before anything happens, the state vault keeps its
# ordering, and an SSD is ejected only when none of its containers is left
# mounted.
#
# A canonical temp home stands in for this machine and a stand-in /Volumes
# (VERA_SYNC_VOLUMES_DIR) for the SSD. veracrypt keeps its mount table in
# $HOME/.vcmock and logs every mount and dismount, so the test checks what
# was actually acted on. Never touches real containers, homes or drives.
#
# COVERS: mount.containers
# COVERS: unmount.containers
# COVERS: select.containers

set -u

# make test runs each test with `sh`, which is bash in POSIX mode and cannot
# parse lib/common.sh (process substitution). Re-run as plain bash.
case ":${SHELLOPTS:-}:" in
  *:posix:*) exec bash "$0" "$@" ;;
esac

usage() {
  cat <<EOF
Usage: $0 [-h|--help]
  Unit test for -c <name> on vera mount, vera unmount and vera sync.
  Mocked veracrypt, sudo, diskutil, dscl and unison.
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

T=$(cd "$(mktemp -d /tmp/select_test.XXXX)" && pwd -P)
trap 'rm -rf "$T"' EXIT

H="$T/home"
VOLS="$T/Volumes"
S="$VOLS/mySSD"
BIN="$T/bin"
VCLOG="$T/vc.log"
mkdir -p "$BIN"

# veracrypt: --mount creates <mp>/<name> and appends to $HOME/.vcmock;
# --dismount <file-or-mp> removes the matching line; --list reads it.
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
    seen=0; f=""; mp=""
    for a in "$@"; do
      if [ "$seen" = 1 ] && [ "${a#-}" = "$a" ]; then
        if [ -z "$f" ]; then f="$a"; else mp="$a"; break; fi
      fi
      [ "$a" = --mount ] && seen=1
    done
    echo "mount $f" >> "$VCLOG"
    b=$(basename "$f"); b=${b%.*}
    # MOCK_MOUNT_FAIL=<name>: veracrypt refuses that container, as it does
    # on a wrong password or an interrupted prompt.
    if [ -n "${MOCK_MOUNT_FAIL:-}" ] && [ "$b" = "$MOCK_MOUNT_FAIL" ]; then
      echo "Error: Interrupted system call" >&2; exit 1
    fi
    mkdir -p "$mp/$b" || exit 1
    echo "$f $mp" >> "$state"
    exit 0 ;;
  *" --dismount "*)
    t=""
    for a in "$@"; do t="$a"; done
    echo "dismount $t" >> "$VCLOG"
    [ -f "$state" ] && awk -v t="$t" '$1 != t && $2 != t' "$state" > "$state.new" && mv "$state.new" "$state"
    exit 0 ;;
esac
exit 0
MOCK
printf '#!/usr/bin/env bash\nexec "$@"\n' > "$BIN/sudo"
printf '#!/usr/bin/env bash\necho "MOCK-DISKUTIL $*"\n' > "$BIN/diskutil"
cat > "$BIN/dscl" <<'MOCK'
#!/usr/bin/env bash
echo "NFSHomeDirectory: $HOME"
MOCK
cat > "$BIN/unison" <<'MOCK'
#!/usr/bin/env bash
case "${1:-}" in -version) echo "unison version 2.54.0 (ocaml 5.4.1)" ;; *) exit 0 ;; esac
MOCK
cat > "$BIN/ssh" <<'MOCK'
#!/usr/bin/env bash
if [ "${1:-}" = -G ]; then echo "user u"; echo "hostname $2"; echo "port 22"; exit 0; fi
echo "MOCK-SSH $*" >> "$VCLOG"
exit 0
MOCK
chmod +x "$BIN"/*
export VCLOG

# Container files (contents are irrelevant to these mocks).
setup() {
  rm -rf "$H" "$VOLS"
  mkdir -p "$H/volume" "$S/volume"
  : > "$H/volume/alpha.hc"; : > "$H/volume/beta.hc"; : > "$H/volume/vera-state.hc"
  : > "$S/volume/alpha.hc"; : > "$S/volume/beta.hc"
  : > "$VCLOG"
}
run() {  # <script> <args...>
  local script="$1"; shift
  PATH="$BIN:$PATH" HOME="$H" VERA_SYNC_VOLUMES_DIR="$VOLS" VERA_PASSWORD=pw \
    "$PROJECT_ROOT/bin/$script" "$@" 2>&1 </dev/null
}
mounted() {  # <mount point>: 0 when the mock table has it
  grep -qF " $1" "$H/.vcmock" 2>/dev/null
}
mount_all() {  # <base>: put every container under <base>/volume in the table
  local b="$1" f n
  for f in "$b"/volume/*; do
    n=$(basename "$f"); n=${n%.*}
    mkdir -p "$b/mount/$n/$n"
    echo "$f $b/mount/$n" >> "$H/.vcmock"
  done
  : > "$VCLOG"
}

#############################################################################
echo "1. vera mount -c"
#############################################################################
setup
out=$(run mount_veracrypt.sh -c alpha); rc=$?
if [ "$rc" -eq 0 ] && mounted "$H/mount/alpha" && ! mounted "$H/mount/beta" \
   && [ "$(head -1 "$VCLOG")" = "mount $H/volume/vera-state.hc" ] \
   && [ "$(readlink "$H/alpha")" = "$H/mount/alpha/alpha" ] && ! grep -qF "(y/n)" <<< "$out"; then
  pass "mount -c alpha: vault first, then alpha only, linked, no y/n prompt"
else
  fail "mount -c alpha: rc=$rc"; echo "$out"; cat "$VCLOG"
fi

setup
out=$(run mount_veracrypt.sh -c alpha -c nope -c gone); rc=$?
if [ "$rc" -eq 1 ] && grep -qF "no container named nope gone" <<< "$out" && ! [ -s "$VCLOG" ]; then
  pass "mount -c with unknown names: exit 1 naming each, nothing mounted"
else
  fail "mount -c unknown: rc=$rc"; echo "$out"; cat "$VCLOG"
fi

setup; mount_all "$H"
out=$(run mount_veracrypt.sh -c alpha); rc=$?
if [ "$rc" -eq 0 ] && grep -qF "already mounted" <<< "$out" && ! grep -q "^mount" "$VCLOG"; then
  pass "mount -c of a mounted container: info line, exit 0, nothing mounted"
else
  fail "mount -c already mounted: rc=$rc"; echo "$out"
fi

setup
out=$(run mount_veracrypt.sh -c beta mySSD); rc=$?
if [ "$rc" -eq 0 ] && mounted "$S/mount/beta" && ! mounted "$S/mount/alpha" && ! grep -q "vera-state" "$VCLOG"; then
  pass "mount -c beta mySSD: only the SSD's beta, no vault"
else
  fail "mount -c on SSD: rc=$rc"; echo "$out"; cat "$VCLOG"
fi
setup
out=$(run mount_veracrypt.sh -c vera-state mySSD); rc=$?
[ "$rc" -eq 1 ] && grep -qF "never on an SSD" <<< "$out" && ! [ -s "$VCLOG" ] \
  && pass "mount -c vera-state on an SSD: refused" || { fail "mount -c vault on SSD: rc=$rc"; echo "$out"; }
setup
out=$(run mount_veracrypt.sh -c vera-state); rc=$?
[ "$rc" -eq 0 ] && mounted "$H/mount/vera-state" && ! mounted "$H/mount/alpha" \
  && pass "mount -c vera-state: the vault alone" || { fail "mount -c vault: rc=$rc"; echo "$out"; }

#############################################################################
echo "2. vera unmount -c"
#############################################################################
setup; mount_all "$H"
out=$(run unmount_veracrypt.sh -c alpha); rc=$?
if [ "$rc" -eq 0 ] && ! mounted "$H/mount/alpha" && mounted "$H/mount/beta" && mounted "$H/mount/vera-state" \
   && [ "$(grep -c '^dismount' "$VCLOG")" -eq 1 ]; then
  pass "unmount -c alpha: alpha only; beta and the vault stay"
else
  fail "unmount -c alpha: rc=$rc"; echo "$out"; cat "$VCLOG"
fi

setup; mount_all "$H"
out=$(run unmount_veracrypt.sh -c vera-state -c beta); rc=$?
if [ "$rc" -eq 0 ] && [ "$(sed -n 1p "$VCLOG")" = "dismount $H/volume/beta.hc" ] \
   && [ "$(sed -n 2p "$VCLOG")" = "dismount $H/volume/vera-state.hc" ] && mounted "$H/mount/alpha"; then
  pass "unmount -c vera-state -c beta: beta, then the vault last"
else
  fail "unmount -c vault order: rc=$rc"; cat "$VCLOG"; echo "$out"
fi

setup; mount_all "$H"
out=$(run unmount_veracrypt.sh -c nope); rc=$?
[ "$rc" -eq 1 ] && grep -qF "no container named nope" <<< "$out" && ! [ -s "$VCLOG" ] \
  && pass "unmount -c unknown: exit 1, nothing dismounted" || { fail "unmount -c unknown: rc=$rc"; echo "$out"; }

setup
out=$(run unmount_veracrypt.sh -c alpha); rc=$?
[ "$rc" -eq 0 ] && grep -qF "'alpha' is not mounted" <<< "$out" && ! [ -s "$VCLOG" ] \
  && pass "unmount -c of an unmounted container: info, exit 0" || { fail "unmount -c not mounted: rc=$rc"; echo "$out"; }

setup; mount_all "$S"
out=$(run unmount_veracrypt.sh -c alpha mySSD); rc=$?
if [ "$rc" -eq 0 ] && ! mounted "$S/mount/alpha" && mounted "$S/mount/beta" \
   && ! grep -q "MOCK-DISKUTIL" <<< "$out" && grep -qF "not named with -c): beta; not ejecting SSD 'mySSD'" <<< "$out"; then
  pass "unmount -c alpha mySSD: beta left mounted, SSD not ejected, says why"
else
  fail "unmount -c on SSD, others left: rc=$rc"; echo "$out"
fi
out=$(run unmount_veracrypt.sh -c beta mySSD); rc=$?
if [ "$rc" -eq 0 ] && ! mounted "$S/mount/beta" && grep -qF "MOCK-DISKUTIL eject $S" <<< "$out"; then
  pass "unmount -c beta mySSD: last one down, SSD ejected"
else
  fail "unmount -c on SSD, last: rc=$rc"; echo "$out"
fi
setup; mount_all "$S"
out=$(run unmount_veracrypt.sh -c alpha -c beta -n mySSD); rc=$?
[ "$rc" -eq 0 ] && ! grep -q "MOCK-DISKUTIL" <<< "$out" \
  && pass "unmount -c ... -n: no eject" || { fail "unmount -c -n: rc=$rc"; echo "$out"; }

#############################################################################
echo "3. vera sync -c"
#############################################################################
sync_setup() {  # alpha and beta mounted from home and from the SSD, with state dirs
  local b n
  setup
  for b in "$H" "$S"; do
    for n in alpha beta; do
      mkdir -p "$b/mount/$n/$n" "$b/mount/$n/.unison"
      ln -s "$b/mount/$n/$n" "$b/$n"
      echo "$b/volume/$n.hc $b/mount/$n" >> "$H/.vcmock"
    done
  done
}
sync_run() { PATH="$BIN:$PATH" HOME="$H" VERA_SYNC_VOLUMES_DIR="$VOLS" env -u UNISON "$PROJECT_ROOT/bin/sync_volumes.sh" --dry-run "$@" 2>&1 </dev/null; }
summary() { sed -n '/^Per-repository outcomes:/,$p' <<< "$1"; }

sync_setup
out=$(sync_run -c alpha mySSD); rc=$?
if summary "$out" | grep -qE ' alpha$' && ! summary "$out" | grep -qE ' beta$' \
   && grep -qF "Discovered VeraCrypt container(s): alpha" <<< "$out"; then
  pass "sync -c alpha mySSD: alpha only in the run and the summary"
else
  fail "sync -c alpha: rc=$rc"; echo "$out"
fi

sync_setup
out=$(sync_run -c alpha -c nope mySSD); rc=$?
if [ "$rc" -eq 1 ] && grep -qF "not a container mounted from '$S': nope" <<< "$out" \
   && ! grep -q "Would run.*unison" <<< "$out"; then
  pass "sync -c unknown: exit 1 naming it, nothing synced"
else
  fail "sync -c unknown: rc=$rc"; echo "$out"
fi

sync_setup
out=$(sync_run -c vera-state mySSD); rc=$?
[ "$rc" -eq 1 ] && grep -qF "never synced itself" <<< "$out" \
  && pass "sync -c vera-state: refused" || { fail "sync -c vault: rc=$rc"; echo "$out"; }

sync_setup; mkdir -p "$H/notes"
out=$(sync_run -c alpha -d notes --plain-peer beta mySSD); rc=$?
[ "$rc" -eq 1 ] && grep -qF -- "--plain-peer beta: 'beta' is not in this run" <<< "$out" \
  && pass "sync -c with --plain-peer outside the run: still refused" || { fail "sync -c plain-peer: rc=$rc"; echo "$out"; }

sync_setup
out=$(sync_run -c nope -r peer); rc=$?
if [ "$rc" -eq 1 ] && grep -qF "outside the paths remote mode keeps without -a" <<< "$out" \
   && ! grep -q "MOCK-SSH" "$VCLOG"; then
  pass "sync -r -c unknown: refused with the -a hint, before any peer probe"
else
  fail "sync -r -c unknown: rc=$rc"; echo "$out"; cat "$VCLOG"
fi

#############################################################################
echo "1b. a container veracrypt refuses is reported as not mounted"
#############################################################################
setup; : > "$S/volume/.beta.vera-clone"
out=$(MOCK_MOUNT_FAIL=beta run mount_veracrypt.sh -c alpha -c beta mySSD); rc=$?
if [ "$rc" -eq 1 ] && mounted "$S/mount/alpha" && [ -L "$S/alpha" ] \
   && ! mounted "$S/mount/beta" && [ ! -e "$S/beta" ] && [ -f "$S/volume/.beta.vera-clone" ] \
   && grep -qF "veracrypt could not mount '$S/volume/beta.hc'" <<< "$out" \
   && grep -qF "ERROR: Could not mount: beta" <<< "$out" \
   && ! grep -qF "mounted but not linked" <<< "$out" && ! grep -qF "Mounted but not linked" <<< "$out"; then
  pass "veracrypt fails on beta: 'could not mount', no 'mounted but not linked', marker kept, alpha still mounted, exit 1"
else
  fail "failed mount: rc=$rc"; echo "$out"
fi

#############################################################################
echo "4. an option after the name is refused, never dropped"
#############################################################################
late() {  # <what> <expected pattern> <script> <args...>: exit 1, nothing done
  local what="$1" pat="$2" script="$3" out rc
  shift 3
  out=$(run "$script" "$@"); rc=$?
  if [ "$rc" -eq 1 ] && grep -qF -- "$pat" <<< "$out" && ! [ -s "$VCLOG" ] && ! grep -q "MOCK-DISKUTIL" <<< "$out"; then
    pass "$what: refused, nothing done"
  else
    fail "$what: rc=$rc, expected '$pat'"; echo "$out"; cat "$VCLOG"
  fi
}
setup; mount_all "$S"
late "unmount mySSD -c alpha" "'-c' comes after the SSD name ('mySSD')" unmount_veracrypt.sh mySSD -c alpha
mounted "$S/mount/beta" && pass "unmount mySSD -c alpha: beta still mounted" || fail "unmount mySSD -c alpha dismounted beta"
late "unmount mySSD -n" "'-n' comes after the SSD name" unmount_veracrypt.sh mySSD -n
late "unmount with two names" "unexpected argument(s) after the SSD name ('mySSD'): other" unmount_veracrypt.sh mySSD other
setup
late "mount mySSD -c alpha" "'-c' comes after the SSD name" mount_veracrypt.sh mySSD -c alpha
sync_setup; : > "$VCLOG"
late "sync mySSD -c alpha" "'-c' comes after the SSD name" sync_volumes.sh --dry-run mySSD -c alpha
setup
out=$(run create_veracrypt.sh box -s 10M); rc=$?
[ "$rc" -eq 1 ] && grep -qF "'-s' comes after the container name ('box')" <<< "$out" && [ ! -e "$H/volume/box" ] \
  && pass "create box -s 10M: refused, nothing created" || { fail "create box -s: rc=$rc"; echo "$out"; }
out=$(run create_veracrypt.sh -s 10M box extra); rc=$?
[ "$rc" -eq 1 ] && grep -qF "unexpected argument(s) after the container name ('box'): extra" <<< "$out" && [ ! -e "$H/volume/box" ] \
  && pass "create with two names: refused" || { fail "create two names: rc=$rc"; echo "$out"; }
out=$(run create_veracrypt.sh -s 10M box --dry-run); rc=$?
[ "$rc" -eq 0 ] && pass "create box --dry-run: long flags after the name still work" || { fail "create late --dry-run: rc=$rc"; echo "$out"; }
setup
out=$(printf 'alpha\n' | PATH="$BIN:$PATH" HOME="$H" "$PROJECT_ROOT/bin/delete_veracrypt.sh" alpha -i 2>&1); rc=$?
[ "$rc" -eq 1 ] && grep -qF "'-i' comes after the first container name ('alpha')" <<< "$out" && [ -f "$H/volume/alpha.hc" ] \
  && pass "delete alpha -i: refused, nothing deleted" || { fail "delete alpha -i: rc=$rc"; echo "$out"; }

if [ "$FAILED" -ne 0 ]; then
  exit 1
fi
echo "Test passed: -c selects containers on vera mount, unmount and sync; late options are refused."
