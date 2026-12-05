#!/usr/bin/env bash
# Test script: long-only --debug / --dry-run on every subcommand
# that runs commands (create, mount, unmount, migrate-state, sync).
#
# COVERS: sync.debug-dryrun
# COVERS: create.container
# COVERS: mount.containers
# COVERS: unmount.containers
# COVERS: sync.state-migration
# COVERS: general.strict-flags
#
# --debug prints each command and runs it (DEBUG_LEVEL=1); --dry-run prints
# each command and skips it (DEBUG_LEVEL=2); migrate-state's --dry-run is its
# plan-only mode. Giving both is an error. The removed -D / -E exit 1 naming
# the replacement. Every script runs under /bin/bash (3.2 on macOS) with
# PATH-injected mocks and a scratch $HOME. No sudo, no veracrypt, no network.

set -u

usage() {
  cat <<EOF
Usage: $0 [-h|--help]
  Unit test for vera --debug / --dry-run and the removed -D / -E.
  Example: $0
EOF
}
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1

SH=/bin/bash
FAILED=0
fail() { echo "Test failed: $*"; FAILED=1; }
pass() { echo "  ok: $*"; }

TEST_DIR=$(mktemp -d /tmp/vu043_test.XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

BIN="$TEST_DIR/bin"
LOG="$TEST_DIR/calls.log"
VOLS="$TEST_DIR/Volumes"
mkdir -p "$BIN"

# One veracrypt mock for every subcommand: logs each call, lists the
# containers named in $MOCK_LIST (one "<slot> <volume> <dev> <mount>" line
# each), touches the volume file on --create.
cat > "$BIN/veracrypt" <<'MOCK'
#!/usr/bin/env bash
case "$*" in
  *"--list"*) [ -n "${MOCK_LIST:-}" ] && printf '%s\n' "$MOCK_LIST"; exit 0 ;;
esac
echo "veracrypt $*" >> "$MOCK_LOG"
prev=""
for a in "$@"; do
  [ "$prev" = "--create" ] && : > "$a"
  prev="$a"
done
exit 0
MOCK
cat > "$BIN/unison" <<'MOCK'
#!/usr/bin/env bash
case "${1:-}" in
  -version) echo "unison version 2.54.0 (ocaml 5.4.1)" ;;
  *) echo "unison $*" >> "$MOCK_LOG" ;;
esac
exit 0
MOCK
# sync resolves the home directory through dscl; answer with the scratch $HOME.
printf '#!/usr/bin/env bash\ncase "$*" in *NFSHomeDirectory*) echo "NFSHomeDirectory: $HOME" ;; esac\n' > "$BIN/dscl"
printf '#!/usr/bin/env bash\nexec "$@"\n' > "$BIN/sudo"
printf '#!/usr/bin/env bash\necho "diskutil $*" >> "$MOCK_LOG"\n' > "$BIN/diskutil"
chmod +x "$BIN"/veracrypt "$BIN"/dscl "$BIN"/unison "$BIN"/sudo "$BIN"/diskutil

new_home() {
  H="$TEST_DIR/home.$1"
  mkdir -p "$H/volume"
  : > "$LOG"
}

# run <script> <args...>: run a bin/ script under /bin/bash with the mocks.
run() {
  local s="$1"; shift
  PATH="$BIN:$PATH" HOME="$H" MOCK_LOG="$LOG" VERA_PASSWORD=pw \
    VERA_SYNC_VOLUMES_DIR="$VOLS" env -u UNISON \
    "$SH" "$PROJECT_ROOT/bin/$s" "$@" 2>&1 </dev/null
}

# printed <out>: --debug/--dry-run echoed at least one command.
printed() { grep -qF "[DEBUG] Would run:" <<< "$1"; }
skipped() { grep -qF "[DEBUG] Skipping execution" <<< "$1"; }

#############################################################################
# 1. Refusals, every subcommand: -D / -E name the replacement; both long
#    forms together, or either with a value, are errors. All exit 1.
#############################################################################
new_home refuse
for s in create_veracrypt.sh mount_veracrypt.sh unmount_veracrypt.sh migrate_state.sh sync_volumes.sh; do
  out=$(run "$s" -D); rc=$?
  if [ "$rc" -eq 1 ] && grep -qF -- "-D was removed in v3.0.0: use --debug" <<< "$out"; then
    pass "$s -D: exit 1 naming --debug"
  else
    fail "$s -D (rc=$rc): $out"
  fi
  out=$(run "$s" -E); rc=$?
  if [ "$rc" -eq 1 ] && grep -qF -- "-E was removed in v3.0.0: use --dry-run" <<< "$out"; then
    pass "$s -E: exit 1 naming --dry-run"
  else
    fail "$s -E (rc=$rc): $out"
  fi
  for pair in "--debug --dry-run" "--dry-run --debug"; do
    # shellcheck disable=SC2086
    out=$(run "$s" $pair); rc=$?
    if [ "$rc" -eq 1 ] && grep -qF -- "--debug and --dry-run cannot be combined" <<< "$out"; then
      pass "$s $pair: exit 1"
    else
      fail "$s $pair (rc=$rc): $out"
    fi
  done
  out=$(run "$s" --dry-run=1); rc=$?
  if [ "$rc" -eq 1 ] && grep -qF -- "--dry-run takes no value" <<< "$out"; then
    pass "$s --dry-run=1: exit 1"
  else
    fail "$s --dry-run=1 (rc=$rc): $out"
  fi
  # Repeating the same flag is harmless.
  out=$(run "$s" --debug --debug -h); rc=$?
  [ "$rc" -eq 0 ] && pass "$s --debug --debug -h: accepted" \
    || fail "$s --debug --debug -h (rc=$rc): $out"
  # Usage names the new flags and no longer the old ones.
  out=$(run "$s" -h)
  if grep -qF -- "--debug" <<< "$out" && grep -qF -- "--dry-run" <<< "$out" \
     && ! grep -qE -- "\[-D\|-E\]|^ +-[DE] " <<< "$out"; then
    pass "$s -h: usage shows --debug / --dry-run, not -D / -E"
  else
    fail "$s -h usage: $out"
  fi
done
# A clustered short flag still reaches the refusal.
out=$(run unmount_veracrypt.sh -nE); rc=$?
[ "$rc" -eq 1 ] && grep -qF -- "use --dry-run" <<< "$out" \
  && pass "unmount -nE: clustered -E refused" || fail "unmount -nE (rc=$rc): $out"
# Through the dispatcher.
out=$(PATH="$BIN:$PATH" HOME="$H" "$PROJECT_ROOT/bin/vera" sync -D 2>&1); rc=$?
[ "$rc" -eq 1 ] && grep -qF -- "use --debug" <<< "$out" \
  && pass "vera sync -D: refused through the dispatcher" || fail "vera sync -D (rc=$rc): $out"

#############################################################################
# 2. create
#############################################################################
new_home create_dry
out=$(run create_veracrypt.sh --dry-run -s 10M box); rc=$?
if [ "$rc" -eq 0 ] && printed "$out" && skipped "$out" && [ ! -s "$LOG" ] \
   && [ ! -e "$H/volume/box" ]; then
  pass "create --dry-run: prints, runs nothing"
else
  fail "create --dry-run (rc=$rc): $out"
fi
new_home create_debug
out=$(run create_veracrypt.sh -s 10M box --debug); rc=$?
if [ "$rc" -eq 0 ] && printed "$out" && ! skipped "$out" \
   && grep -qF -- "--create" "$LOG" && [ -e "$H/volume/box" ]; then
  pass "create --debug: prints and runs"
else
  fail "create --debug (rc=$rc): $out"
fi

#############################################################################
# 3. mount
#############################################################################
new_home mount_dry
: > "$H/volume/box.hc"
out=$(run mount_veracrypt.sh --dry-run); rc=$?
if [ "$rc" -eq 0 ] && printed "$out" && skipped "$out" && [ ! -s "$LOG" ] \
   && [ ! -e "$H/mount" ]; then
  pass "mount --dry-run: prints, runs nothing"
else
  fail "mount --dry-run (rc=$rc): $out"
fi
new_home mount_debug
: > "$H/volume/box.hc"
out=$(run mount_veracrypt.sh --debug); rc=$?
if [ "$rc" -eq 0 ] && printed "$out" && ! skipped "$out" \
   && grep -qF -- "--mount" "$LOG" && [ -d "$H/mount/box" ]; then
  pass "mount --debug: prints and runs"
else
  fail "mount --debug (rc=$rc): $out"
fi

#############################################################################
# 4. unmount
#############################################################################
for mode in dry-run debug; do
  new_home "unmount_$mode"
  mkdir -p "$H/mount/box"
  out=$(MOCK_LIST="1: $H/volume/box.hc /dev/disk9 $H/mount/box" \
        run unmount_veracrypt.sh "--$mode"); rc=$?
  if [ "$mode" = dry-run ]; then
    if [ "$rc" -eq 0 ] && printed "$out" && skipped "$out" && ! grep -qF -- "--dismount" "$LOG"; then
      pass "unmount --dry-run: prints, runs nothing"
    else
      fail "unmount --dry-run (rc=$rc): $out"
    fi
  else
    if [ "$rc" -eq 0 ] && printed "$out" && ! skipped "$out" && grep -qF -- "--dismount" "$LOG"; then
      pass "unmount --debug: prints and runs"
    else
      fail "unmount --debug (rc=$rc): $out"
    fi
  fi
done

#############################################################################
# 5. migrate-state: --dry-run is the plan-only run; --debug prints and moves.
#############################################################################
migrate_fixture() {
  local A="$H/mount/alpha/alpha"
  : > "$H/volume/alpha.hc"
  mkdir -p "$A" "$H/mount/alpha/.unison" "$H/.unison"
  ln -s "$A" "$H/alpha"
  printf 'Unison archive format 23\nArchive for root //hostA/%s synchronizing roots //hostA/%s, //hostA/%s\n' \
    "$A" "$A" "/Volumes/SSD/mount/alpha/alpha" > "$H/.unison/ar11aa"
  printf '\000\001binary\n' >> "$H/.unison/ar11aa"
}
MIG_LIST() { echo "1: $H/volume/alpha.hc /dev/disk9 $H/mount/alpha"; }

new_home migrate_dry
migrate_fixture
out=$(MOCK_LIST="$(MIG_LIST)" run migrate_state.sh --dry-run); rc=$?
if [ "$rc" -eq 0 ] && grep -qF "dry-run (1 file(s) would move)" <<< "$out" \
   && [ -f "$H/.unison/ar11aa" ] && [ ! -e "$H/mount/alpha/.unison/ar11aa" ]; then
  pass "migrate-state --dry-run: plan only, nothing moved"
else
  fail "migrate-state --dry-run (rc=$rc): $out"
fi
new_home migrate_debug
migrate_fixture
out=$(MOCK_LIST="$(MIG_LIST)" run migrate_state.sh --debug --yes); rc=$?
if [ "$rc" -eq 0 ] && grep -qF "[DEBUG] Would run: cp -p" <<< "$out" && ! skipped "$out" \
   && [ ! -e "$H/.unison/ar11aa" ] && [ -f "$H/mount/alpha/.unison/ar11aa" ]; then
  pass "migrate-state --debug: prints and moves"
else
  fail "migrate-state --debug (rc=$rc): $out"
fi

#############################################################################
# 6. sync (SSD mode, a plain dir to the SSD with this node's state vault).
#############################################################################
sync_fixture() {
  mkdir -p "$H/.unison" "$H/home" "$VOLS/SSD"
  mkdir -p "$H/mount/vera-state/vera-state" "$H/mount/vera-state/.unison"
  : > "$H/volume/vera-state.hc"
  ln -s "$H/mount/vera-state/vera-state" "$H/vera-state"
}
SYNC_LIST() { echo "1: $H/volume/vera-state.hc /dev/disk11 $H/mount/vera-state"; }

new_home sync_dry
sync_fixture
out=$(MOCK_LIST="$(SYNC_LIST)" run sync_volumes.sh --dry-run -d home SSD); rc=$?
if [ "$rc" -eq 0 ] && grep -qE "^\[DEBUG\] Would run: .*unison vera-sync" <<< "$out" \
   && skipped "$out" && ! grep -q "^unison " "$LOG" \
   && [ ! -e "$VOLS/SSD/home" ]; then
  pass "sync --dry-run: prints the unison command, runs nothing"
else
  fail "sync --dry-run (rc=$rc): $out"
fi
new_home sync_debug
sync_fixture
out=$(MOCK_LIST="$(SYNC_LIST)" run sync_volumes.sh -d home --debug SSD); rc=$?
if [ "$rc" -eq 0 ] && grep -qE "^\[DEBUG\] Would run: .*unison vera-sync" <<< "$out" \
   && ! skipped "$out" && grep -q "^unison " "$LOG"; then
  pass "sync --debug: prints and runs unison"
else
  fail "sync --debug (rc=$rc): $out"
fi

if [ "$FAILED" -ne 0 ]; then
  echo "test_debug_flags: FAILED"
  exit 1
fi
echo "test_debug_flags: all checks passed"
