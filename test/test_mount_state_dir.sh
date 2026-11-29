#!/usr/bin/env bash
# Test script: `vera mount` creates the unison state directory.
#
# COVERS: sync.state-relocation
#
# `vera mount` creates <mount>/<name>/.unison -- the internal sibling of the
# replica root -- for every container it mounts, mirroring what `vera create`
# does for a new one. Creating the directory relocates nothing: vera sync
# adopts a side only once the directory holds an archive, and
# `vera migrate-state` is what puts one there.
#
# Runs against a synthetic $HOME with PATH-injected veracrypt and sudo mocks.
# The veracrypt mock "mounts" by creating the internal top-level directory, so
# the real mount script's layout logic runs unmodified. No real containers, no
# real sudo.

set -u

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1

FAILED=0
fail() { echo "Test failed: $*"; FAILED=1; }
pass() { echo "  ok: $*"; }

TEST_DIR=$(mktemp -d /tmp/vu088_mount.XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
BIN="$TEST_DIR/bin"
SUDO_LOG="$TEST_DIR/sudo.log"
MOUNTED="$TEST_DIR/mounted"
mkdir -p "$H/volume" "$BIN"
: > "$SUDO_LOG"; : > "$MOUNTED"

# alpha: an ordinary container. beta: already carries a state directory with
# content, which must survive untouched. gamma: has no internal top-level
# directory, so mount warns and skips the symlink -- and must not invent a
# state directory either.
: > "$H/volume/alpha.hc"
: > "$H/volume/beta.hc"
: > "$H/volume/gamma.hc"
mkdir -p "$H/mount/beta/.unison"
printf 'canary\n' > "$H/mount/beta/.unison/CANARY"
printf 'ar\n' > "$H/mount/beta/.unison/ar0000beta"

cat > "$BIN/veracrypt" <<MOCK
#!/usr/bin/env bash
if [[ " \$* " == *" --list "* ]]; then cat "$MOUNTED"; exit 0; fi
file=""; mp=""
while [ \$# -gt 0 ]; do
  if [ "\$1" = "--mount" ]; then file="\$2"; mp="\$3"; break; fi
  shift
done
[ -n "\$mp" ] || exit 0
name=\$(basename "\$file"); name=\${name%.*}
[ "\$name" = gamma ] || mkdir -p "\$mp/\$name"
echo "1 \$file 1G \$mp" >> "$MOUNTED"
MOCK

# sudo mock: records what was escalated, then runs it unprivileged.
cat > "$BIN/sudo" <<MOCK
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$SUDO_LOG"
exec "\$@"
MOCK
chmod +x "$BIN/veracrypt" "$BIN/sudo"

run_mount() {
  printf 'pw\n' | PATH="$BIN:$PATH" HOME="$H" "$PROJECT_ROOT/bin/mount_veracrypt.sh" --stdin "$@" 2>&1
}

out=$(run_mount)

#############################################################################
# 1. The state directory is created for a mounted container.
#############################################################################
if [ -d "$H/mount/alpha/.unison" ]; then
  pass "mount creates <mount>/<name>/.unison"
else
  fail "no state directory after mounting alpha"
  echo "$out"
fi
if [ -z "$(ls -A "$H/mount/alpha/.unison" 2>/dev/null)" ]; then
  pass "the new state directory is empty: creating it relocates nothing"
else
  fail "the new state directory is not empty: $(ls -A "$H/mount/alpha/.unison")"
fi

#############################################################################
# 2. An existing state directory is left untouched.
#############################################################################
if [ "$(cat "$H/mount/beta/.unison/CANARY" 2>/dev/null)" = "canary" ] \
   && [ -f "$H/mount/beta/.unison/ar0000beta" ] \
   && [ "$(ls -A "$H/mount/beta/.unison" | wc -l | tr -d ' ')" = "2" ]; then
  pass "an existing state directory and its contents are left untouched"
else
  fail "beta's existing state directory was altered: $(ls -A "$H/mount/beta/.unison" 2>/dev/null)"
fi
if grep -qF "Creating unison state directory: $H/mount/beta/.unison" <<< "$out"; then
  fail "mount claimed to create a state directory that already existed"
else
  pass "no creation message for a directory that already existed"
fi

#############################################################################
# 3. No sudo for the mkdir: only the veracrypt mount is escalated.
#############################################################################
if grep -q 'mkdir' "$SUDO_LOG"; then
  fail "a mkdir ran under sudo:"; cat "$SUDO_LOG"
else
  pass "the state directory mkdir does not use sudo"
fi
if [ "$(grep -c -- '--mount' "$SUDO_LOG")" -eq 3 ] \
   && [ "$(grep -vc -- '--mount' "$SUDO_LOG")" -eq 0 ]; then
  pass "sudo was used only for the three veracrypt mounts"
else
  fail "unexpected sudo use:"; cat "$SUDO_LOG"
fi
owner=$(stat -f %u "$H/mount/alpha/.unison")
if [ "$owner" = "$(id -u)" ]; then
  pass "the state directory is owned by the invoking user"
else
  fail "state directory owner is uid $owner, not $(id -u)"
fi

#############################################################################
# 4. The symlink and internal-directory resolution are unchanged.
#############################################################################
if [ -L "$H/alpha" ] && [ "$(readlink "$H/alpha")" = "$H/mount/alpha/alpha" ]; then
  pass "<base>/<name> still points at the internal top-level directory"
else
  fail "alpha symlink is '$(readlink "$H/alpha" 2>/dev/null)', expected '$H/mount/alpha/alpha'"
fi
if [ -L "$H/.unison" ] || [ -e "$H/alpha/.unison" ]; then
  fail "the state directory leaked into the replica root or the base"
else
  pass "the state directory is a sibling of the replica root, not inside it"
fi

#############################################################################
# 5. No internal directory -> no symlink and no state directory.
#############################################################################
if [ -e "$H/mount/gamma/.unison" ]; then
  fail "a state directory was created for a container with no internal directory"
else
  pass "a container without its internal directory gets no state directory"
fi

#############################################################################
# 6. Idempotent: a second mount of already-mounted containers changes nothing.
#############################################################################
before=$(cd "$H/mount" && find . | sort)
out2=$(run_mount)
after=$(cd "$H/mount" && find . | sort)
if [ "$before" = "$after" ]; then
  pass "a second run leaves the mount tree unchanged"
else
  fail "a second run changed the mount tree"
  echo "$before" > "$TEST_DIR/before"; echo "$after" > "$TEST_DIR/after"
  diff "$TEST_DIR/before" "$TEST_DIR/after"
fi

if [ "$FAILED" -ne 0 ]; then
  echo "Test FAILED"
  exit 1
fi
echo "Test passed: vera mount creates the unison state directory."
