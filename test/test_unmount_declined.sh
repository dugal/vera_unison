#!/usr/bin/env bash
# Test script for `vera unmount -i` declined vs failed outcomes.
#
# COVERS: unmount.containers
#
# Declining a container at the -i prompt is the operator's choice, not a
# failure: exit 0, an info line naming what was left mounted, no ERROR, and
# (SSD mode) no ejection. A failed dismount stays ERROR + exit 1.
#
# Runs under a PATH-injected veracrypt/sudo/diskutil mock and a scratch $HOME.
# SSD mode needs a real directory at /Volumes/<name>; the test borrows the
# first space-free entry there and never ejects it (diskutil is mocked to
# fail loudly if called).

set -u

usage() {
  cat <<EOF
Usage: $0 [-h|--help]
  Unit test for vera unmount -i declined/failed exit codes.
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

TEST_DIR=$(mktemp -d /tmp/vu106_test.XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
BIN="$TEST_DIR/bin"
mkdir -p "$H" "$BIN"

# The mock lists two containers whose volume files live under $LIST_BASE.
# Dismount fails for any path containing "$FAIL_ON" (empty: none fail).
cat > "$BIN/veracrypt" <<'MOCK'
#!/usr/bin/env bash
case "$*" in
  *"--text --list"*)
    echo "1: $LIST_BASE/volume/alpha /dev/disk90 $LIST_BASE/mount/alpha"
    echo "2: $LIST_BASE/volume/beta /dev/disk91 $LIST_BASE/mount/beta"
    ;;
  *--dismount*)
    if [ -n "${FAIL_ON:-}" ] && [[ "$*" == *"$FAIL_ON"* ]]; then
      echo "mock: dismount failed" >&2; exit 1
    fi
    echo "mock: dismounted"
    ;;
esac
MOCK
printf '#!/usr/bin/env bash\nexec "$@"\n' > "$BIN/sudo"
printf '#!/usr/bin/env bash\necho "MOCK-DISKUTIL $*"\n' > "$BIN/diskutil"
chmod +x "$BIN/veracrypt" "$BIN/sudo" "$BIN/diskutil"

run_unmount() {  # <answers> <list base> <fail-on> <args...>
  local answers="$1" base="$2" failon="$3"; shift 3
  printf '%s' "$answers" | PATH="$BIN:$PATH" HOME="$H" LIST_BASE="$base" \
    FAIL_ON="$failon" "$PROJECT_ROOT/bin/unmount_veracrypt.sh" "$@" 2>&1
}

# --- localhost mode -------------------------------------------------------

out=$(run_unmount $'n\ny\n' "$H" "" -i); rc=$?
[ "$rc" -eq 0 ] && pass "localhost: declined one -> rc 0" \
  || fail "localhost: declined one -> rc $rc (want 0)"$'\n'"$out"
grep -q "ERROR" <<< "$out" && fail "localhost: declined one printed ERROR"$'\n'"$out" \
  || pass "localhost: declined one -> no ERROR"
grep -q "Left mounted at your request: $H/volume/alpha" <<< "$out" \
  && pass "localhost: info line names the declined container" \
  || fail "localhost: no info line naming alpha"$'\n'"$out"

out=$(run_unmount "" "$H" "beta"); rc=$?
[ "$rc" -eq 1 ] && pass "localhost: failed dismount -> rc 1" \
  || fail "localhost: failed dismount -> rc $rc (want 1)"$'\n'"$out"
grep -q "ERROR.*Failed to unmount '$H/volume/beta'" <<< "$out" \
  && pass "localhost: failed dismount -> ERROR line" \
  || fail "localhost: no ERROR for failed dismount"$'\n'"$out"

# --- SSD mode -------------------------------------------------------------

SSD=""
for d in /Volumes/*; do
  [ -d "$d" ] || continue
  b=$(basename "$d")
  case "$b" in *[[:space:]]*) continue ;; esac
  SSD="$b"; break
done

if [ -z "$SSD" ]; then
  echo "  skip: SSD-mode cases (no space-free directory under /Volumes)"
else
  VB="/Volumes/$SSD"

  out=$(run_unmount $'n\ny\n' "$VB" "" -i "$SSD"); rc=$?
  [ "$rc" -eq 0 ] && pass "ssd: declined one -> rc 0" \
    || fail "ssd: declined one -> rc $rc (want 0)"$'\n'"$out"
  grep -q "ERROR" <<< "$out" && fail "ssd: declined one printed ERROR"$'\n'"$out" \
    || pass "ssd: declined one -> no ERROR"
  grep -q "not ejecting SSD '$SSD'" <<< "$out" \
    && pass "ssd: declined one -> not ejecting, as info" \
    || fail "ssd: no 'not ejecting' info line"$'\n'"$out"
  grep -q "MOCK-DISKUTIL" <<< "$out" && fail "ssd: declined one still ejected" \
    || pass "ssd: declined one -> diskutil not called"

  out=$(run_unmount $'n\ny\n' "$VB" "beta" -i "$SSD"); rc=$?
  [ "$rc" -eq 1 ] && pass "ssd: declined + failed -> rc 1" \
    || fail "ssd: declined + failed -> rc $rc (want 1)"$'\n'"$out"
  grep -q "ERROR.*Skipping SSD ejection" <<< "$out" \
    && pass "ssd: failed dismount -> ERROR, no eject" \
    || fail "ssd: no eject-skip ERROR"$'\n'"$out"
  grep -q "MOCK-DISKUTIL" <<< "$out" && fail "ssd: failed dismount still ejected" \
    || pass "ssd: failed dismount -> diskutil not called"
fi

if [ "$FAILED" -ne 0 ]; then
  echo "test_unmount_declined: FAILED"
  exit 1
fi
echo "Test passed: vera unmount -i declined/failed outcomes."
