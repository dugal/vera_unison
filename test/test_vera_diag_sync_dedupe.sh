#!/usr/bin/env bash
# Test script for `vera diag sync` discovery under $HOME, deduped.
#
# COVERS: diag.sync-subcommand
#
# A container mounted both locally ($HOME/mount/<name>) and from an SSD
# (/Volumes/<SSD>/mount/<name>) used to get two identical `== <name> ==`
# sections, because discovery took the basename of every veracrypt mount
# point. Discovery now keeps only mount points under $HOME, each name once,
# as `vera sync` does for its local side. A container mounted only from an
# SSD is not a bare-diag subject.
#
# Runs against a synthetic $HOME with a PATH-injected veracrypt mock. No
# sudo, no network, no real containers.

set -u

usage() {
  cat <<EOF
Usage: $0 [-h|--help]
  Unit test for vera diag sync discovery: \$HOME only, deduped.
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

TEST_DIR=$(mktemp -d /tmp/vu107_test.XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
BIN="$TEST_DIR/bin"
mkdir -p "$H/.unison" "$BIN"

for n in personal amazon; do
  mkdir -p "$H/mount/$n/$n" "$H/mount/$n/.unison"
  ln -s "$H/mount/$n/$n" "$H/$n"
done

# personal: mounted locally AND from the SSD. amazon: locally only.
# ssdonly: mounted only from the SSD -- not a bare-diag subject.
cat > "$BIN/veracrypt" <<MOCK
#!/usr/bin/env bash
case "\$*" in
  *"--text --list"*)
    echo "1: /Volumes/dougtechSSD/volume/personal /dev/disk90 /Volumes/dougtechSSD/mount/personal"
    echo "2: $H/volume/personal /dev/disk91 $H/mount/personal"
    echo "3: $H/volume/amazon /dev/disk92 $H/mount/amazon"
    echo "4: /Volumes/dougtechSSD/volume/ssdonly /dev/disk93 /Volumes/dougtechSSD/mount/ssdonly"
    ;;
esac
MOCK
chmod +x "$BIN/veracrypt"

out=$(PATH="$BIN:$PATH" HOME="$H" UNISON="$H/.unison" \
  "$PROJECT_ROOT/bin/vera_diag.sh" sync 2>&1 </dev/null); rc=$?

[ "$rc" -eq 0 ] && pass "diag sync rc 0" || fail "diag sync rc $rc"$'\n'"$out"

count() { grep -c "^== $1 ==\$" <<< "$out"; }

[ "$(count personal)" -eq 1 ] && pass "personal (local + SSD mount) reported once" \
  || fail "personal reported $(count personal) times (want 1)"$'\n'"$out"
[ "$(count amazon)" -eq 1 ] && pass "amazon (local only) reported once" \
  || fail "amazon reported $(count amazon) times (want 1)"$'\n'"$out"
[ "$(count ssdonly)" -eq 0 ] && pass "ssdonly (SSD mount only) not discovered" \
  || fail "ssdonly reported $(count ssdonly) times (want 0)"$'\n'"$out"

# Explicit names are untouched by discovery.
out=$(PATH="$BIN:$PATH" HOME="$H" UNISON="$H/.unison" \
  "$PROJECT_ROOT/bin/vera_diag.sh" sync ssdonly 2>&1 </dev/null)
[ "$(count ssdonly)" -eq 1 ] && pass "explicit name still reported" \
  || fail "explicit 'ssdonly' not reported"$'\n'"$out"

if [ "$FAILED" -ne 0 ]; then
  echo "test_vera_diag_sync_dedupe: FAILED"
  exit 1
fi
echo "Test passed: vera diag sync discovers \$HOME mounts once each."
