#!/usr/bin/env bash
# Unit test for the tree fill helpers in lib/common.sh:
# vera_tree_prescan, vera_tree_fill, vera_tree_verify.
#
# Builds attribute-rich trees under a scratch dir and copies them into a
# Journaled HFS+ image attached without owners (the shape of a vera
# container's inner filesystem). hdiutil needs no sudo; no veracrypt.
# Skips the fill and verify cases when hdiutil cannot attach an image.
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
  Unit test for the create --from fill helpers: the pre-scan lists FIFOs, sockets,
  unreadable entries and deny-delete file ACLs and passes a deny-delete
  directory; ditto fills an HFS+ image and the verify passes it, reporting
  setgid, sticky and inherited ACL entries as not carried; every kind of damage to
  the copy is reported; --checksum catches a same-size, same-mtime edit.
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
has_line() {  # <label> <output> <line>
  if printf '%s\n' "$2" | grep -qxF -- "$3"; then pass "$1"; else fail "$1: no line '$3' in:"; printf '%s\n' "$2" | sed 's/^/    /'; fi
}
lacks_kind() {  # <label> <output> <kind>
  if printf '%s\n' "$2" | grep -q "^$3	"; then fail "$1: unexpected $3 line in:"; printf '%s\n' "$2" | sed 's/^/    /'; else pass "$1"; fi
}

TEST_DIR=$(cd "$(mktemp -d /tmp/vu158_fill.XXXX)" && pwd -P)
MNT="$TEST_DIR/mnt"
# /tmp is group wheel; setgid on a directory needs a group we belong to.
chgrp "$(id -g)" "$TEST_DIR"
cleanup() {
  hdiutil detach -quiet -force "$MNT" 2>/dev/null
  chflags -R nouchg "$TEST_DIR" 2>/dev/null
  chmod -R u+rwx "$TEST_DIR" 2>/dev/null
  find "$TEST_DIR" -exec chmod -N {} + 2>/dev/null
  rm -rf "$TEST_DIR"
}
trap cleanup EXIT
TAB=$(printf '\t')

echo "vera_tree_prescan"

C="$TEST_DIR/clean"
mkdir -p "$C/sub"
printf 'x\n' > "$C/sub/f"
ln -s missing "$C/dangling"
mkdir "$C/docs"; chmod +a "everyone deny delete" "$C/docs"   # like ~/Documents
out=$(vera_tree_prescan "$C"); rc=$?
check "clean tree (deny-delete dir allowed): rc" "$rc" 0
check "clean tree: output" "$out" ""

B="$TEST_DIR/bad"
mkdir -p "$B/ok" "$B/lockdir"
printf 'x\n' > "$B/ok/f"
mkfifo "$B/a_fifo"
printf 'x\n' > "$B/locked"; chmod 000 "$B/locked"
printf 'x\n' > "$B/lockdir/inner"; chmod 000 "$B/lockdir"
printf 'x\n' > "$B/acl file"; chmod +a "everyone deny delete" "$B/acl file"
have_sock=false
if python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$B/a_sock" 2>/dev/null; then
  have_sock=true
fi
out=$(vera_tree_prescan "$B"); rc=$?
check "bad tree: rc" "$rc" 1
has_line "fifo listed" "$out" "fifo${TAB}$B/a_fifo"
has_line "mode-000 file listed" "$out" "unreadable${TAB}$B/locked"
has_line "mode-000 dir listed" "$out" "unreadable${TAB}$B/lockdir"
has_line "deny-delete file ACL listed (name with a space)" "$out" "acl-deny-delete${TAB}$B/acl file"
if [ "$have_sock" = true ]; then
  has_line "socket listed" "$out" "socket${TAB}$B/a_sock"
else
  echo "  note: python3 could not bind a socket; socket case skipped"
fi
check "nothing else listed" "$(printf '%s\n' "$out" | grep -c "ok/f")" 0
echo "  note: device nodes need sudo to create; the device case is untested here"
chmod 700 "$B/lockdir"

out=$(vera_tree_prescan "$B/ok/f" 2>/dev/null); rc=$?
check "file as root: rc" "$rc" 2

if ! hdiutil create -quiet -size 16m -type SPARSE -fs "Journaled HFS+" -volname vu158fill "$TEST_DIR/img" \
   || ! mkdir -p "$MNT" \
   || ! hdiutil attach -quiet -nobrowse -owners off -mountpoint "$MNT" "$TEST_DIR/img.sparseimage"; then
  echo "  note: hdiutil could not create or attach an HFS+ image; fill and verify cases skipped"
  [ "$FAILED" -ne 0 ] && { echo "test_tree_fill: FAILED"; exit 1; }
  echo "test_tree_fill: all checks passed (fill/verify skipped)"
  exit 0
fi

echo "vera_tree_fill + vera_tree_verify"

# Attribute-rich source tree.
S="$TEST_DIR/src"
mkdir -p "$S/d/deep" "$S/inh"
printf 'hello\n' > "$S/f"
chmod 640 "$S/f"
xattr -w user.small q "$S/f"
xattr -w user.big "$(head -c 150000 /dev/zero | tr '\0' x)" "$S/f"
printf 'fork' > "$S/forked"; printf 'rsrc' > "$S/forked/..namedfork/rsrc"
printf 'acl\n' > "$S/acl_allow"; chmod +a "everyone allow read" "$S/acl_allow"
mkdir "$S/docs"; chmod +a "everyone deny delete" "$S/docs"
chmod +a "everyone allow read,file_inherit,directory_inherit" "$S/inh"
printf 'child\n' > "$S/inh/child"          # gets an inherited entry
printf 'link\n' > "$S/d/deep/h"
ln "$S/d/deep/h" "$S/h2"                   # hard link across dirs
ln -s f "$S/rel_link"
ln -s nowhere "$S/dangling"
ln -s d "$S/dir_link"
mkdir -m 2750 "$S/setgid_dir"
mkdir "$S/sticky"; chmod 1777 "$S/sticky"
printf 'e\n' > "$S/$(printf 'caf\303\251')"   # NFC name, stored NFD on HFS+
printf 'old\n' > "$S/old"; touch -t 200001020304.05 "$S/old"
printf 'hid\n' > "$S/hidden"; chflags hidden,nodump "$S/hidden"
printf 'ro\n' > "$S/frozen"; chflags uchg "$S/frozen"
touch -t 201001010000 "$S/d"
touch -t 201101010000 "$S"
chmod 750 "$S"

mkdir "$MNT/c1"
vera_tree_fill "$S" "$MNT/c1"; rc=$?
check "fill: rc" "$rc" 0
check "fill: root mode" "$(stat -f '%Lp' "$MNT/c1")" 750
check "fill: root mtime" "$(stat -f '%m' "$MNT/c1")" "$(stat -f '%m' "$S")"

out=$(vera_tree_verify "$S" "$MNT/c1"); rc=$?
check "verify clean copy: rc" "$rc" 0
has_line "setgid reported not carried" "$out" "not-carried${TAB}./setgid_dir${TAB}setgid"
has_line "sticky reported not carried" "$out" "not-carried${TAB}./sticky${TAB}sticky"
has_line "inherited ACL reported not carried" "$out" "not-carried${TAB}./inh/child${TAB}inherited acl"
check "verify clean copy: only not-carried lines" \
  "$(printf '%s\n' "$out" | grep -vc '^not-carried')" 0

out=$(vera_tree_verify --checksum "$S" "$MNT/c1"); rc=$?
check "verify --checksum clean copy: rc" "$rc" 0
lacks_kind "no content line on a clean copy" "$out" content

# Work files go where --work says and are removed afterwards.
mkdir "$TEST_DIR/work"
vera_tree_verify --work "$TEST_DIR/work" "$S" "$MNT/c1" > /dev/null
check "--work dir left empty" "$(ls -A "$TEST_DIR/work")" ""

# Fill refuses a non-empty destination and reports a failing ditto.
out=$(vera_tree_fill "$S" "$MNT/c1" 2>&1); rc=$?
check "fill into non-empty dir: rc" "$rc" 1
mkdir "$MNT/ro"; chmod 500 "$MNT/ro"
out=$(vera_tree_fill "$S" "$MNT/ro" 2>&1); rc=$?
check "fill into unwritable dir: rc" "$rc" 1
case "$out" in *"ditto exited"*) pass "ditto failure named" ;; *) fail "ditto failure not named: $out" ;; esac
chmod 700 "$MNT/ro"

# Damage the copy, one kind per path.
D="$MNT/c1"
chflags nouchg "$D/frozen"
chmod 600 "$D/f"                                   # mode
rm "$D/old"                                        # missing
printf 'x\n' > "$D/extra_file"                     # extra
touch -t 201501010000 "$D/hidden"                  # mtime
printf 'more\n' >> "$D/acl_allow"                  # size (and mtime)
rm "$D/rel_link"; ln -s old "$D/rel_link"          # target
rm "$D/h2"; cp "$S/h2" "$D/h2"                     # hard link broken
xattr -d user.small "$D/f"                         # xattr missing
chmod -a "everyone allow read" "$D/acl_allow"      # acl
chflags nohidden "$D/$(printf 'caf\303\251')" 2>/dev/null; chflags hidden "$D/$(printf 'caf\303\251')"  # flags
rm "$D/dir_link"; mkdir "$D/dir_link"              # type
out=$(vera_tree_verify "$S" "$D"); rc=$?
check "verify damaged copy: rc" "$rc" 1
has_line "mode reported" "$out" "mode${TAB}./f${TAB}640 -> 600"
has_line "missing reported" "$out" "missing${TAB}./old"
has_line "extra reported" "$out" "extra${TAB}./extra_file"
case "$out" in *"mtime${TAB}./hidden${TAB}"*) pass "mtime reported" ;; *) fail "mtime not reported: $out" ;; esac
case "$out" in *"size${TAB}./acl_allow${TAB}"*) pass "size reported" ;; *) fail "size not reported: $out" ;; esac
has_line "target reported" "$out" "target${TAB}./rel_link"
# Reported under whichever name of the pair the walk meets second.
case "$out" in *"hardlink${TAB}./h2"*|*"hardlink${TAB}./d/deep/h"*) pass "hard link reported" ;; *) fail "hard link not reported: $out" ;; esac
has_line "xattr reported" "$out" "xattr${TAB}./f${TAB}user.small missing"
has_line "acl reported" "$out" "acl${TAB}./acl_allow"
case "$out" in *"flags${TAB}./caf"*) pass "flags reported (NFC name looked up on NFD copy)" ;; *) fail "flags not reported: $out" ;; esac
has_line "type reported" "$out" "type${TAB}./dir_link"

# Same size, same mtime, different bytes: only --checksum sees it.
mkdir "$MNT/c2"
vera_tree_fill "$S" "$MNT/c2" || fail "second fill failed"
chflags nouchg "$MNT/c2/frozen"
printf 'HELLO\n' > "$MNT/c2/f.tmp"; cat "$MNT/c2/f.tmp" > "$MNT/c2/f"; rm "$MNT/c2/f.tmp"
touch -r "$S/f" "$MNT/c2/f"
chflags uchg "$MNT/c2/frozen"
touch -r "$S" "$MNT/c2"
out=$(vera_tree_verify "$S" "$MNT/c2"); rc=$?
check "same-size edit without --checksum: rc" "$rc" 0
out=$(vera_tree_verify --checksum "$S" "$MNT/c2"); rc=$?
check "same-size edit with --checksum: rc" "$rc" 1
has_line "content reported" "$out" "content${TAB}./f"

out=$(vera_tree_verify "$S" 2>/dev/null); rc=$?
check "verify usage error: rc" "$rc" 2

hdiutil detach -quiet "$MNT"

if [ "$FAILED" -ne 0 ]; then
  echo "test_tree_fill: FAILED"
  exit 1
fi
echo "test_tree_fill: all checks passed"
