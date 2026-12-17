#!/bin/bash
# Test script for create_veracrypt.sh (plain create)
#
# COVERS: create.container
#
# Runs the script under PATH-injected mocks for `veracrypt` and `sudo` so the
# test exercises the script's control flow non-interactively (no real container
# creation, no real privilege escalation). The veracrypt mock's --mount is a
# no-op, so the mount point stays an ordinary directory and the top-level
# directory, state directory and ~/<name> link are created for real in a
# scratch HOME.
#
# Covers:
#   - default end state: mounted (no dismount) and linked at ~/<name>
#   - --unmount: dismounted, no link (the next vera mount makes it)
#   - ~/<name> not free (directory, file, foreign link, leftover link):
#     refused before anything is created, with and without --unmount
#   - a dotted name, an existing container, --unmount with --from: refused
#   - a failed dismount: non-zero exit, names the mount point and
#     vera unmount, never says "successfully"
#   - a failed mount: non-zero exit, no link, names vera delete

set -u

# Source the test environment (defines MOCKS_DIR).
source ./test_env.sh

# Prepend mocks/ so create_veracrypt.sh resolves `veracrypt` and `sudo` to
# the stubs in $MOCKS_DIR rather than the real tools.
PATH="$PWD/$MOCKS_DIR:$PATH"
export PATH

# The scratch HOME must be canonical (pwd -P): a HOME under a symlinked
# /var or /tmp makes the dismount's path string differ from what veracrypt
# records, and that mismatch is the failure the success message once hid.
SCRATCH=$(cd "$(mktemp -d -t vu_test_create.XXXXXX)" && pwd -P)
trap 'rm -rf "$SCRATCH"' EXIT

CREATE="$PWD/bin/create_veracrypt.sh"
FAILED=0
fail() { echo "Test failed: $*"; FAILED=1; }
pass() { echo "  ok: $*"; }

H=""
LOG=""
new_home() {
  H="$SCRATCH/$1"
  mkdir -p "$H"
  LOG="$H/out.log"
}
run_create() {  # args...; stdout+stderr in $LOG, returns the exit status
  HOME="$H" "$CREATE" "$@" > "$LOG" 2>&1
}
nothing_created() {  # <name>
  [ ! -e "$H/volume/$1" ] && ! grep -qF -- "--create" "$LOG"
}

# 1. Default: ends mounted and linked.
new_home plain
if run_create -s 10M box \
   && [ -f "$H/volume/box" ] \
   && [ -L "$H/box" ] && [ "$(readlink "$H/box")" = "$H/mount/box/box" ] \
   && [ -d "$H/mount/box/.unison" ] \
   && ! grep -qF -- "--dismount" "$LOG" \
   && grep -qF "mounted at '$H/mount/box', linked at '$H/box'" "$LOG"; then
  pass "plain create: container file, link to the mounted root, no dismount"
else
  fail "plain create:"; cat "$LOG"
fi

# 2. --unmount: ends dismounted, no link; output as before.
new_home unmount
if run_create -s 10M box --unmount \
   && [ -f "$H/volume/box" ] && [ ! -e "$H/box" ] && [ ! -L "$H/box" ] \
   && grep -qF -- "--dismount $H/mount/box" "$LOG" \
   && grep -qF "Container 'box' created and unmounted successfully." "$LOG"; then
  pass "create --unmount: dismounted, not linked, success message unchanged"
else
  fail "create --unmount:"; cat "$LOG"
fi

# 3. ~/<name> not free: refused before anything is created.
for kind in dir file foreign leftover; do
  for extra in "" --unmount; do
    new_home "busy_${kind}${extra}"
    case "$kind" in
      dir) mkdir "$H/box"; want="is not a link" ;;
      file) : > "$H/box"; want="is not a link" ;;
      foreign) ln -s /home/peer/elsewhere "$H/box"; want="is a link to '/home/peer/elsewhere'" ;;
      leftover) ln -s "$H/mount/box/box" "$H/box"; want="vera clean" ;;
    esac
    run_create -s 10M box $extra; rc=$?
    if [ "$rc" -ne 0 ] && nothing_created box && grep -qF "$want" "$LOG" \
       && grep -qF "Nothing was created" "$LOG" && [ ! -d "$H/mount/box" ]; then
      pass "~/box is $kind ${extra:-(default)}: refused, nothing created"
    else
      fail "~/box is $kind ${extra:-(default)} (rc=$rc):"; cat "$LOG"
    fi
  done
done

# 3b. A leftover link written relative with a trailing slash is still
# recognized as vera's own (names vera clean), not as somebody else's link.
new_home leftover_relative
ln -s "mount/box/box/" "$H/box"
run_create -s 10M box; rc=$?
if [ "$rc" -ne 0 ] && nothing_created box && grep -qF "vera clean" "$LOG"; then
  pass "relative leftover link: refused as vera's own, names vera clean"
else
  fail "relative leftover link (rc=$rc):"; cat "$LOG"
fi

# 4. Other refusals.
new_home dotted
run_create -s 10M box.hc; rc=$?
if [ "$rc" -ne 0 ] && nothing_created box.hc && grep -qF "cannot be a container name" "$LOG"; then
  pass "dotted name refused"
else
  fail "dotted name (rc=$rc):"; cat "$LOG"
fi
new_home exists
mkdir -p "$H/volume" && : > "$H/volume/box"
run_create -s 10M box; rc=$?
if [ "$rc" -ne 0 ] && ! grep -qF -- "--create" "$LOG" && grep -qF "already exists" "$LOG" \
   && [ ! -e "$H/box" ]; then
  pass "existing container refused"
else
  fail "existing container (rc=$rc):"; cat "$LOG"
fi
new_home from_unmount
mkdir -p "$H/src"
run_create --from "$H/src" --unmount; rc=$?
if [ "$rc" -ne 0 ] && grep -qF -- "--unmount applies only to a plain create" "$LOG"; then
  pass "--unmount with --from refused"
else
  fail "--unmount with --from (rc=$rc):"; cat "$LOG"
fi

# 5. A failed dismount is reported, never claimed as success.
new_home dismount_fail
MOCK_VC_DISMOUNT_FAIL=1 run_create -s 10M box --unmount; rc=$?
if [ "$rc" -ne 0 ] && [ -f "$H/volume/box" ] \
   && ! grep -qF "successfully" "$LOG" \
   && grep -qF "still mounted at '$H/mount/box'" "$LOG" \
   && grep -qF "vera unmount" "$LOG" \
   && grep -qF "The container file is fine" "$LOG"; then
  pass "failed dismount: exit $rc, names the mount point and vera unmount, no 'successfully'"
else
  fail "failed dismount (rc=$rc):"; cat "$LOG"
fi

# 6. A failed mount stops before the link.
new_home mount_fail
MOCK_VC_MOUNT_FAIL=1 run_create -s 10M box; rc=$?
if [ "$rc" -ne 0 ] && [ ! -e "$H/box" ] && [ ! -L "$H/box" ] \
   && grep -qF "could not mount" "$LOG" && grep -qF "vera delete box" "$LOG" \
   && ! grep -qF "successfully" "$LOG"; then
  pass "failed mount: exit $rc, not linked, names vera delete"
else
  fail "failed mount (rc=$rc):"; cat "$LOG"
fi

# 7. --dry-run prints every step, changes nothing, and never claims
# success; --debug (print and run) keeps the real success line. Under sh
# a VAR=value prefix on a function call outlives it: reset the mock knobs.
MOCK_VC_MOUNT_FAIL=0; MOCK_VC_DISMOUNT_FAIL=0
for form in plain unmount vault; do
  new_home "dry_$form"
  case "$form" in
    plain) args="-s 10M box" ;;
    unmount) args="-s 10M box --unmount" ;;
    vault) args="--vault" ;;
  esac
  run_create $args --dry-run < /dev/null; rc=$?
  if [ "$rc" -eq 0 ] && [ "$(tail -1 "$LOG")" = "Dry run: nothing was changed." ] \
     && ! grep -qF "created" "$LOG" && ! grep -qF "successfully" "$LOG" \
     && [ ! -e "$H/volume/box" ] && [ ! -e "$H/volume/vera-state" ] \
     && [ ! -e "$H/box" ] && [ ! -L "$H/box" ]; then
    pass "create --dry-run ($form): ends 'Dry run: nothing was changed.', no success line"
  else
    fail "create --dry-run ($form) (rc=$rc):"; cat "$LOG"
  fi
done
new_home debug_plain
if run_create -s 10M box --debug < /dev/null \
   && grep -qF "Container 'box' created: mounted at" "$LOG" \
   && ! grep -qF "Dry run" "$LOG"; then
  pass "create --debug: runs and keeps the success line"
else
  fail "create --debug:"; cat "$LOG"
fi

if [ "$FAILED" -ne 0 ]; then
  exit 1
fi
echo "Test passed: plain create ends mounted and linked, --unmount and the refusals behave."
