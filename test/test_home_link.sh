#!/usr/bin/env bash
# Unit test for home_link_state (lib/common.sh): the one classifier of
# ~/<name> that vera create, vera mount and vera create --clone share
# (docs/spec.md "The home link").
#
# Runs in a scratch, canonicalized base directory. Never touches real
# containers or the real home.
#
# COVERS: create.container

set -u

# make test runs every test as `sh <file>`; bash's posix mode cannot
# parse lib/common.sh (process substitution). Re-run as plain bash.
case ":${SHELLOPTS:-}:" in
  *:posix:*) exec bash "$0" "$@" ;;
esac

usage() {
  cat <<EOF
Usage: $0 [-h|--help]
  Unit test for home_link_state: free, ours (absolute, relative, trailing
  slash, '//' and '/./' spellings, live or dangling), foreign-link (another
  target, live or dangling, or through '..'), and occupied (directory,
  file, fifo).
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

B=$(cd "$(mktemp -d /tmp/home_link_test.XXXX)" && pwd -P)
trap 'rm -rf "$B"' EXIT

# shellcheck source=../lib/common.sh
. "$PROJECT_ROOT/lib/common.sh"

expect() {  # <name> <state> <what>
  local got
  got=$(home_link_state "$B" "$1")
  if [ "$got" = "$2" ]; then pass "$3: $2"; else fail "$3: expected $2, got '$got'"; fi
}

expect absent free "no entry"

mkdir -p "$B/mount/c1/c1"
ln -s "$B/mount/c1/c1" "$B/c1"
expect c1 ours "link to the internal dir"

ln -s "$B/mount/c2/c2" "$B/c2"
expect c2 ours "expected target, container not mounted (dangling)"

mkdir -p "$B/elsewhere"
ln -s "$B/elsewhere" "$B/c3"
expect c3 foreign-link "link to another directory"

ln -s "$B/nowhere" "$B/c4"
expect c4 foreign-link "dangling link to another target"

mkdir -p "$B/mount/c5/c5"
ln -s "mount/c5/c5" "$B/c5"
expect c5 ours "relative link to the internal dir"

# Other spellings of the same target are ours too; normalization is
# lexical, so it holds while the container is dismounted (dangling).
mkdir -p "$B/mount/r1/r1"
ln -s "mount/r1/r1/" "$B/r1"
expect r1 ours "relative link with a trailing slash"
ln -s "mount/r2/r2/" "$B/r2"
expect r2 ours "relative link with a trailing slash, dangling"
ln -s "$B//mount/./r3/r3/" "$B/r3"
expect r3 ours "absolute link with '//', '/./' and a trailing slash, dangling"
ln -s "./mount/r4/r4" "$B/r4"
expect r4 ours "relative link starting './'"
ln -s "mount/r5/other" "$B/r5"
expect r5 foreign-link "relative link to another directory"
ln -s "../elsewhere/mount/r6/r6" "$B/r6"
expect r6 foreign-link "relative link through '..' (left as written)"

mkdir "$B/c6"
expect c6 occupied "real directory"

echo data > "$B/c7"
expect c7 occupied "regular file"

mkfifo "$B/c8"
expect c8 occupied "fifo"

if [ "$FAILED" -ne 0 ]; then
  exit 1
fi
echo "Test passed: home_link_state classifies ~/<name> as the spec says."
