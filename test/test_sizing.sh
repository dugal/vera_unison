#!/usr/bin/env bash
# Unit test for the container sizing helpers in lib/common.sh:
# vera_tree_measure, vera_size_for_need, vera_size_bytes.
#
# Builds real trees under a scratch dir (sparse file, hard links, many
# small files, a symlink, extended attributes) and checks the measure
# against values computed by hand from the documented rule. Touches
# nothing outside the scratch dir; no sudo, no veracrypt.
#
# COVERS: create.container
# COVERS: create.from-directory

set -u

# make test runs each test with `sh`, which is bash in POSIX mode and cannot
# parse lib/common.sh (process substitution). Re-run as plain bash.
case ":${SHELLOPTS:-}:" in
  *:posix:*) exec bash "$0" "$@" ;;
esac

usage() {
  cat <<EOF
Usage: $0 [-h|--help]
  Unit test for the create --from sizing helpers: a sparse file counts at its
  apparent size, hard links count once, every entry adds 1K, symlinks take
  a block, xattr bytes are added; an unreadable entry or a non-directory
  fails with no output; the size rule and the --size parser.
  Example: $0
EOF
}
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1
# shellcheck source=../lib/common.sh
source lib/common.sh

FAILED=0
fail() { echo "Test failed: $*"; FAILED=1; }
pass() { echo "  ok: $*"; }
check() {  # <label> <got> <want>
  if [ "$2" = "$3" ]; then pass "$1 = $3"; else fail "$1: got '$2', want '$3'"; fi
}

TEST_DIR=$(cd "$(mktemp -d /tmp/vu158_sizing.XXXX)" && pwd -P)
trap 'chmod -R u+rwx "$TEST_DIR" 2>/dev/null; rm -rf "$TEST_DIR"' EXIT

echo "vera_tree_measure"

T="$TEST_DIR/tree"
mkdir -p "$T/small"
head -c 10000 /dev/zero > "$T/a"                 # 12288 rounded
ln "$T/a" "$T/a2"                                # hard links: data once
ln "$T/a" "$T/a3"
dd if=/dev/zero of="$T/sp" bs=1 seek=67108863 count=1 2>/dev/null  # sparse 64M
i=0
while [ $i -lt 200 ]; do printf x > "$T/small/f$i"; i=$((i + 1)); done  # 200 x 4096
ln -s a "$T/l"                                   # symlink: one block
: > "$T/x"
xattr -w user.big "$(head -c 5000 /dev/zero | tr '\0' x)" "$T/x"
xattr -w user.s q "$T/x"
: > "$T/empty"

alloc_kb=$(du -k "$T/sp" | awk '{print $1}')
if [ "$alloc_kb" -lt 1024 ]; then
  pass "sparse fixture is sparse on this filesystem (${alloc_kb}K allocated)"
else
  echo "  note: sparse fixture not sparse here (${alloc_kb}K); apparent-size check still runs"
fi

out=$(vera_tree_measure "$T"); rc=$?
check "rc" "$rc" 0
read -r need data entries xattr <<EOM
$out
EOM
want_data=$(( 12288 + 67108864 + 200 * 4096 + 4096 ))
want_entries=209   # root, a a2 a3, sp, small + 200, l, x, empty
want_xattr=5001
check "data" "$data" "$want_data"
check "entries" "$entries" "$want_entries"
check "xattr" "$xattr" "$want_xattr"
check "need" "$need" "$(( want_data + want_entries * 1024 + want_xattr ))"

# Hard links count once whichever name the walk meets first.
H="$TEST_DIR/links"
mkdir -p "$H/d1" "$H/d2"
head -c 5000 /dev/zero > "$H/d2/z"
ln "$H/d2/z" "$H/d1/z"
out=$(vera_tree_measure "$H")
check "hard link across dirs: data" "$(echo "$out" | awk '{print $2}')" 8192

# A tree that crosses a mount takes the %d path and still measures every
# entry, with hard links on the mounted filesystem counted once. Uses an
# hdiutil HFS+ image attached without sudo; skipped if hdiutil cannot.
X="$TEST_DIR/cross"
mkdir -p "$X/mnt"
head -c 5000 /dev/zero > "$X/outer"
if hdiutil create -quiet -size 4m -fs HFS+ -volname vu158 "$TEST_DIR/img.dmg" \
   && hdiutil attach -quiet -nobrowse -mountpoint "$X/mnt" "$TEST_DIR/img.dmg"; then
  trap 'hdiutil detach -quiet "$X/mnt" 2>/dev/null; chmod -R u+rwx "$TEST_DIR" 2>/dev/null; rm -rf "$TEST_DIR"' EXIT
  head -c 5000 /dev/zero > "$X/mnt/inner"
  ln "$X/mnt/inner" "$X/mnt/inner2"
  # Expected data and entries from a find that ignores the mount's own
  # housekeeping names (.fseventsd etc.) the same way the measure sees them.
  want_entries=$(find "$X" | wc -l | tr -d ' ')
  out=$(vera_tree_measure "$X"); rc=$?
  check "cross-mount: rc" "$rc" 0
  got_entries=$(echo "$out" | awk '{print $3}')
  check "cross-mount: entries" "$got_entries" "$want_entries"
  got_data=$(echo "$out" | awk '{print $2}')
  # outer (8192) + inner once (8192) + whatever the volume put there itself
  extra=$(find "$X/mnt" -mindepth 1 \( -type f -o -type l \) ! -name inner ! -name inner2 \
    -exec stat -f '%z' {} + 2>/dev/null | awk '{ s += int(($1 + 4095) / 4096) * 4096 } END { printf "%d", s }')
  check "cross-mount: data" "$got_data" "$(( 8192 + 8192 + extra ))"
  hdiutil detach -quiet "$X/mnt"
else
  echo "  note: hdiutil could not create or attach an image; cross-mount case skipped"
fi

# Empty directory: one entry, nothing else.
E="$TEST_DIR/emptydir"
mkdir -p "$E"
check "empty dir" "$(vera_tree_measure "$E")" "1024 0 1 0"

# Not a directory: rc 1, no stdout.
out=$(vera_tree_measure "$T/a" 2>/dev/null); rc=$?
check "file as root: rc" "$rc" 1
check "file as root: stdout" "$out" ""
out=$(vera_tree_measure "$TEST_DIR/missing" 2>/dev/null); rc=$?
check "missing root: rc" "$rc" 1

# Unreadable subdirectory: rc 1, no partial measure.
U="$TEST_DIR/unread"
mkdir -p "$U/locked"
: > "$U/locked/f"
chmod 000 "$U/locked"
out=$(vera_tree_measure "$U" 2>/dev/null); rc=$?
check "unreadable entry: rc" "$rc" 1
check "unreadable entry: stdout" "$out" ""
chmod 700 "$U/locked"

echo "vera_size_for_need"
M=1048576
check "0 bytes" "$(vera_size_for_need 0)" 64
check "1 byte" "$(vera_size_for_need 1)" 65
check "100M (floor wins)" "$(vera_size_for_need $((100 * M)))" 164
check "256M (tie)" "$(vera_size_for_need $((256 * M)))" 320
check "1G (x1.25 wins)" "$(vera_size_for_need $((1024 * M)))" 1280
check "1G+1 rounds up" "$(vera_size_for_need $((1024 * M + 1)))" 1281
check "fixture tree" "$(vera_size_for_need "$need")" \
  "$(( (need + 64 * M + M - 1) / M ))"

echo "vera_size_bytes"
check "512" "$(vera_size_bytes 512)" 512
check "10K" "$(vera_size_bytes 10K)" 10240
check "10M" "$(vera_size_bytes 10M)" $((10 * M))
check "1g" "$(vera_size_bytes 1g)" 1073741824
check "2T" "$(vera_size_bytes 2T)" 2199023255552
check "010M (no octal)" "$(vera_size_bytes 010M)" $((10 * M))
for bad in "" M 1.5G -1M 10X "1 M"; do
  out=$(vera_size_bytes "$bad"); rc=$?
  if [ "$rc" -eq 1 ] && [ -z "$out" ]; then pass "refuses '$bad'"; else fail "accepted '$bad' -> '$out'"; fi
done

if [ "$FAILED" -ne 0 ]; then
  echo "test_sizing: FAILED"
  exit 1
fi
echo "test_sizing: all checks passed"
