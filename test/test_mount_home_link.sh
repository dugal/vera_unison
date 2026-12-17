#!/usr/bin/env bash
# Test: `vera mount` applies the home-link rule to <base>/<name>
# (docs/spec.md "The home link").
#
# COVERS: mount.containers
#
# One run mounts six containers whose ~/<name> starts in each state:
#   free     -- nothing there: the link is created
#   ours     -- the correct link: left as is
#   dir      -- a real directory: no ln (BSD ln would nest the link inside
#               it), warning, mounted but not linked
#   file     -- a regular file: no ln, warning, mounted but not linked
#   foreign  -- a link to another directory: untouched, warning naming both
#               targets
#   dangling -- a dangling link to elsewhere: untouched, warning
# The run exits 1 and names the unlinked containers; nothing is dismounted.
# A second run after moving the directory aside links it (the remedy the
# warning names) and still exits 1 for the others.
#
# Synthetic canonical $HOME, a test-local veracrypt mock that "mounts" by
# creating the internal directory, and the repo's mocks/sudo. No real
# containers, no real sudo.

set -u

usage() {
  cat <<EOF
Usage: $0 [-h|--help]
  Test that vera mount never runs ln over an existing ~/<name>, warns on
  a real directory, a regular file, a foreign link and a dangling foreign
  link, keeps every container mounted, and exits 1 when any is unlinked.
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

TEST_DIR=$(cd "$(mktemp -d /tmp/mount_home_link.XXXX)" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
BIN="$TEST_DIR/bin"
MOUNTED="$TEST_DIR/mounted"
mkdir -p "$H/volume" "$BIN" "$TEST_DIR/elsewhere"
: > "$MOUNTED"

for n in free ours dir file foreign dangling; do : > "$H/volume/$n.hc"; done
ln -s "$H/mount/ours/ours" "$H/ours"
mkdir -p "$H/dir"; printf 'plain\n' > "$H/dir/KEEP"
printf 'plain\n' > "$H/file"
ln -s "$TEST_DIR/elsewhere" "$H/foreign"
ln -s "$TEST_DIR/gone" "$H/dangling"

cat > "$BIN/veracrypt" <<MOCK
#!/usr/bin/env bash
if [[ " \$* " == *" --list "* ]]; then cat "$MOUNTED"; exit 0; fi
if [[ " \$* " == *" --dismount "* ]]; then echo "dismount \$*" >> "$TEST_DIR/dismounts"; exit 0; fi
file=""; mp=""
while [ \$# -gt 0 ]; do
  if [ "\$1" = "--mount" ]; then file="\$2"; mp="\$3"; break; fi
  shift
done
[ -n "\$mp" ] || exit 0
name=\$(basename "\$file"); name=\${name%.*}
[ "\$name" = bare ] || mkdir -p "\$mp/\$name"
echo "1 \$file 1G \$mp" >> "$MOUNTED"
MOCK
chmod +x "$BIN/veracrypt"
cp "$PROJECT_ROOT/mocks/sudo" "$BIN/sudo"; chmod +x "$BIN/sudo"

run_mount() {
  printf 'pw\n' | PATH="$BIN:$PATH" HOME="$H" \
    "$PROJECT_ROOT/bin/mount_veracrypt.sh" --stdin "$@" 2>&1
}

out=$(run_mount); rc=$?

#############################################################################
# 1. Exit code and summary.
#############################################################################
if [ "$rc" -eq 1 ]; then pass "exits 1 when a container is left unlinked"
else fail "exit $rc, expected 1"; echo "$out"; fi
summary=$(grep '^ERROR: Mounted but not linked:' <<< "$out")
for n in dir file foreign dangling; do
  if grep -qw "$n" <<< "$summary"; then pass "summary names $n"
  else fail "summary does not name $n: '$summary'"; fi
done
for n in free ours; do
  if grep -qw "$n" <<< "$summary"; then fail "summary names linked container $n"
  else pass "summary omits linked container $n"; fi
done

#############################################################################
# 2. Every container is mounted; nothing is dismounted.
#############################################################################
for n in free ours dir file foreign dangling; do
  if grep -q "$H/mount/$n\$" "$MOUNTED"; then pass "$n is mounted"
  else fail "$n is not mounted"; fi
done
if [ -e "$TEST_DIR/dismounts" ]; then fail "mount dismounted something"; cat "$TEST_DIR/dismounts"
else pass "nothing dismounted"; fi

#############################################################################
# 3. free and ours end linked; the others are untouched.
#############################################################################
for n in free ours; do
  if [ -L "$H/$n" ] && [ "$(readlink "$H/$n")" = "$H/mount/$n/$n" ]; then
    pass "$n links to its internal dir"
  else fail "$n link is '$(readlink "$H/$n" 2>/dev/null)'"; fi
done
grep -qF "Creating symbolic link: $H/free -> $H/mount/free/free" <<< "$out" \
  && pass "free: creation message" || fail "free: no creation message"
grep -qF "'$H/ours' already links to the container." <<< "$out" \
  && pass "ours: already-exists message" || fail "ours: no already-exists message"

if [ -d "$H/dir" ] && [ ! -L "$H/dir" ] && [ "$(ls -A "$H/dir")" = "KEEP" ]; then
  pass "dir: still a plain directory holding only its own content"
else fail "dir changed: $(ls -lA "$H/dir" 2>&1)"; fi
if [ -f "$H/file" ] && [ ! -L "$H/file" ] && [ "$(cat "$H/file")" = "plain" ]; then
  pass "file: unchanged"
else fail "file changed"; fi
[ "$(readlink "$H/foreign")" = "$TEST_DIR/elsewhere" ] \
  && pass "foreign: link untouched" || fail "foreign repointed to '$(readlink "$H/foreign")'"
[ "$(readlink "$H/dangling")" = "$TEST_DIR/gone" ] \
  && pass "dangling: link untouched" || fail "dangling repointed to '$(readlink "$H/dangling")'"

nested=$(find "$H" -mindepth 2 -maxdepth 2 -type l ! -path "$H/mount/*" 2>/dev/null)
if [ -z "$nested" ] && [ ! -e "$TEST_DIR/elsewhere/foreign" ]; then
  pass "no ~/<name>/<name> link was created anywhere"
else fail "nested link(s): $nested $(ls "$TEST_DIR/elsewhere")"; fi
if grep -qF "Creating symbolic link: $H/dir " <<< "$out" \
   || grep -qF "Creating symbolic link: $H/file " <<< "$out"; then
  fail "mount claimed to create a link over an occupied entry"
else pass "no creation message for occupied entries"; fi

#############################################################################
# 4. Warning text.
#############################################################################
expect_line() {  # <fixed text> <what>
  if grep -qF -- "$1" <<< "$out"; then pass "$2"; else fail "$2: missing '$1'"; echo "$out"; fi
}
expect_line "WARNING: '$H/dir' is a real directory, not a link: 'dir' is mounted but not linked. Move '$H/dir' aside and run vera mount again." \
  "dir warning"
expect_line "WARNING: '$H/file' is a real file, not a link: 'file' is mounted but not linked. Move '$H/file' aside and run vera mount again." \
  "file warning"
expect_line "WARNING: '$H/foreign' is a link to '$TEST_DIR/elsewhere', not to '$H/mount/foreign/foreign'. Left untouched: 'foreign' is mounted but not linked." \
  "foreign warning names current and expected target"
expect_line "WARNING: '$H/dangling' is a link to '$TEST_DIR/gone', not to '$H/mount/dangling/dangling'. Left untouched: 'dangling' is mounted but not linked." \
  "dangling warning names current and expected target"

#############################################################################
# 5. The remedy: move the directory aside, run mount again.
#############################################################################
mv "$H/dir" "$H/dir.aside"
out2=$(run_mount); rc2=$?
if [ -L "$H/dir" ] && [ "$(readlink "$H/dir")" = "$H/mount/dir/dir" ]; then
  pass "second run links the already-mounted container once the entry is moved"
else fail "dir not linked after moving it aside"; echo "$out2"; fi
[ "$rc2" -eq 1 ] && pass "second run still exits 1 (file, foreign, dangling unlinked)" \
  || fail "second run exit $rc2, expected 1"
if grep '^ERROR: Mounted but not linked:' <<< "$out2" | grep -qw dir; then
  fail "second run still lists dir as unlinked"
else pass "second run no longer lists dir"; fi

#############################################################################
# 6. All linked: exit 0.
#############################################################################
mv "$H/file" "$H/file.aside"; rm "$H/foreign" "$H/dangling"
out3=$(run_mount); rc3=$?
[ "$rc3" -eq 0 ] && pass "exits 0 once every container is linked" \
  || { fail "third run exit $rc3, expected 0"; echo "$out3"; }

#############################################################################
# 7. A container with no internal dir is mounted but not linked: exit 1.
#############################################################################
H="$TEST_DIR/home-bare"; mkdir -p "$H/volume"; : > "$H/volume/bare.hc"; : > "$MOUNTED"
out4=$(run_mount); rc4=$?
if [ "$rc4" -eq 1 ] && grep -q '^ERROR: Mounted but not linked: bare$' <<< "$out4" && [ ! -e "$H/bare" ]; then
  pass "no internal dir: counted as not linked, exit 1"
else
  fail "no internal dir: exit $rc4"; echo "$out4"
fi

#############################################################################
# 8. A link to the internal dir written relative, with a trailing slash
#    (how a link made by hand as `ln -s mount/<n>/<n>/ ~/<n>` reads), is
#    the container's own link: no warning, no error, exit 0, link untouched.
#############################################################################
H="$TEST_DIR/home-rel"; mkdir -p "$H/volume"; : > "$MOUNTED"
: > "$H/volume/rel.hc"; : > "$H/volume/dots.hc"
ln -s "mount/rel/rel/" "$H/rel"
ln -s "$H//mount/./dots/dots" "$H/dots"
out5=$(run_mount); rc5=$?
if [ "$rc5" -eq 0 ] && ! grep -q "WARNING\|ERROR" <<< "$out5" \
   && [ "$(readlink "$H/rel")" = "mount/rel/rel/" ] \
   && grep -qF "'$H/rel' already links to the container." <<< "$out5" \
   && grep -qF "'$H/dots' already links to the container." <<< "$out5"; then
  pass "relative and '//' '/./' spellings: linked, no warning, exit 0, link left as it was"
else
  fail "relative link: exit $rc5"; echo "$out5"
fi

if [ "$FAILED" -ne 0 ]; then
  echo "Test FAILED"
  exit 1
fi
echo "Test passed: vera mount applies the home-link rule."
