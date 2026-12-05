#!/usr/bin/env bash
# Test script for `vera clean` and the residue section of
# `vera diag sync`.
#
# Builds synthetic residue of every class in a scratch, canonicalized $HOME
# with synthetic archive headers (the measured layout), and
# a PATH-injected pgrep / veracrypt. Never touches the real ~/.unison, the
# real Library unison dir, real containers or any host.
#
# COVERS: clean.residue

set -u

usage() {
  cat <<EOF
Usage: $0 [-h|--help]
  Unit test for vera clean: classification, --dry-run, --yes, --retire,
  --keep refusal without a vault, and the vera diag sync residue section
  of its output. Moves into a mounted vault are covered in test_state_vault.sh.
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

TEST_DIR=$(mktemp -d /tmp/vu102_test.XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
BIN="$TEST_DIR/bin"
U="$H/.unison"
LIB="$H/Library/Application Support/Unison"
DARWIN=false
[ "$(uname)" = Darwin ] && DARWIN=true

write_ar() {  # <file> <own root> <other root>
  printf 'Unison archive format 23\nArchive for root //thishost/%s synchronizing roots //peer/%s, //thishost/%s\n\001\002\003' \
    "$2" "$3" "$2" > "$1"
}

build_fixture() {
  rm -rf "$H"
  mkdir -p "$U" "$H/plain" "$H/oldplain" "$H/mount/box" "$H/volume" "$BIN"
  : > "$H/volume/box.hc"
  # The pre-v3.0.0 per-container sync records, now dead residue.
  mkdir -p "$H/.vera-sync"
  echo "canonical_local_root=$H/box" > "$H/.vera-sync/last-sync.box"
  # live: root exists, written today
  write_ar "$U/arLIVE" "$H/plain" "/Users/test/peer/plain"
  echo fp > "$U/fpLIVE"
  # not synced in 90+ days: root exists, not written for 200 days
  write_ar "$U/arOLD" "$H/oldplain" "/Users/test/gonepeer/oldplain"
  echo fp > "$U/fpOLD"
  touch -t 202505010000 "$U/arOLD" "$U/fpOLD"
  # dead: local root provably gone (no parent, not container-shaped)
  write_ar "$U/arDEAD" "$H/vu070-repro/a" "/private/tmp/vu070-repro/b"
  echo fp > "$U/fpDEAD"; echo sc > "$U/scDEAD"
  # live: container root, container not mounted (mount point exists)
  write_ar "$U/arUNMNT" "$H/mount/box/box" "/Users/test/peer/mount/box/box"
  # live: root on a detached volume
  write_ar "$U/arVOL" "/Volumes/NoSuchSSD-vu102/mount/x/x" "$H/mount/x/x"
  # dead: orphan fp, stale lock, logs
  echo fp > "$U/fpORPHAN"
  : > "$U/lkSTALE"
  echo log > "$U/unison.log"
  echo log > "$H/unison.log"
  echo log > "$H/unison.log.1"
  # report-only: not a unison archive
  echo "not an archive" > "$U/arJUNK"
  # never listed: a profile
  echo "root = x" > "$U/default.prf"
  # dormant Library dir (macOS cascade fallback while ~/.unison exists)
  mkdir -p "$LIB"
  write_ar "$LIB/arANCIENT" "$H/plain" "/Users/test/oldpeer/plain"
  echo log > "$LIB/unison.log"

  cat > "$BIN/pgrep" <<'MOCK'
#!/usr/bin/env bash
[ -n "${MOCK_UNISON_RUNNING:-}" ] && exit 0
exit 1
MOCK
  cat > "$BIN/veracrypt" <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK
  chmod +x "$BIN/pgrep" "$BIN/veracrypt"
}

run_clean() {
  PATH="$BIN:$PATH" HOME="$H" env -u UNISON "$PROJECT_ROOT/bin/clean_state.sh" "$@" 2>&1
}
snapshot() { (cd "$H" && find . -type f -print | LC_ALL=C sort | while IFS= read -r f; do
  printf '%s %s\n' "$(cksum < "$f" | tr -d ' ')" "$f"; done); }
section() {  # <output> <heading prefix>: lines of that section up to a blank line
  awk -v h="$2" 'index($0, h) == 1 {on=1; next} on && /^$/ {on=0} on' <<< "$1"
}

#############################################################################
echo "1. --help"
out=$(./bin/vera clean --help 2>&1); rc=$?
[ "$rc" -eq 0 ] && pass "--help exits 0" || fail "vera clean --help exited $rc"
grep -q "^Examples:" <<< "$out" && grep -q "vera clean --dry-run" <<< "$out" \
  && pass "--help has an example" || fail "--help has no example: $out"
grep -q "Only retire a pair whose peer is really gone" <<< "$out" \
  && grep -q "not synced in 90+ days" <<< "$out" \
  && pass "--help carries the retire warning and the renamed class" || fail "--help retire wording: $out"

#############################################################################
echo "2. --keep with no state vault is refused, nothing changes"
build_fixture
before=$(snapshot)
out=$(run_clean --keep --yes); rc=$?
[ "$rc" -eq 1 ] || fail "--keep exited $rc (want 1)"
grep -q "not mounted here (absent)" <<< "$out" && grep -q "vera create --vault" <<< "$out" \
  && pass "--keep refused with a vault message" \
  || fail "--keep message: $out"
[ "$(snapshot)" = "$before" ] || fail "--keep changed files"

#############################################################################
echo "3. classification + --dry-run changes nothing"
out=$(run_clean --dry-run); rc=$?
[ "$rc" -eq 0 ] || fail "--dry-run exited $rc"
[ "$(snapshot)" = "$before" ] && pass "--dry-run changed nothing" || fail "--dry-run changed files"
dead=$(section "$out" "Dead")
live=$(section "$out" "Live")
ret=$(section "$out" "Not synced in 90+ days")
rep=$(section "$out" "Report only")
for f in "$U/arDEAD" "$U/fpDEAD" "$U/scDEAD" "$U/fpORPHAN" "$U/lkSTALE" \
         "$U/unison.log" "$H/unison.log" "$H/unison.log.1"; do
  grep -qF "file  $f" <<< "$dead" || fail "dead: missing $f"
done
if [ "$DARWIN" = true ]; then
  grep -qF "dir  $LIB" <<< "$dead" || fail "dead: dormant Library dir missing"
fi
grep -qF "dir  $H/.vera-sync" <<< "$dead" || fail "dead: pre-v3.0.0 ~/.vera-sync missing"
grep -qF "$H/.vera-sync" <<< "$rep" && fail "report only still names ~/.vera-sync"
for f in arLIVE arOLD arUNMNT arVOL fpLIVE fpOLD arJUNK default.prf; do
  grep -qF "$U/$f" <<< "$dead" && fail "dead lists $f"
done
grep -qF "$U/arLIVE" <<< "$live" || fail "live: missing arLIVE"
grep -qF "$U/arUNMNT" <<< "$live" && grep -q "container 'box' is not mounted" <<< "$live" \
  || fail "live: arUNMNT not kept as unmounted container"
grep -qF "$U/arVOL" <<< "$live" && grep -q "is not attached" <<< "$live" \
  || fail "live: arVOL not kept as detached volume"
grep -qF "$U/arOLD" <<< "$ret" || fail "not synced lately: missing arOLD"
grep -qF "$U/arLIVE" <<< "$ret" && fail "not synced lately lists arLIVE"
grep -qF "$U/arJUNK" <<< "$rep" || fail "report only: missing arJUNK"
grep -q "tmutil listlocalsnapshots /" <<< "$rep" || fail "report only: no snapshot command"
grep -q "tmutil isexcluded" <<< "$rep" || fail "report only: no Time Machine command"
[ "$FAILED" -eq 0 ] && pass "every class classified"

#############################################################################
echo "4. no --yes on a closed stdin: declined, nothing changes"
out=$(run_clean < /dev/null); rc=$?
[ "$rc" -eq 0 ] || fail "declined run exited $rc"
grep -q "Nothing deleted" <<< "$out" || fail "no decline message: $out"
[ "$(snapshot)" = "$before" ] && pass "declined run changed nothing" || fail "declined run changed files"

#############################################################################
echo "5. unison running: nothing deleted"
out=$(MOCK_UNISON_RUNNING=1 run_clean --yes); rc=$?
[ "$rc" -eq 1 ] || fail "running-unison run exited $rc (want 1)"
[ "$(snapshot)" = "$before" ] && pass "nothing deleted while unison runs" || fail "files changed while unison runs"
grep -qF "$U/lkSTALE: lock held" <<< "$out" || fail "running: lock not reported as held"

#############################################################################
echo "6. --retire"
out=$(run_clean --retire LIVE --yes); rc=$?
[ "$rc" -eq 1 ] || fail "--retire of a live archive exited $rc (want 1)"
[ "$(snapshot)" = "$before" ] || fail "--retire LIVE changed files"
out=$(run_clean --retire UNMNT --yes); rc=$?
[ "$rc" -eq 1 ] || fail "--retire of a recent unmounted-container archive exited $rc (want 1)"
out=$(run_clean --retire NOSUCH --yes); rc=$?
[ "$rc" -eq 1 ] || fail "--retire of a missing archive exited $rc (want 1)"
[ "$(snapshot)" = "$before" ] && pass "refused retirements changed nothing" || fail "refused --retire changed files"
out=$(run_clean --retire arOLD < /dev/null); rc=$?
[ "$rc" -eq 0 ] && grep -q "Nothing deleted" <<< "$out" || fail "--retire declined: rc=$rc $out"
[ "$(snapshot)" = "$before" ] || fail "declined --retire changed files"
grep -qF "pair          $H/oldplain <-> //peer//Users/test/gonepeer/oldplain" <<< "$out" \
  || fail "--retire does not show the pair: $out"
grep -qF "last written  2025-05-01" <<< "$out" || fail "--retire does not show last-written date"
grep -q "unison starts it as a first sync" <<< "$out" && grep -q "inconsistent state" <<< "$out" \
  && grep -q "Only retire a pair whose peer is really gone" <<< "$out" \
  && pass "--retire prints pair, date and first-sync warning before the prompt" \
  || fail "--retire warning missing: $out"
out=$(run_clean --retire arOLD --yes); rc=$?
[ "$rc" -eq 0 ] || fail "--retire arOLD exited $rc: $out"
grep -q "unison starts it as a first sync" <<< "$out" || fail "--retire --yes skipped the warning"
expect=$(grep -v -e ' ./.unison/arOLD$' -e ' ./.unison/fpOLD$' <<< "$before")
[ "$(snapshot)" = "$expect" ] && pass "--retire deleted exactly arOLD and fpOLD" \
  || fail "--retire arOLD: got $(diff <(echo "$expect") <(snapshot))"

#############################################################################
echo "7. --yes deletes dead residue only"
build_fixture
out=$(run_clean --yes); rc=$?
[ "$rc" -eq 0 ] || fail "--yes exited $rc: $out"
for f in arDEAD fpDEAD scDEAD fpORPHAN lkSTALE unison.log; do
  [ -e "$U/$f" ] && fail "--yes left dead $f"
done
[ -e "$H/unison.log" ] || [ -e "$H/unison.log.1" ] && fail "--yes left \$HOME/unison.log*"
if [ "$DARWIN" = true ]; then
  [ -e "$LIB" ] && fail "--yes left the dormant Library dir"
  [ -d "$H/Library/Application Support" ] || fail "--yes removed more than the dormant dir"
fi
for f in arLIVE fpLIVE arOLD fpOLD arUNMNT arVOL arJUNK default.prf; do
  [ -f "$U/$f" ] || fail "--yes deleted kept $f"
done
[ -e "$H/.vera-sync" ] && fail "--yes left the pre-v3.0.0 ~/.vera-sync"
[ -d "$H/plain" ] && [ -d "$H/mount/box" ] || fail "--yes touched a root"
[ "$FAILED" -eq 0 ] && pass "dead deleted; live, not-synced-lately and report-only survive"
out=$(run_clean --yes); rc=$?
[ "$rc" -eq 0 ] && grep -q "Nothing to delete" <<< "$out" \
  && pass "second run finds nothing dead" || fail "second run: rc=$rc $out"

#############################################################################
echo "8. \$UNISON set elsewhere: ~/.unison is still read by responders, never dormant"
build_fixture
mkdir -p "$TEST_DIR/elsewhere"
out=$(PATH="$BIN:$PATH" HOME="$H" UNISON="$TEST_DIR/elsewhere" \
      "$PROJECT_ROOT/bin/clean_state.sh" --dry-run 2>&1)
grep -qF "dir  $U" <<< "$(section "$out" "Dead")" && fail "~/.unison listed as dormant under \$UNISON"
grep -qF "$U/arLIVE" <<< "$(section "$out" "Live")" \
  && pass "~/.unison archives still classified per file" || fail "~/.unison not scanned under \$UNISON: $out"

#############################################################################
echo "9. vera diag sync reports the dormant dir and stray logs"
build_fixture
run_diag() {
  PATH="$BIN:$PATH" HOME="$H" env -u UNISON "$PROJECT_ROOT/bin/vera_diag.sh" sync "$@" 2>&1 </dev/null
}
out=$(run_diag)
res=$(awk '/^== residue/ {on=1} on' <<< "$out")
grep -qF "stray log" <<< "$res" && grep -qF "$H/unison.log" <<< "$res" \
  || fail "diag: stray \$HOME/unison.log not reported: $out"
grep -qF "$U/unison.log" <<< "$res" || fail "diag: stray ~/.unison/unison.log not reported"
if [ "$DARWIN" = true ]; then
  grep -qF "dormant unison dir" <<< "$res" && grep -qF "$LIB" <<< "$res" \
    || fail "diag: dormant Library dir not reported: $res"
fi
run_clean --yes >/dev/null
res=$(awk '/^== residue/ {on=1} on' <<< "$(run_diag)")
grep -qF "none (no dormant unison dir, no stray unison.log, no stray unison state)" <<< "$res" \
  && pass "diag reports residue, and none after vera clean" || fail "diag after clean: $res"

if [ "$FAILED" -ne 0 ]; then
  exit 1
fi
echo "Test passed: vera clean classifies, deletes only dead residue, and diag reports it."
