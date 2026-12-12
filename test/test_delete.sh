#!/usr/bin/env bash
# Test script for `vera delete`, including the state vault.
#
# COVERS: delete.containers
#
# Runs bin/delete_veracrypt.sh under a PATH-injected veracrypt/sudo mock and
# a canonical scratch $HOME. The mock lists the containers named in
# $MOUNTED as mounted at $HOME/mount/<name>; its dismount empties that mount
# point (as a real dismount would leave it) unless the path contains
# $FAIL_ON, in which case it fails. Nothing here needs sudo or a real
# veracrypt. Archive headers use synthetic hosts and /home/... paths.
#
# Step 3 (vault archives) goes through vera_orphans: an archive in the vault
# whose own root was the deleted container is removed with its fp/sc; an
# unrelated vault archive is left; with the vault unmounted, the run says
# `vera clean` finishes it.

set -u

usage() {
  cat <<EOF
Usage: $0 [-h|--help]
  Unit test for vera delete: validation, typed confirmation,
  per-name deletion, dismount failure, --dry-run, the peer report, and
  deleting the state vault (vera-state) last with its warnings.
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

TEST_DIR=$(mktemp -d /tmp/vu141_test.XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
BIN="$TEST_DIR/bin"
mkdir -p "$BIN"

cat > "$BIN/veracrypt" <<'MOCK'
#!/usr/bin/env bash
case "$*" in
  *"--text --list"*)
    i=1
    for n in ${MOUNTED:-}; do
      f="$HOME/volume/$n"
      [ -f "$f" ] || f="$HOME/volume/$n.hc"
      echo "$i: $f /dev/disk9$i $HOME/mount/$n"
      i=$((i + 1))
    done
    ;;
  *--dismount*)
    mp="${*: -1}"
    echo "DISMOUNT $mp" >> "$HOME/.mocklog"
    if [ -n "${FAIL_ON:-}" ] && [[ "$mp" == *"$FAIL_ON"* ]]; then
      echo "mock: dismount failed" >&2; exit 1
    fi
    case "$mp" in
      "$HOME"/mount/*) rm -rf "$mp"/* "$mp"/.unison ;;
    esac
    ;;
  *) echo "mock veracrypt: unhandled $*" >&2; exit 1 ;;
esac
MOCK
printf '#!/usr/bin/env bash\nexec "$@"\n' > "$BIN/sudo"
chmod +x "$BIN/veracrypt" "$BIN/sudo"

write_archive() {  # <file> <own host> <own path> <peer host> <peer path>
  printf 'Unison archive format 23\nArchive for root //%s/%s synchronizing roots //%s/%s, //%s/%s\n\001\002' \
    "$2" "$3" "$4" "$5" "$2" "$3" > "$1"
}

# Fresh fixture: alpha (mounted, mount symlink, two archives), beta.hc
# (mounted, mount symlink), gamma (not mounted, dangling mount symlink),
# a state vault with one archive, and an unrelated file.
setup() {
  rm -rf "$H"; mkdir -p "$H/volume" "$H/mount"
  H=$(cd "$H" && pwd -P)
  local n
  for n in alpha beta gamma; do mkdir -p "$H/mount/$n"; done
  : > "$H/volume/alpha"; : > "$H/volume/beta.hc"; : > "$H/volume/gamma"
  : > "$H/volume/vera-state"
  for n in alpha beta; do
    mkdir -p "$H/mount/$n/$n" "$H/mount/$n/.unison"
    ln -s "$H/mount/$n/$n" "$H/$n"
  done
  ln -s "$H/mount/gamma/gamma" "$H/gamma"
  write_archive "$H/mount/alpha/.unison/ar0001" thishost "$H/mount/alpha/alpha" \
    peer /home/peer/mount/alpha/alpha
  write_archive "$H/mount/alpha/.unison/ar0002" thishost "$H/mount/alpha/alpha" \
    otherpeer /home/peer/alpha
  mkdir -p "$H/mount/vera-state/vera-state" "$H/mount/vera-state/.unison"
  ln -s "$H/mount/vera-state/vera-state" "$H/vera-state"
  write_archive "$H/mount/vera-state/.unison/arvault" thishost /home/u/proj \
    peer /home/peer/proj
  write_archive "$H/mount/vera-state/.unison/arC1" thishost "$H/mount/alpha/alpha" \
    peer /home/peer/alpha
  : > "$H/mount/vera-state/.unison/fpC1"; : > "$H/mount/vera-state/.unison/scC1"
  echo keep > "$H/unrelated"
  rm -f "$H/.mocklog"
}

snapshot() { (cd "$H" && find . -print | LC_ALL=C sort) ; }

run_delete() {  # <stdin> <mounted> <fail-on> <args...>
  local input="$1" mounted="$2" failon="$3"; shift 3
  printf '%s' "$input" | PATH="$BIN:$PATH" HOME="$H" MOUNTED="$mounted" \
    FAIL_ON="$failon" "$PROJECT_ROOT/bin/delete_veracrypt.sh" "$@" 2>&1
}

MNT="alpha beta vera-state"

# --- help / dispatcher ----------------------------------------------------

out=$("$PROJECT_ROOT/bin/vera" delete --help 2>&1); rc=$?
[ "$rc" -eq 0 ] && grep -q "Examples:" <<< "$out" && grep -q "vera delete" <<< "$out" \
  && pass "vera delete --help exits 0 with an example" \
  || fail "vera delete --help rc=$rc"$'\n'"$out"
"$PROJECT_ROOT/bin/vera" --help | grep -q "^  delete " \
  && pass "vera --help lists delete" || fail "vera --help does not list delete"

# --- argument errors ------------------------------------------------------

setup; before=$(snapshot)
out=$(run_delete "" "$MNT" ""); rc=$?
[ "$rc" -ne 0 ] && grep -q "At least one container name" <<< "$out" \
  && pass "no names -> error" || fail "no names rc=$rc"$'\n'"$out"

for f in -D -E; do
  out=$(run_delete "" "$MNT" "" "$f" alpha); rc=$?
  [ "$rc" -eq 1 ] && grep -q "removed in v3.0.0" <<< "$out" \
    && pass "$f refused naming the replacement" || fail "$f rc=$rc"$'\n'"$out"
done
out=$(run_delete "" "$MNT" "" --debug --dry-run alpha); rc=$?
[ "$rc" -eq 1 ] && pass "--debug with --dry-run refused" || fail "--debug --dry-run rc=$rc"

# Unknown name among several: nothing changes, no dismount, no prompt.
out=$(run_delete $'alpha nosuch beta\n' "$MNT" "" --debug alpha nosuch beta); rc=$?
[ "$rc" -ne 0 ] && grep -q "No container file for 'nosuch'" <<< "$out" \
  && pass "unknown name among several -> error, rc=$rc" \
  || fail "unknown name rc=$rc"$'\n'"$out"
grep -q "Type every name" <<< "$out" && fail "unknown name still prompted"
[ ! -e "$H/.mocklog" ] && pass "unknown name -> no dismount" || fail "unknown name dismounted"
[ "$(snapshot)" = "$before" ] && pass "unknown name -> nothing changed" \
  || fail "unknown name changed the tree"

out=$(run_delete "" "$MNT" "" ../alpha); rc=$?
[ "$rc" -ne 0 ] && pass "path-shaped name refused" || fail "../alpha accepted"

# --- typed confirmation ---------------------------------------------------

for bad in $'alpha\n' $'alpha bet\n' $'\n' "" $'alpha beta gamma\n' $'*\n'; do
  setup; before=$(snapshot)
  out=$(run_delete "$bad" "$MNT" "" alpha beta); rc=$?
  label=$(printf '%q' "$bad")
  [ "$rc" -ne 0 ] && grep -q "Aborted" <<< "$out" \
    && pass "confirmation $label aborts" || fail "confirmation $label rc=$rc"$'\n'"$out"
  [ ! -e "$H/.mocklog" ] && [ "$(snapshot)" = "$before" ] \
    && pass "confirmation $label -> nothing changed" \
    || fail "confirmation $label changed something"
done

# Correct confirmation, reverse order, duplicate name on the command line.
setup
out=$(run_delete $'beta alpha\n' "$MNT" "" alpha beta alpha); rc=$?
[ "$rc" -eq 0 ] && pass "correct confirmation -> rc 0" || fail "delete rc=$rc"$'\n'"$out"
left=""
for p in volume/alpha volume/beta.hc mount/alpha mount/beta alpha beta; do
  { [ -e "$H/$p" ] || [ -L "$H/$p" ]; } && left="$left $p"
done
[ -z "$left" ] && pass "container files, mount dirs and symlinks removed" \
  || fail "still present after delete:$left"$'\n'"$out"
[ "$(grep -c DISMOUNT "$H/.mocklog")" -eq 2 ] && pass "each name dismounted once (duplicate collapsed)" \
  || fail "dismount count: $(cat "$H/.mocklog")"
[ -e "$H/volume/gamma" ] && [ -L "$H/gamma" ] && [ -f "$H/unrelated" ] \
  && pass "unnamed container and unrelated files untouched" || fail "unnamed content touched"
V="$H/mount/vera-state/.unison"
[ ! -e "$V/arC1" ] && [ ! -e "$V/fpC1" ] && [ ! -e "$V/scC1" ] \
  && grep -q "vault archive removed: arC1" <<< "$out" \
  && pass "vault archive of the deleted container removed with its fp/sc" \
  || fail "vault archive arC1 not removed"$'\n'"$out"
[ -f "$V/arvault" ] && pass "unrelated vault archive left" || fail "unrelated vault archive removed"
grep -q "alpha: deleted" <<< "$out" && grep -q "beta: deleted" <<< "$out" \
  && pass "summary lists both deleted" || fail "summary"$'\n'"$out"

# --- vault not mounted ---------------------------------------------------

setup
out=$(run_delete $'alpha\n' "alpha beta" "" alpha); rc=$?
[ "$rc" -eq 0 ] && [ ! -e "$H/volume/alpha" ] && [ -f "$H/mount/vera-state/.unison/arC1" ] \
  && grep -q "state vault not mounted; left for 'vera clean'" <<< "$out" \
  && pass "vault not mounted: container deleted, vault archives left for vera clean" \
  || fail "vault unmounted rc=$rc"$'\n'"$out"

# --- peer report ----------------------------------------------------------

setup
out=$(run_delete "" "$MNT" "" --dry-run alpha gamma); rc=$?
grep -q "peer still holds: //peer//home/peer/mount/alpha/alpha  (container peer" <<< "$out" \
  && pass "peer report: container peer root from header" || fail "no container-peer line"$'\n'"$out"
grep -q "peer still holds: //otherpeer//home/peer/alpha  (plain peer" <<< "$out" \
  && pass "peer report: plain peer root from header" || fail "no plain-peer line"$'\n'"$out"
grep -q "peers: not read (container not mounted" <<< "$out" \
  && pass "peer report: unmounted container says not read" || fail "no not-mounted line"$'\n'"$out"

# Local pair: both replicas' archives sit in the container's state
# dir (container <-> local SSD). The SSD side's own archive is not a peer
# source, the container is never listed as its own peer, and the SSD side is
# reported as removed with the container, not as held in a state vault.
# beta carries the local pair alone; alpha keeps its two remote pairs.
local_pair() {
  rm -f "$H/mount/beta/.unison"/ar*
  write_archive "$H/mount/beta/.unison/arL1" thishost "$H/mount/beta/beta" \
    thishost /Volumes/ssd/beta
  write_archive "$H/mount/beta/.unison/arL2" thishost /Volumes/ssd/beta \
    thishost "$H/mount/beta/beta"
}
setup; local_pair
out=$(run_delete "" "$MNT" "" --dry-run beta); rc=$?
grep -q "//thishost/$H/mount/beta/beta" <<< "$out" \
  && fail "local pair: container listed as its own peer"$'\n'"$out" \
  || pass "local pair: the container is not listed as its own peer"
[ "$(grep -c "peer //thishost//Volumes/ssd/beta: its state was in this container too; removed with it" <<< "$out")" -eq 1 ] \
  && pass "local pair: one 'removed with it' line for the SSD side" \
  || fail "local pair: no single removed-with-it line"$'\n'"$out"
grep -q "still holds\|state vault" <<< "$(grep "Volumes/ssd/beta" <<< "$out")" \
  && fail "local pair: SSD side claimed held or in a vault"$'\n'"$out" \
  || pass "local pair: SSD side not 'still holds', not 'state vault'"
grep -q "peers: none" <<< "$out" \
  && fail "local pair: 'peers: none' printed"$'\n'"$out" || pass "local pair: no 'peers: none'"

# An archive whose own root is not this container's is never a peer source.
setup
rm -f "$H/mount/beta/.unison"/ar*
write_archive "$H/mount/beta/.unison/arX1" thishost /Volumes/ssd/beta \
  thishost "$H/mount/beta/beta"
out=$(run_delete "" "$MNT" "" --dry-run beta); rc=$?
grep -q "peer still holds\|removed with it" <<< "$out" \
  && fail "foreign-own archive reported as a peer"$'\n'"$out" \
  || pass "archive whose own root is elsewhere is not a peer source"
grep -q "peers: none" <<< "$out" \
  && pass "no own archive -> 'peers: none'" || fail "no 'peers: none'"$'\n'"$out"

# Remote pair: unchanged wording and classification.
setup
rm -f "$H/mount/beta/.unison"/ar*
write_archive "$H/mount/beta/.unison/arR1" thishost "$H/mount/beta/beta" \
  remotehost /home/r/mount/beta/beta
out=$(run_delete "" "$MNT" "" --dry-run beta); rc=$?
grep -q "^    peer still holds: //remotehost//home/r/mount/beta/beta  (container peer: its archive is in that container's state dir)$" <<< "$out" \
  && pass "remote pair: unchanged 'peer still holds' line" \
  || fail "remote pair line changed"$'\n'"$out"

# --- --dry-run ------------------------------------------------------------

setup; before=$(snapshot)
out=$(run_delete "" "$MNT" "" --dry-run alpha beta gamma); rc=$?
[ "$rc" -eq 0 ] && pass "--dry-run rc 0" || fail "--dry-run rc=$rc"$'\n'"$out"
[ "$(snapshot)" = "$before" ] && [ ! -e "$H/.mocklog" ] \
  && pass "--dry-run changes nothing" || fail "--dry-run changed something"
grep -q "Type every name" <<< "$out" && fail "--dry-run prompted"
grep -q "\[DEBUG\] Would run: veracrypt --text --dismount $H/mount/alpha" <<< "$out" \
  && grep -q "\[DEBUG\] Would run: rm -f $H/volume/gamma" <<< "$out" \
  && pass "--dry-run prints the commands" || fail "--dry-run commands"$'\n'"$out"

# --- unmounted container, dangling symlink --------------------------------

setup
out=$(run_delete $'gamma\n' "$MNT" "" gamma); rc=$?
[ "$rc" -eq 0 ] && [ ! -e "$H/volume/gamma" ] && [ ! -d "$H/mount/gamma" ] && [ ! -L "$H/gamma" ] \
  && pass "unmounted container deleted with its dangling symlink" || fail "gamma rc=$rc"$'\n'"$out"
grep -q DISMOUNT "$H/.mocklog" 2>/dev/null && fail "unmounted container was dismounted"

# --- non-symlink at ~/<name> ----------------------------------------------

setup
rm "$H/gamma"; mkdir "$H/gamma"; echo data > "$H/gamma/file"
out=$(run_delete $'gamma\n' "$MNT" "" gamma); rc=$?
[ "$rc" -eq 0 ] && [ -f "$H/gamma/file" ] && [ ! -e "$H/volume/gamma" ] \
  && grep -q "not the mount symlink" <<< "$out" \
  && pass "non-symlink ~/<name> reported and left" || fail "non-symlink rc=$rc"$'\n'"$out"

setup
rm "$H/gamma"; ln -s "$H/unrelated" "$H/gamma"
out=$(run_delete $'gamma\n' "$MNT" "" gamma); rc=$?
[ -L "$H/gamma" ] && grep -q "not the mount symlink" <<< "$out" \
  && pass "symlink elsewhere reported and left" || fail "foreign symlink"$'\n'"$out"

# --- refused dismount -----------------------------------------------------

setup
out=$(run_delete $'alpha beta gamma\n' "$MNT" "mount/beta" alpha beta gamma); rc=$?
[ "$rc" -eq 1 ] && pass "refused dismount -> rc 1" || fail "refused dismount rc=$rc"$'\n'"$out"
[ -e "$H/volume/beta.hc" ] && [ -L "$H/beta" ] && [ -d "$H/mount/beta/beta" ] \
  && pass "refused dismount -> nothing of beta removed" || fail "beta partly removed"
[ ! -e "$H/volume/alpha" ] && [ ! -e "$H/volume/gamma" ] \
  && pass "other names still deleted" || fail "others not deleted"
grep -q "beta: failed" <<< "$out" && grep -q "alpha: deleted" <<< "$out" \
  && grep -q "gamma: deleted" <<< "$out" \
  && pass "summary shows beta failed, others deleted" || fail "summary"$'\n'"$out"

# --- --debug runs and prints ----------------------------------------------

setup
out=$(run_delete $'alpha\n' "$MNT" "" --debug alpha); rc=$?
[ "$rc" -eq 0 ] && [ ! -e "$H/volume/alpha" ] && grep -q "\[DEBUG\] Would run: rm -f $H/volume/alpha" <<< "$out" \
  && pass "--debug prints and runs" || fail "--debug rc=$rc"$'\n'"$out"

# --- the state vault ----------------------------------------------------

# Listing: the four warnings and the plain pairs, then a typed confirmation
# that needs vera-state itself; anything else changes nothing.
for bad in $'\n' $'yes\n' $'vera\n' $'alpha\n'; do
  setup; mkdir -p "$H/mount/vera-state/kept"; before=$(snapshot)
  out=$(run_delete "$bad" "$MNT" "" vera-state); rc=$?
  label=$(printf '%q' "$bad")
  [ "$rc" -ne 0 ] && grep -q "Aborted" <<< "$out" && [ ! -e "$H/.mocklog" ] \
    && [ "$(snapshot)" = "$before" ] \
    && pass "vault: confirmation $label aborts, nothing changed" \
    || fail "vault: confirmation $label rc=$rc"$'\n'"$out"
done
grep -q "every plain (-d) side's unison state on this machine goes with it" <<< "$out" \
  && grep -q "kept/ area (from 'vera clean --keep') goes with it" <<< "$out" \
  && grep -q "'vera sync' refuses" <<< "$out" && grep -q "'vera create --vault' is run again" <<< "$out" \
  && grep -q "container state is unaffected" <<< "$out" \
  && pass "vault listing shows the four warnings" || fail "vault warnings"$'\n'"$out"
grep -q "plain pair reset: /home/u/proj <-> //peer//home/peer/proj" <<< "$out" \
  && pass "vault listing names each plain pair from the archive headers" \
  || fail "vault pairs"$'\n'"$out"
[ "$(grep -n "goes with it" <<< "$out" | head -1 | cut -d: -f1)" -lt \
  "$(grep -n "Aborted" <<< "$out" | cut -d: -f1)" ] 2>/dev/null \
  && pass "vault warnings precede the confirmation" || fail "vault warnings after confirmation"

# Deleting the vault alone: its file, mount dir (with kept/) and symlink
# go; other mounted containers stay mounted; step 3 does not run.
setup; mkdir -p "$H/mount/vera-state/kept/20261210-000000"
out=$(run_delete $'vera-state\n' "$MNT" "" vera-state); rc=$?
[ "$rc" -eq 0 ] && [ ! -e "$H/volume/vera-state" ] && [ ! -e "$H/mount/vera-state" ] \
  && [ ! -L "$H/vera-state" ] \
  && pass "vault deleted: container file, mount dir and symlink gone" \
  || fail "vault delete rc=$rc"$'\n'"$out"
[ "$(cat "$H/.mocklog")" = "DISMOUNT $H/mount/vera-state" ] \
  && [ -d "$H/mount/alpha/alpha" ] && [ -L "$H/alpha" ] && [ -d "$H/mount/beta/beta" ] \
  && pass "only the vault dismounted; alpha and beta still mounted" \
  || fail "other containers touched: $(cat "$H/.mocklog")"
grep -q "state vault: its state dir went with the container" <<< "$out" \
  && ! grep -q "vault archives for 'vera-state'" <<< "$out" \
  && grep -q "vera-state: deleted" <<< "$out" \
  && pass "vault: no step 3 of its own; summary says deleted" || fail "vault step 3"$'\n'"$out"

# Order: vera-state is processed last whatever its position, and is still
# deleted when an earlier name failed.
setup
out=$(run_delete $'alpha vera-state beta\n' "$MNT" "" alpha vera-state beta); rc=$?
order=$(sed "s|^DISMOUNT $H/mount/||" "$H/.mocklog" | tr '\n' ' ')
[ "$rc" -eq 0 ] && [ "$order" = "alpha beta vera-state " ] \
  && pass "alpha vera-state beta: vault processed last ($order)" \
  || fail "order '$order' rc=$rc"$'\n'"$out"
[ "$(grep -n "^  vera-state$" <<< "$out" | cut -d: -f1)" -gt \
  "$(grep -n "^  beta$" <<< "$out" | cut -d: -f1)" ] 2>/dev/null \
  && pass "vault listed last" || fail "vault not listed last"$'\n'"$out"
setup
out=$(run_delete $'vera-state alpha beta\n' "$MNT" "mount/alpha" vera-state alpha beta); rc=$?
[ "$rc" -eq 1 ] && [ -e "$H/volume/alpha" ] && [ ! -e "$H/volume/beta.hc" ] \
  && [ ! -e "$H/volume/vera-state" ] && [ ! -L "$H/vera-state" ] \
  && grep -q "alpha: failed" <<< "$out" && grep -q "vera-state: deleted" <<< "$out" \
  && pass "earlier failure: vault still deleted, rc 1" || fail "vault after failure rc=$rc"$'\n'"$out"

# Vault named alongside a container while unmounted: the container's vault
# archives are said to go with the vault, not left for vera clean.
setup; rm -rf "$H/mount/vera-state/vera-state" "$H/mount/vera-state/.unison"  # as unmounted
out=$(run_delete $'alpha vera-state\n' "alpha beta" "" vera-state alpha); rc=$?
[ "$rc" -eq 0 ] && [ ! -e "$H/volume/vera-state" ] && [ ! -e "$H/mount/vera-state" ] \
  && grep -q "they go with it when it is deleted last" <<< "$out" \
  && grep -q "plain pairs: not read (vault not mounted" <<< "$out" \
  && pass "unmounted vault deleted with its mount dir; contents reported not read" \
  || fail "unmounted vault rc=$rc"$'\n'"$out"

# --dry-run on the vault: warnings shown, nothing changes.
setup; before=$(snapshot)
out=$(run_delete "" "$MNT" "" --dry-run vera-state); rc=$?
[ "$rc" -eq 0 ] && [ "$(snapshot)" = "$before" ] && grep -q "THIS IS THE STATE VAULT" <<< "$out" \
  && pass "vault --dry-run warns and changes nothing" || fail "vault dry run rc=$rc"$'\n'"$out"

if [ "$FAILED" -ne 0 ]; then
  echo "test_delete: FAILED"
  exit 1
fi
echo "Test passed: vera delete."
