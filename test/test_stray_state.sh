#!/usr/bin/env bash
# Test script for the stray-unison-state helpers in lib/common.sh:
# stray_unison_state (the $HOME walk) and stray_path_facts (per-path facts).
#
# Sources lib/common.sh in-process against a scratch, canonicalized $HOME with
# synthetic archive headers. A real second device is not mounted: the -xdev
# boundary is checked by asserting the walk passes -xdev to find, and a
# "mounted container" is mocked by adding it to the pruned set.
#
# COVERS: clean.residue

set -u

# `make test` runs each test with `sh`; lib/common.sh needs bash proper
# (process substitution), and this test sources it in-process.
if shopt -qo posix 2>/dev/null || [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi

usage() {
  cat <<EOF
Usage: $0 [-h|--help]
  Unit test for stray_unison_state and stray_path_facts: finds a
  nested .unison with 8-hex archives and a deep unison.log; skips the dir in
  use, the dormant dir, ~/Library, a symlinked .unison and a pruned mount.
  Example: $0
EOF
}
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1
# shellcheck source=../lib/common.sh
source "$PROJECT_ROOT/lib/common.sh"

FAILED=0
fail() { echo "Test failed: $*"; FAILED=1; }
pass() { echo "  ok: $*"; }

TEST_DIR=$(mktemp -d /tmp/vu110_test.XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
U="$H/.unison"
OLD="$H/home/.unison"
LIB="$H/Library/Application Support/Unison"
MNT="$H/mount/box"

write_ar() {  # <file> <own root> <other root>
  printf 'Unison archive format 22\nArchive for root //oldhost/%s synchronizing roots //oldpeer/%s, //oldhost/%s\n\001\002' \
    "$2" "$3" "$2" > "$1"
}

build_fixture() {
  rm -rf "$H"
  mkdir -p "$U" "$OLD/bak-arch" "$H/projects/a/b/c" "$MNT/box/.unison" \
           "$H/.Trash/x/.unison" "$H/elsewhere/.unison" "$LIB/nested/.unison"
  # in use
  write_ar "$U/ar0123456789abcdef0123456789abcdef" "/Users/test/plain" "/Users/test/plain"
  echo log > "$U/unison.log"
  echo log > "$H/unison.log"                 # top level: stray_unison_logs' class
  # stray: pre-vera ~/home/.unison with 8-hex names, a lock, a backup dir
  write_ar "$OLD/ar1a2b3c4d" "/home/peer/home" "/home/peer/home"
  write_ar "$OLD/ar5e6f7a8b" "/home/peer/home" "/home/peer/home"   # same pair: one root line
  printf 'not an archive\n' > "$OLD/ar99887766"
  : > "$OLD/lk0badf00d"
  echo fp > "$OLD/fp1a2b3c4d"
  echo junk > "$OLD/arNOTHEX"                # not a state name
  write_ar "$OLD/bak-arch/arcafebabe" "/home/peer/old" "/home/peer/old"
  echo log > "$OLD/unison.log"               # inside a stray dir: not listed alone
  touch -t 202103040000 "$OLD"/* "$OLD/bak-arch/arcafebabe"
  touch -t 200601020000 "$OLD/lk0badf00d"
  # stray: a deep log
  echo log > "$H/projects/a/b/c/unison.log.3"
  # skipped: symlinked .unison, pruned mount, Trash, Library
  ln -s "$H/elsewhere/.unison" "$H/projects/.unison"
  write_ar "$MNT/box/.unison/arfeedface" "/Users/test/box" "/Users/test/box"
  echo log > "$H/.Trash/x/unison.log"
  echo log > "$LIB/nested/unison.log"
}

# The walk with $MNT pruned, standing in for a different-device mount.
stray_with_mount() {
  stray_prune_paths() { printf '%s\n' "$1/Library" "$1/.Trash" "$MNT"; }
  HOME="$H" stray_unison_state
}

#############################################################################
echo "1. walk finds the nested .unison and the deep log, skips the rest"
build_fixture
out=$(stray_with_mount)
want=$(printf 'dir %s\ndir %s\nlog %s\n' "$H/elsewhere/.unison" "$OLD" "$H/projects/a/b/c/unison.log.3")
[ "$(LC_ALL=C sort <<< "$out")" = "$(LC_ALL=C sort <<< "$want")" ] \
  && pass "exactly ~/home/.unison, the unlinked ~/elsewhere/.unison and the deep log" \
  || fail "walk output: got [$out] want [$want]"
grep -qF "$U" <<< "$out" && [ "$(grep -cF "dir $U" <<< "$out")" -ne 0 ] && fail "in-use dir listed"
grep -qF "$H/projects/.unison" <<< "$out" && fail "symlinked .unison listed"
grep -qF "$MNT" <<< "$out" && fail "pruned mount entered"
grep -qF "/.Trash/" <<< "$out" && fail "~/.Trash entered"
grep -qF "/Library/" <<< "$out" && fail "~/Library entered"
grep -qxF "log $H/unison.log" <<< "$out" && fail "top-level unison.log listed (stray_unison_logs owns it)"
grep -qF "$OLD/unison.log" <<< "$out" && fail "log inside a stray dir listed separately"

#############################################################################
echo "2. the walk passes -xdev and starts at the resolved \$HOME"
build_fixture
ln -s "$H" "$TEST_DIR/homelink"
find() { printf '%s\n' "$*" >> "$TEST_DIR/find.args"; command find "$@"; }
HOME="$TEST_DIR/homelink" stray_unison_state > /dev/null
unset -f find
grep -q -- "^$H -xdev " "$TEST_DIR/find.args" \
  && pass "find $H -xdev ..." || fail "find args: $(cat "$TEST_DIR/find.args")"

#############################################################################
echo "3. a \$UNISON dir is not stray while \$UNISON names it"
build_fixture
rm -rf "$H/elsewhere/.unison" "$H/projects/.unison"
mkdir -p "$H/alt/.unison"
out=$(UNISON="$H/alt/.unison" stray_with_mount)
grep -qF "dir $H/alt/.unison" <<< "$out" && fail "\$UNISON dir listed as stray"
grep -qF "dir $U" <<< "$out" && fail "~/.unison listed under \$UNISON"
out=$(stray_with_mount)
grep -qF "dir $H/alt/.unison" <<< "$out" \
  && pass "\$UNISON dir in use only while \$UNISON names it" \
  || fail "~/alt/.unison not stray without \$UNISON: $out"

#############################################################################
echo "4. stray_path_facts on ~/home/.unison"
build_fixture
facts=$(stray_path_facts "$OLD")
fact() { awk -v k="$1" '$1 == k {sub(/^[^ ]* /, ""); print}' <<< "$facts"; }
[ "$(fact entries)" = 9 ] || fail "entries: $(fact entries) (want 9)"
[ -n "$(fact size_kb)" ] && [ "$(fact size_kb)" -gt 0 ] || fail "size_kb: $(fact size_kb)"
[ "$(fact newest)" = 2021-03-04 ] || fail "newest: $(fact newest) (want 2021-03-04)"
[ "$(fact state)" = 6 ] || fail "state: $(fact state) (want 6: 4 ar, 1 fp, 1 lk)"
[ "$(fact unrecognized)" = 1 ] || fail "unrecognized: $(fact unrecognized) (want 1)"
roots=$(fact root)
[ "$(printf '%s\n' "$roots" | LC_ALL=C sort)" = "$(printf '%s\n' \
  "/home/peer/home <-> //oldpeer//home/peer/home" \
  "/home/peer/old <-> //oldpeer//home/peer/old" | LC_ALL=C sort)" ] \
  || fail "roots: [$roots]"
[ "$FAILED" -eq 0 ] && pass "entries, size, newest, state count, unrecognized, distinct roots"

facts=$(stray_path_facts "$H/projects/a/b/c/unison.log.3")
[ "$(fact entries)" = 1 ] && [ "$(fact state)" = 0 ] \
  && pass "facts of a log file" || fail "log facts: $facts"

#############################################################################
echo "5. nothing stray -> empty output"
build_fixture
rm -rf "$OLD" "$H/elsewhere/.unison" "$H/projects"
out=$(stray_with_mount)
[ -z "$out" ] && pass "empty" || fail "expected nothing, got: $out"

if [ "$FAILED" -ne 0 ]; then
  exit 1
fi
echo "Test passed: stray_unison_state finds stray state and skips what is in use, dormant, pruned or linked."
