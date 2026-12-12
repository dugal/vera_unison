#!/usr/bin/env bash
# Test script for the orphaned class of `vera clean`: what a
# container or plain -d directory removed by hand leaves behind, fed by the
# shared detection routine vera_orphans (lib/common.sh).
#
# Builds hand-deletion debris in a scratch, canonicalized $HOME -- a throwaway
# container and a plain dir removed by hand, leaving a dangling mount link,
# an empty mount dir and archives in the state vault -- with a PATH-injected
# pgrep / veracrypt and synthetic archive headers on leak-allowed /home/...
# peer paths. Never touches real containers, the real unison dirs or any
# host.
#
# COVERS: clean.residue

set -u

usage() {
  cat <<EOF2
Usage: $0 [-h|--help]
  Unit test for vera clean's orphaned class: with the vault mounted,
  --dry-run lists the dangling link, empty mount dir and vault archives,
  --yes removes them and a second run lists none; an archive whose root
  exists or may return is never deleted; with the vault unmounted the
  listing says it was not inspected and nothing in it changes; --keep moves
  orphans into <vault>/kept/<timestamp>/; the widened help text.
  Example: $0
EOF2
}
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1

FAILED=0
fail() { echo "Test failed: $*"; FAILED=1; }
pass() { echo "  ok: $*"; }

TEST_DIR=$(cd "$(mktemp -d /tmp/vu140_test.XXXX)" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
BIN="$TEST_DIR/bin"
VC_LIST="$TEST_DIR/vc_list"
VM="$H/mount/vera-state"          # the vault's mount point
VS="$VM/.unison"                  # the vault's state dir when mounted

write_ar() {  # <file> <own root> <other root>
  printf 'Unison archive format 23\nArchive for root //thishost/%s synchronizing roots //peer/%s, //thishost/%s\n\001\002\003' \
    "$2" "$3" "$2" > "$1"
}

build_fixture() {
  rm -rf "$H" "$BIN"
  mkdir -p "$H/.unison" "$H/volume" "$H/mount" "$BIN"
  : > "$VC_LIST"
  # live, mounted container: never touched
  : > "$H/volume/live.hc"
  mkdir -p "$H/mount/live/live"
  ln -s "$H/mount/live/live" "$H/live"
  echo "2: $H/volume/live.hc /dev/disk9 $H/mount/live" >> "$VC_LIST"
  # unmounted container, file present: never touched
  : > "$H/volume/idle.hc"
  mkdir -p "$H/mount/idle"
  ln -s "$H/mount/idle/idle" "$H/idle"
  # Hand-deletion debris: throwaway container 'scratch' removed by hand
  mkdir -p "$H/mount/scratch"
  ln -s "$H/mount/scratch/scratch" "$H/scratch"
  # a plain -d dir still present
  mkdir -p "$H/plain"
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

# The vault, mounted, holding the debris archives plus ones that must stay.
vault_mounted() {
  mkdir -p "$VM/vera-state" "$VS"
  : > "$H/volume/vera-state"
  ln -s "$VM/vera-state" "$H/vera-state"
  echo "1: $H/volume/vera-state /dev/disk8 $VM" >> "$VC_LIST"
  # gone container root (the throwaway container)
  write_ar "$VS/arSCRATCH" "$H/mount/scratch/scratch" "/home/peer/scratch"
  echo fp > "$VS/fpSCRATCH"; echo sc > "$VS/scSCRATCH"
  # gone plain -d root (the throwaway plain dir, removed by hand)
  write_ar "$VS/arTOSS" "$H/tossdir" "/home/peer/tossdir"
  echo fp > "$VS/fpTOSS"
  # root may return: a detached volume
  write_ar "$VS/arAWAY" "/Volumes/NoSuchSSD-vu140/away" "/home/peer/away"
  # root still present
  write_ar "$VS/arPLAIN" "$H/plain" "/home/peer/plain"
  echo fp > "$VS/fpPLAIN"
  # container unmounted, file present
  write_ar "$VS/arIDLE" "$H/mount/idle/idle" "/home/peer/idle"
}

run_clean() {
  PATH="$BIN:$PATH" HOME="$H" env -u UNISON "$PROJECT_ROOT/bin/clean_state.sh" "$@" 2>&1
}
section() {  # <output> <heading prefix>: lines of that section up to a blank line
  awk -v h="$2" 'index($0, h) == 1 {on=1; next} on && /^$/ {on=0} on' <<< "$1"
}
tree() { (cd "$H" && find . -print | LC_ALL=C sort); }
MUST_STAY=""
must_stay_ok() {
  local x
  for x in "$VS/arAWAY" "$VS/arPLAIN" "$VS/fpPLAIN" "$VS/arIDLE" "$H/live" "$H/idle" \
           "$H/mount/idle" "$H/mount/live/live" "$H/plain" "$H/vera-state" "$H/volume/idle.hc"; do
    [ -e "$x" ] || [ -L "$x" ] || { fail "removed $x"; return 1; }
  done
  return 0
}

#############################################################################
echo "1. --help and the dispatcher carry the widened description"
out=$(./bin/vera clean --help 2>&1); rc=$?
[ "$rc" -eq 0 ] && grep -qF "dead residue on this node, plaintext or in the state" <<< "$out" \
  && grep -q "^    orphaned" <<< "$out" && pass "--help: widened description and orphaned class" \
  || fail "--help (rc=$rc): $out"
out=$(./bin/vera --help 2>&1)
grep -qF "clean      Remove vera's own dead residue, plaintext or in the vault" <<< "$out" \
  && pass "dispatcher one-liner widened" || fail "dispatcher: $out"

#############################################################################
echo "2. vault mounted: --dry-run lists the debris as orphaned, changes nothing"
build_fixture; vault_mounted
before=$(tree)
out=$(run_clean --dry-run); rc=$?
[ "$rc" -eq 0 ] || fail "--dry-run exited $rc"
[ "$(tree)" = "$before" ] && pass "--dry-run changed nothing" || fail "--dry-run changed the tree"
orph=$(section "$out" "Orphaned")
for x in "link  $H/scratch" "mountdir  $H/mount/scratch" \
         "file  $VS/arSCRATCH" "file  $VS/fpSCRATCH" "file  $VS/scSCRATCH" \
         "file  $VS/arTOSS" "file  $VS/fpTOSS"; do
  grep -qF -- "$x" <<< "$orph" || fail "orphaned: missing '$x': $orph"
done
grep -qF "container 'scratch': root $H/mount/scratch/scratch no longer exists" <<< "$orph" \
  && grep -qF "plain directory 'tossdir': root $H/tossdir no longer exists" <<< "$orph" \
  || fail "orphaned: reasons: $orph"
grep -qF "archive  $VS/arAWAY  root /Volumes/NoSuchSSD-vu140/away" <<< "$orph" \
  && grep -qF "volume /Volumes/NoSuchSSD-vu140 is not attached; left in place (root may return)" <<< "$orph" \
  || fail "orphaned: may-return archive not listed as left in place: $orph"
for x in arAWAY arPLAIN fpPLAIN arIDLE; do
  grep -qF "file  $VS/$x" <<< "$out" && fail "listed $x for deletion"
done
for x in "$H/live" "$H/idle" "$H/mount/idle" "$H/vera-state"; do
  grep -qF "  $x" <<< "$orph" && fail "orphaned lists $x"
done
grep -q "Dry run: 7 item(s) would be deleted" <<< "$out" || fail "dry-run count: $out"
[ "$FAILED" -eq 0 ] && pass "link, mount dir and vault archives listed; may-return left in place"

#############################################################################
echo "3. no --yes on a closed stdin: declined, nothing changes"
out=$(run_clean < /dev/null); rc=$?
[ "$rc" -eq 0 ] && grep -q "Nothing deleted" <<< "$out" && [ "$(tree)" = "$before" ] \
  && pass "declined run changed nothing" || fail "declined (rc=$rc): $out"

#############################################################################
echo "4. --yes removes them; a second run lists none"
out=$(run_clean --yes); rc=$?
[ "$rc" -eq 0 ] || fail "--yes exited $rc: $out"
for x in "$H/scratch" "$H/mount/scratch" "$VS/arSCRATCH" "$VS/fpSCRATCH" "$VS/scSCRATCH" \
         "$VS/arTOSS" "$VS/fpTOSS"; do
  { [ -e "$x" ] || [ -L "$x" ]; } && fail "--yes left $x"
done
must_stay_ok && pass "--yes removed the orphans and nothing else"
out=$(run_clean --dry-run)
orph=$(section "$out" "Orphaned")
grep -qE "^  (link|mountdir|file)  " <<< "$orph" && fail "second run still lists orphans: $orph"
grep -q "^  none to delete" <<< "$orph" && grep -qF "archive  $VS/arAWAY" <<< "$orph" \
  && pass "second run lists none (the may-return archive stays listed, left in place)" \
  || fail "second run: $orph"

#############################################################################
echo "5. re-checked at deletion time: a container file that comes back is left alone"
build_fixture; vault_mounted
: > "$H/volume/scratch.hc"
out=$(run_clean --dry-run)
orph=$(section "$out" "Orphaned")
if grep -qF "$H/scratch" <<< "$orph" || grep -qF "$VS/arSCRATCH" <<< "$orph"; then
  fail "container with its file back still orphaned: $orph"
else
  pass "a container whose file is present is not orphaned"
fi
# The race: the container file reappears after the listing, before deletion.
# The veracrypt mock counts its calls; a dry run shows how many the listing
# makes, and the next call (the deletion-time re-check) restores the file.
build_fixture; vault_mounted
cat > "$BIN/veracrypt" <<MOCK
#!/usr/bin/env bash
n=\$(cat "$TEST_DIR/vc_calls" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" > "$TEST_DIR/vc_calls"
[ -n "\${VC_RESTORE_AT:-}" ] && [ "\$n" -ge "\$VC_RESTORE_AT" ] && : > "$H/volume/scratch.hc"
cat "$VC_LIST" 2>/dev/null
exit 0
MOCK
rm -f "$TEST_DIR/vc_calls"; run_clean --dry-run >/dev/null
listing_calls=$(cat "$TEST_DIR/vc_calls")
rm -f "$TEST_DIR/vc_calls"
out=$(VC_RESTORE_AT=$((listing_calls + 1)) run_clean --yes); rc=$?
rm -f "$H/volume/scratch.hc"
[ "$rc" -eq 1 ] && [ -L "$H/scratch" ] && [ -d "$H/mount/scratch" ] && [ -f "$VS/arSCRATCH" ] \
  && [ -f "$VS/fpSCRATCH" ] && grep -q "no longer orphaned; left in place" <<< "$out" \
  && [ ! -e "$VS/arTOSS" ] && pass "orphans gone stale by deletion time left in place (exit 1); the rest removed" \
  || fail "deletion-time re-check (rc=$rc, listing calls $listing_calls): $out"

#############################################################################
echo "6. vault not mounted: listing says not inspected, nothing in it touched"
build_fixture; vault_mounted
# Unmount: the mock no longer lists it, and its contents are out of reach.
grep -v "vera-state" "$VC_LIST" > "$VC_LIST.new"; mv "$VC_LIST.new" "$VC_LIST"
vbefore=$(cd "$VM" && find . -print | LC_ALL=C sort)
out=$(run_clean --dry-run); rc=$?
orph=$(section "$out" "Orphaned")
[ "$rc" -eq 0 ] && grep -qF "vault not inspected: state vault not mounted; its archives were not inspected" <<< "$orph" \
  && pass "listing says the vault was not inspected" || fail "vault unmounted (rc=$rc): $orph"
grep -qF "$VS/" <<< "$orph" && fail "vault archives listed while unmounted: $orph"
grep -qF "link  $H/scratch" <<< "$orph" || fail "link not listed with the vault unmounted: $orph"
out=$(run_clean --yes); rc=$?
[ "$(cd "$VM" && find . -print | LC_ALL=C sort)" = "$vbefore" ] \
  && pass "--yes with the vault unmounted touched nothing in it" || fail "vault changed while unmounted"
[ -L "$H/scratch" ] && fail "--yes left the dangling link with the vault unmounted"

#############################################################################
echo "7. --keep moves orphans into <vault>/kept/<timestamp>/"
build_fixture; vault_mounted
out=$(run_clean --keep --yes); rc=$?
[ "$rc" -eq 0 ] || fail "--keep exited $rc: $out"
kd=$(ls -d "$VM"/kept/* 2>/dev/null | head -1)
if [ -n "$kd" ]; then
  [ -L "$kd$H/scratch" ] && [ "$(readlink "$kd$H/scratch")" = "$H/mount/scratch/scratch" ] \
    || fail "--keep: link not kept: $(cd "$kd" && find . -print)"
  [ -d "$kd$H/mount/scratch" ] || fail "--keep: mount dir not kept"
  for x in arSCRATCH fpSCRATCH scSCRATCH arTOSS fpTOSS; do
    cmp -s "$kd$VS/$x" /dev/null && fail "--keep: $x empty"
    [ -f "$kd$VS/$x" ] || fail "--keep: $x not kept"
    [ -e "$VS/$x" ] && fail "--keep: $x original left"
  done
  { [ -L "$H/scratch" ] || [ -e "$H/mount/scratch" ]; } && fail "--keep: originals left"
  must_stay_ok && [ "$FAILED" -eq 0 ] && pass "--keep moved every orphan into $VM/kept/<timestamp>/"
else
  fail "--keep: no kept dir: $out"
fi
out=$(run_clean --dry-run)
grep -qF "$VM/kept" <<< "$(section "$out" "Orphaned")" && fail "kept copies listed as orphans"

#############################################################################
echo "8. unison running: nothing in the vault deleted"
build_fixture; vault_mounted
before=$(tree)
out=$(MOCK_UNISON_RUNNING=1 run_clean --yes); rc=$?
[ "$rc" -eq 1 ] && [ "$(tree)" = "$before" ] && pass "nothing deleted while unison runs" \
  || fail "running (rc=$rc): $out"

#############################################################################
echo "9. vera diag sync reports the orphans on the same facts line"
build_fixture; vault_mounted
run_diag() {
  PATH="$BIN:$PATH" HOME="$H" env -u UNISON "$PROJECT_ROOT/bin/vera_diag.sh" sync "$@" 2>&1 </dev/null
}
res=$(awk '/^== residue/ {on=1} on' <<< "$(run_diag)")
cl=$(section "$(run_clean --dry-run)" "Orphaned")
ok=true
for x in "orphaned link            $H/scratch" "orphaned mount dir       $H/mount/scratch" \
         "orphaned vault archive   $VS/arSCRATCH" "orphaned vault archive   $VS/arTOSS" \
         "vault archive            $VS/arAWAY"; do
  grep -qF -- "$x" <<< "$res" || { ok=false; fail "diag: missing '$x': $res"; }
done
why=$(grep -F "state vault archive of plain directory 'tossdir'" <<< "$cl" | sed 's/^ *//')
[ -n "$why" ] && grep -qF -- "$why" <<< "$res" || { ok=false; fail "diag facts differ from clean's: '$why' / $res"; }
grep -qF "remove with 'vera clean'" <<< "$res" || { ok=false; fail "diag: no vera clean hint"; }
[ "$ok" = true ] && pass "diag lists every orphan with clean's facts line"
grep -v "vera-state" "$VC_LIST" > "$VC_LIST.new"; mv "$VC_LIST.new" "$VC_LIST"
res=$(awk '/^== residue/ {on=1} on' <<< "$(run_diag)")
grep -qF "vault not inspected" <<< "$res" && ! grep -qF "$VS/" <<< "$res" \
  && pass "diag: vault unmounted reported as not inspected" || fail "diag unmounted: $res"

if [ "$FAILED" -ne 0 ]; then
  echo "test_clean_orphaned: FAILED"
  exit 1
fi
echo "test_clean_orphaned: all passed"
