#!/usr/bin/env bash
# Test script for `vera clean` (v3.1.0 classification and
# unified --retire) and the residue section of `vera diag sync`.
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
  Unit test for vera clean: classification keyed on whether this node has
  a state vault (none, mounted, unmounted), --dry-run, --yes, --retire
  <item> (root name, stray path incl. a stray archive file; a bare hash,
  unlisted, ambiguous and locked items refused),
  --retire-dir removal, --keep refusal without a vault, and the vera diag
  sync residue section.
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

VC_LIST="$TEST_DIR/vc_list"

write_ar() {  # <file> <own root> <other root>
  printf 'Unison archive format 23\nArchive for root //thishost/%s synchronizing roots //peer/%s, //thishost/%s\n\001\002\003' \
    "$2" "$3" "$2" > "$1"
}

build_fixture() {
  rm -rf "$H"
  mkdir -p "$U" "$H/plain" "$H/oldplain" "$H/mount/box" "$H/volume" "$BIN" \
           "$H/elsewhere/proj" "$H/deep/nested/dir" "$H/mount/cbox/cbox" \
           "$H/proj/.unison"
  : > "$H/volume/box.hc"
  : > "$H/volume/cbox.hc"
  ln -s "$H/elsewhere/proj" "$H/linked"
  # cbox is mounted (the veracrypt mock lists it)
  echo "2: $H/volume/cbox.hc /dev/disk9 $H/mount/cbox" > "$VC_LIST"
  # The pre-v3.0.0 per-container sync records, now dead residue.
  mkdir -p "$H/.vera-sync"
  echo "canonical_local_root=$H/box" > "$H/.vera-sync/last-sync.box"
  # plain directory $HOME/plain, written today
  write_ar "$U/arLIVE" "$H/plain" "/Users/test/peer/plain"
  echo fp > "$U/fpLIVE"
  # plain directory $HOME/oldplain, not written for 200 days
  write_ar "$U/arOLD" "$H/oldplain" "/Users/test/gonepeer/oldplain"
  echo fp > "$U/fpOLD"
  touch -t 202505010000 "$U/arOLD" "$U/fpOLD"
  # plain directory reached through a $HOME/linked symlink
  write_ar "$U/arLINK" "$H/elsewhere/proj" "/Users/test/peer/linked"
  # a root vera does not manage (exists, not under a $HOME name)
  write_ar "$U/arSTRAY" "$H/deep/nested/dir" "/Users/test/peer/dir"
  echo fp > "$U/fpSTRAY"; echo sc > "$U/scSTRAY"
  # dead on any node: local root provably gone (no parent, not container-shaped)
  write_ar "$U/arDEAD" "$H/vu070-repro/a" "/private/tmp/vu070-repro/b"
  echo fp > "$U/fpDEAD"; echo sc > "$U/scDEAD"
  # dead on any node: container root, container not mounted
  write_ar "$U/arUNMNT" "$H/mount/box/box" "/Users/test/peer/mount/box/box"
  # dead on any node: container-shaped root on a detached volume
  write_ar "$U/arVOL" "/Volumes/NoSuchSSD-vu102/mount/x/x" "$H/mount/x/x"
  # dead on any node: root inside a mounted container
  write_ar "$U/arMNT" "$H/mount/cbox/cbox" "/Users/test/peer/cbox"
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
  # stray: a .unison dir nothing reads
  write_ar "$H/proj/.unison/arcafe" "/home/peer" "/home/peer"
  # dormant Library dir (macOS cascade fallback while ~/.unison exists)
  mkdir -p "$LIB"
  write_ar "$LIB/arANCIENT" "$H/plain" "/Users/test/oldpeer/plain"
  echo log > "$LIB/unison.log"

  cat > "$BIN/pgrep" <<'MOCK'
#!/usr/bin/env bash
[ -n "${MOCK_UNISON_RUNNING:-}" ] && exit 0
exit 1
MOCK
  cat > "$BIN/veracrypt" <<MOCK
#!/usr/bin/env bash
cat "$VC_LIST" 2>/dev/null
exit 0
MOCK
  chmod +x "$BIN/pgrep" "$BIN/veracrypt"
}

# The node's state vault: mounted (listed, symlink into its mount) or
# unmounted (symlink left behind, not listed).
vault_mounted() {
  mkdir -p "$H/mount/vera-state/vera-state"
  : > "$H/volume/vera-state"
  ln -s "$H/mount/vera-state/vera-state" "$H/vera-state"
  echo "1: $H/volume/vera-state /dev/disk8 $H/mount/vera-state" >> "$VC_LIST"
}
vault_unmounted() {
  mkdir -p "$H/mount/vera-state"
  : > "$H/volume/vera-state"
  ln -s "$H/mount/vera-state/vera-state" "$H/vera-state"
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
grep -qF -- "--retire <item>" <<< "$out" && ! grep -qF -- "--retire-dir" <<< "$out" \
  && grep -q "next sync starts" <<< "$out" && grep -qF "allow-unvaulted-peer" <<< "$out" \
  && grep -q "Gaining a vault" <<< "$out" \
  && ! grep -qF -- "--retire <hash>" <<< "$out" && grep -qF "stray archive file" <<< "$out" \
  && pass "--help documents --retire <item>, the kept class and the vault-gain consequence" \
  || fail "--help wording: $out"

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
echo "3. classification, no vault + --dry-run changes nothing"
out=$(run_clean --dry-run); rc=$?
[ "$rc" -eq 0 ] || fail "--dry-run exited $rc"
[ "$(snapshot)" = "$before" ] && pass "--dry-run changed nothing" || fail "--dry-run changed files"
dead=$(section "$out" "Dead")
kept=$(section "$out" "Kept")
stray=$(section "$out" "Stray unison state")
rep=$(section "$out" "Report only")
grep -q "^State vault: absent" <<< "$out" || fail "vault status not shown: $out"
for f in "$U/arDEAD" "$U/fpDEAD" "$U/scDEAD" "$U/arUNMNT" "$U/arVOL" "$U/arMNT" \
         "$U/fpORPHAN" "$U/lkSTALE" "$U/unison.log" "$H/unison.log" "$H/unison.log.1"; do
  grep -qF "file  $f" <<< "$dead" || fail "dead: missing $f"
done
grep -qF "container root $H/mount/box/box" <<< "$dead" \
  && grep -qF "container root $H/mount/cbox/cbox" <<< "$dead" \
  || fail "dead: container-root reason missing: $dead"
if [ "$DARWIN" = true ]; then
  grep -qF "dir  $LIB" <<< "$dead" || fail "dead: dormant Library dir missing"
fi
grep -qF "dir  $H/.vera-sync" <<< "$dead" || fail "dead: pre-v3.0.0 ~/.vera-sync missing"
for f in arLIVE arOLD arLINK arSTRAY fpLIVE fpOLD fpSTRAY scSTRAY arJUNK default.prf; do
  grep -qF "$U/$f" <<< "$dead" && fail "dead lists $f"
done
grep -q "^  plain$" <<< "$kept" && grep -qF "$U/arLIVE" <<< "$kept" \
  && grep -qF "delete: vera clean --retire plain " <<< "$kept" || fail "kept: plain: $kept"
grep -q "^  oldplain$" <<< "$kept" && grep -q "not synced in 90+ days" <<< "$kept" \
  || fail "kept: oldplain not marked stale: $kept"
grep -q "^  linked$" <<< "$kept" && grep -qF "$U/arLINK" <<< "$kept" \
  || fail "kept: a \$HOME symlink's target not kept under its name: $kept"
grep -qF "$U/arSTRAY" <<< "$kept" && fail "kept lists an unmanaged root"
grep -qF "archive  $U/arSTRAY" <<< "$stray" && grep -qF "delete: vera clean --retire '$U/arSTRAY'" <<< "$stray" \
  || fail "stray: unmanaged-root archive not listed with its hint: $stray"
grep -qF "dir  $H/proj/.unison" <<< "$stray" \
  && grep -qF "delete: vera clean --retire '$H/proj/.unison'" <<< "$stray" \
  || fail "stray: .unison dir not listed with its hint: $stray"
grep -qF "$U/arJUNK" <<< "$rep" || fail "report only: missing arJUNK"
grep -q "tmutil listlocalsnapshots /" <<< "$rep" || fail "report only: no snapshot command"
grep -q "tmutil isexcluded" <<< "$rep" || fail "report only: no Time Machine command"
[ "$FAILED" -eq 0 ] && pass "no vault: container roots dead, plain dirs kept by name, unmanaged roots stray"

#############################################################################
echo "4. classification with a vault: plain-directory archives are dead too"
for state in mounted unmounted; do
  build_fixture
  "vault_$state"
  out=$(run_clean --dry-run); rc=$?
  dead=$(section "$out" "Dead"); kept=$(section "$out" "Kept"); stray=$(section "$out" "Stray unison state")
  ok=true
  for f in arLIVE fpLIVE arOLD fpOLD arLINK arUNMNT arMNT arDEAD; do
    grep -qF "file  $U/$f" <<< "$dead" || { ok=false; fail "vault $state: dead missing $f"; }
  done
  grep -qF "plain directory 'plain' on a node with a state vault" <<< "$dead" || { ok=false; fail "vault $state: reason: $dead"; }
  grep -q "^  none" <<< "$kept" || { ok=false; fail "vault $state: kept not empty: $kept"; }
  grep -qF "archive  $U/arSTRAY" <<< "$stray" && ! grep -qF "file  $U/arSTRAY" <<< "$dead" \
    || { ok=false; fail "vault $state: unmanaged root not stray: $out"; }
  [ "$ok" = true ] && pass "vault $state: plain-directory archives dead, unmanaged root still stray"
done
build_fixture; vault_mounted
out=$(run_clean --yes); rc=$?
[ "$rc" -eq 0 ] && [ ! -e "$U/arLIVE" ] && [ ! -e "$U/fpLIVE" ] && [ ! -e "$U/arLINK" ] \
  && [ -f "$U/arSTRAY" ] && [ -d "$H/plain" ] && [ -d "$H/elsewhere/proj" ] \
  && pass "vault mounted: --yes deletes the plain archives (never the roots), keeps the stray" \
  || fail "vault --yes (rc=$rc): $out"

#############################################################################
echo "5. no --yes on a closed stdin: declined, nothing changes"
build_fixture
before=$(snapshot)
out=$(run_clean < /dev/null); rc=$?
[ "$rc" -eq 0 ] || fail "declined run exited $rc"
grep -q "Nothing deleted" <<< "$out" || fail "no decline message: $out"
[ "$(snapshot)" = "$before" ] && pass "declined run changed nothing" || fail "declined run changed files"

#############################################################################
echo "6. unison running: nothing deleted"
out=$(MOCK_UNISON_RUNNING=1 run_clean --yes); rc=$?
[ "$rc" -eq 1 ] || fail "running-unison run exited $rc (want 1)"
[ "$(snapshot)" = "$before" ] && pass "nothing deleted while unison runs" || fail "files changed while unison runs"
grep -qF "$U/lkSTALE: lock held" <<< "$out" || fail "running: lock not reported as held"

#############################################################################
echo "7. --retire <item>: refusals change nothing"
for item in NOSUCH LIVE DEAD UNMNT arSTRAY plainx "$H/arbitrary" "$U"; do
  out=$(run_clean --retire "$item" --yes); rc=$?
  [ "$rc" -eq 1 ] || fail "--retire '$item' exited $rc (want 1): $out"
  grep -q "not listed as retirable" <<< "$out" || fail "--retire '$item' message: $out"
done
out=$(run_clean --retire plain --retire NOSUCH --yes); rc=$?
[ "$rc" -eq 1 ] || fail "--retire listed+unlisted exited $rc (want 1)"
out=$(run_clean --retire); rc=$?
[ "$rc" -eq 1 ] || fail "--retire with no item exited $rc"
out=$(run_clean --retire-dir "$H/proj/.unison" --yes); rc=$?
[ "$rc" -eq 1 ] && grep -qF -- "--retire-dir was removed" <<< "$out" && grep -qF -- "'--retire <path>'" <<< "$out" \
  || fail "--retire-dir: rc=$rc $out"
[ "$(snapshot)" = "$before" ] && pass "unlisted items, dead hashes, --retire-dir: exit 1, nothing changed" \
  || fail "a refused --retire changed files"
# A bare hash is not an item (the hash form was dropped): the listed stray
# archive's hash, with and without 'ar', is refused.
for item in STRAY arSTRAY; do
  out=$(run_clean --retire "$item" --yes); rc=$?
  [ "$rc" -eq 1 ] && grep -q "not listed as retirable" <<< "$out" || fail "bare hash '$item': rc=$rc $out"
done
[ "$(snapshot)" = "$before" ] && pass "a bare stray-archive hash: exit 1, nothing changed" \
  || fail "a bare hash changed files"
# A hash that equals a kept root's name is the name match, nothing else.
write_ar "$U/arplain" "$H/deep/nested/dir" "/Users/test/peer/other"
out=$(run_clean --retire plain --dry-run); rc=$?
[ "$rc" -eq 0 ] && grep -qF "kept root 'plain'" <<< "$out" \
  && ! grep -qF "$U/arplain" <<< "$(section "$out" "Retire (delete):")" \
  && pass "an item equal to a kept name and a stray hash matches the name only" \
  || fail "name vs hash: rc=$rc $out"
rm -f "$U/arplain"
# Ambiguous: a kept root named like a stray archive file, named relative to
# ~/.unison, matches both the name and the path.
mkdir -p "$H/arSTRAY"
write_ar "$U/arNAMEX" "$H/arSTRAY" "/Users/test/peer/arSTRAY"
amb_before=$(snapshot)
out=$(cd "$U" && run_clean --retire arSTRAY --yes); rc=$?
[ "$rc" -eq 1 ] && grep -q "matches more than one listed item" <<< "$out" \
  && [ "$(snapshot)" = "$amb_before" ] && pass "an ambiguous item (name and path): exit 1, nothing changed" \
  || fail "ambiguous --retire: rc=$rc $out"
rm -rf "$H/arSTRAY"; rm -f "$U/arNAMEX"
# Locked: a kept archive with its lk*.
: > "$U/lkOLD"
lk_before=$(snapshot)
out=$(run_clean --retire oldplain --yes); rc=$?
[ "$rc" -eq 1 ] && grep -q "is locked" <<< "$out" && [ "$(snapshot)" = "$lk_before" ] \
  && pass "a locked archive: exit 1, nothing changed" || fail "locked --retire: rc=$rc $out"
rm -f "$U/lkOLD"

#############################################################################
echo "8. --retire <item>: dry run, decline, running unison change nothing"
out=$(run_clean --retire plain --dry-run); rc=$?
[ "$rc" -eq 0 ] && grep -q "Dry run: 2 item(s) would be deleted" <<< "$out" \
  || fail "--retire --dry-run: rc=$rc $out"
out=$(run_clean --retire plain < /dev/null); rc=$?
[ "$rc" -eq 0 ] && grep -q "Nothing deleted" <<< "$out" || fail "--retire declined: rc=$rc $out"
grep -qF "kept root 'plain'" <<< "$out" && grep -qF "$U/arLIVE  root $H/plain <-> //peer//Users/test/peer/plain" <<< "$out" \
  || fail "--retire does not show the pair: $out"
grep -q "the pair's next sync starts fresh" <<< "$out" && grep -q "inconsistent state" <<< "$out" \
  || fail "--retire warning / prompt: $out"
out=$(MOCK_UNISON_RUNNING=1 run_clean --retire plain --yes); rc=$?
[ "$rc" -eq 1 ] || fail "--retire with unison running exited $rc (want 1)"
[ "$(snapshot)" = "$before" ] && pass "dry run, decline and running unison changed nothing" \
  || fail "--retire dry run / decline / running changed files"

#############################################################################
echo "9. --retire <item> deletes exactly the item"
out=$(run_clean --retire plain --yes); rc=$?
[ "$rc" -eq 0 ] || fail "--retire plain exited $rc: $out"
expect=$(grep -v -e ' ./.unison/arLIVE$' -e ' ./.unison/fpLIVE$' <<< "$before")
[ "$(snapshot)" = "$expect" ] && pass "--retire <name> deleted exactly arLIVE and fpLIVE" \
  || fail "--retire plain: $(diff <(echo "$expect") <(snapshot))"
out=$(run_clean --retire "$H/deep/../.unison/arSTRAY" --yes); rc=$?
expect=$(grep -v -e ' ./.unison/arSTRAY$' -e ' ./.unison/fpSTRAY$' -e ' ./.unison/scSTRAY$' <<< "$expect")
[ "$rc" -eq 0 ] && [ "$(snapshot)" = "$expect" ] \
  && pass "--retire <archive path> (non-canonical spelling) deleted exactly arSTRAY, fpSTRAY and scSTRAY" \
  || fail "--retire archive path: rc=$rc $(diff <(echo "$expect") <(snapshot))"
out=$(run_clean --retire "$H/deep/../proj/.unison" --yes); rc=$?
expect=$(grep -v -e ' ./proj/.unison/' <<< "$expect")
[ "$rc" -eq 0 ] && [ "$(snapshot)" = "$expect" ] && [ ! -e "$H/proj/.unison" ] \
  && pass "--retire <path> (non-canonical spelling) deleted exactly the stray dir" \
  || fail "--retire path: rc=$rc $out"

#############################################################################
echo "10. --yes deletes dead residue only"
build_fixture
out=$(run_clean --yes); rc=$?
[ "$rc" -eq 0 ] || fail "--yes exited $rc: $out"
for f in arDEAD fpDEAD scDEAD arUNMNT arVOL arMNT fpORPHAN lkSTALE unison.log; do
  [ -e "$U/$f" ] && fail "--yes left dead $f"
done
[ -e "$H/unison.log" ] || [ -e "$H/unison.log.1" ] && fail "--yes left \$HOME/unison.log*"
if [ "$DARWIN" = true ]; then
  [ -e "$LIB" ] && fail "--yes left the dormant Library dir"
  [ -d "$H/Library/Application Support" ] || fail "--yes removed more than the dormant dir"
fi
for f in arLIVE fpLIVE arOLD fpOLD arLINK arSTRAY fpSTRAY scSTRAY arJUNK default.prf; do
  [ -f "$U/$f" ] || fail "--yes deleted kept $f"
done
[ -e "$H/.vera-sync" ] && fail "--yes left the pre-v3.0.0 ~/.vera-sync"
[ -d "$H/proj/.unison" ] || fail "--yes deleted stray state"
[ -d "$H/plain" ] && [ -d "$H/mount/box" ] && [ -d "$H/mount/cbox/cbox" ] || fail "--yes touched a root"
[ "$FAILED" -eq 0 ] && pass "dead deleted; kept, stray and report-only survive"
out=$(run_clean --yes); rc=$?
[ "$rc" -eq 0 ] && grep -q "Nothing to delete" <<< "$out" \
  && pass "second run finds nothing dead" || fail "second run: rc=$rc $out"

#############################################################################
echo "11. \$UNISON set elsewhere: ~/.unison is still read by responders, never dormant"
build_fixture
mkdir -p "$TEST_DIR/elsewhere"
out=$(PATH="$BIN:$PATH" HOME="$H" UNISON="$TEST_DIR/elsewhere" \
      "$PROJECT_ROOT/bin/clean_state.sh" --dry-run 2>&1)
grep -qF "dir  $U" <<< "$(section "$out" "Dead")" && fail "~/.unison listed as dormant under \$UNISON"
grep -qF "$U/arLIVE" <<< "$(section "$out" "Kept")" \
  && pass "~/.unison archives still classified per file" || fail "~/.unison not scanned under \$UNISON: $out"

#############################################################################
echo "12. \$UNISON inside a mounted container: encrypted state, never scanned"
build_fixture
mkdir -p "$H/mount/cbox/.unison"
write_ar "$H/mount/cbox/.unison/arINSIDE" "$H/mount/cbox/cbox" "/Users/test/peer/cbox"
out=$(PATH="$BIN:$PATH" HOME="$H" UNISON="$H/mount/cbox/.unison" \
      "$PROJECT_ROOT/bin/clean_state.sh" --yes 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -f "$H/mount/cbox/.unison/arINSIDE" ] \
  && grep -qF "encrypted, not scanned: $H/mount/cbox/.unison" <<< "$out" \
  && pass "a unison dir inside a mounted container is left alone" || fail "encrypted dir (rc=$rc): $out"

#############################################################################
echo "13. vera diag sync reports the dormant dir and stray logs"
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
rm -rf "$H/proj/.unison"   # stray state: report-only, never removed by a plain run
res=$(awk '/^== residue/ {on=1} on' <<< "$(run_diag)")
grep -qF "none (no dormant unison dir, no stray unison.log, no stray unison state, nothing orphaned)" <<< "$res" \
  && pass "diag reports residue, and none after vera clean" || fail "diag after clean: $res"

if [ "$FAILED" -ne 0 ]; then
  exit 1
fi
echo "Test passed: vera clean classifies, deletes only dead residue, and diag reports it."
