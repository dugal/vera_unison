#!/usr/bin/env bash
# Test script for `vera delete -i`.
#
# COVERS: delete.containers
#
# Same harness as test/test_delete.sh: bin/delete_veracrypt.sh under a
# PATH-injected veracrypt/sudo mock and a canonical scratch $HOME. The mock
# lists the containers named in $MOUNTED as mounted at $HOME/mount/<name>;
# its dismount empties that mount point unless the path contains $FAIL_ON,
# in which case it fails. Nothing here needs sudo or a real veracrypt.
#
# -i offers each name with its own listing and typed-name prompt; anything
# but the exact name skips it, and a skip is not a failure. With no
# names every container in ~/volume/ is offered except vera-state.

set -u

usage() {
  cat <<USAGE
Usage: $0 [-h|--help]
  Unit test for vera delete -i: the no-names walk (vault excluded),
  per-name typed prompt, skip vs delete, exit codes, validation before any
  prompt, and --dry-run.
  Example: $0
USAGE
}
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1

FAILED=0
fail() { echo "Test failed: $*"; FAILED=1; }
pass() { echo "  ok: $*"; }

TEST_DIR=$(mktemp -d /tmp/vu142_test.XXXX)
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

# The names offered, in order: the header line of each per-name listing.
# (read -p prints its prompt only to a terminal, so the prompt text itself
# never reaches the captured output.)
offered() { grep -E '^  [A-Za-z0-9._-]+$' <<< "$1" | sed 's/^  //' | tr '\n' ' '; }

# --- help -----------------------------------------------------------------

out=$("$PROJECT_ROOT/bin/vera" delete --help 2>&1); rc=$?
[ "$rc" -eq 0 ] && grep -q -- "-i " <<< "$out" && grep -q "vera delete -i" <<< "$out" \
  && pass "help documents -i with an example" || fail "help rc=$rc"$'\n'"$out"

# --- no names: every container except vera-state, all skipped -------------

setup; before=$(snapshot)
out=$(run_delete $'\n\n\n\n' "$MNT" "" -i); rc=$?
[ "$(offered "$out")" = "alpha beta gamma " ] \
  && pass "-i with no names offers alpha beta gamma, not vera-state" \
  || fail "-i offered: '$(offered "$out")'"$'\n'"$out"
[ "$rc" -eq 0 ] && pass "all skipped -> rc 0" || fail "all skipped rc=$rc"$'\n'"$out"
[ "$(snapshot)" = "$before" ] && [ ! -e "$H/.mocklog" ] \
  && pass "all skipped -> nothing changed" || fail "all skipped changed something"
for n in alpha beta gamma; do
  grep -q "  $n: skipped" <<< "$out" || fail "summary lacks '$n: skipped'"$'\n'"$out"
done
grep -q "At least one container name" <<< "$out" && fail "-i with no names demanded a name"
grep -q "Type every name" <<< "$out" && fail "-i used the combined prompt"

# EOF on stdin skips too (no input at all).
setup
out=$(run_delete "" "$MNT" "" -i); rc=$?
[ "$rc" -eq 0 ] && [ -e "$H/volume/alpha" ] && grep -q "gamma: skipped" <<< "$out" \
  && pass "-i with closed stdin skips every name, rc 0" || fail "closed stdin rc=$rc"$'\n'"$out"

# --- vera-state only when named: offered with the vault warnings ---------

setup; before=$(snapshot)
out=$(run_delete $'\n' "$MNT" "" -i vera-state); rc=$?
[ "$rc" -eq 0 ] && [ "$(offered "$out")" = "vera-state " ] && [ "$(snapshot)" = "$before" ] \
  && pass "-i vera-state offers the vault; Enter skips it, nothing changed" \
  || fail "-i vera-state not offered"$'\n'"$out"
grep -q "THIS IS THE STATE VAULT" <<< "$out" && grep -q "plain (-d) side's unison state" <<< "$out" \
  && pass "-i vera-state shows the vault warnings in its listing" \
  || fail "-i vera-state: no vault warnings"$'\n'"$out"

# --- mixed run: exact name deletes, Enter and wrong text skip --------------

setup
out=$(run_delete $'alpha\n\nGAMMA\n' "$MNT" "" -i alpha beta gamma); rc=$?
[ "$rc" -eq 0 ] && pass "mixed run -> rc 0" || fail "mixed run rc=$rc"$'\n'"$out"
[ "$(offered "$out")" = "alpha beta gamma " ] && pass "named containers offered in order given" \
  || fail "offered: '$(offered "$out")'"
[ ! -e "$H/volume/alpha" ] && [ ! -d "$H/mount/alpha" ] && [ ! -L "$H/alpha" ] \
  && pass "exact name deleted alpha" || fail "alpha not deleted"$'\n'"$out"
[ -e "$H/volume/beta.hc" ] && [ -L "$H/beta" ] && [ -d "$H/mount/beta/beta" ] \
  && pass "Enter skipped beta, untouched" || fail "beta touched"
[ -e "$H/volume/gamma" ] && [ -L "$H/gamma" ] \
  && pass "wrong text (GAMMA) skipped gamma, untouched" || fail "gamma touched"
[ "$(grep -c DISMOUNT "$H/.mocklog")" -eq 1 ] && grep -q "mount/alpha$" "$H/.mocklog" \
  && pass "only alpha dismounted" || fail "dismounts: $(cat "$H/.mocklog")"
grep -q "  alpha: deleted" <<< "$out" && grep -q "  beta: skipped" <<< "$out" \
  && grep -q "  gamma: skipped" <<< "$out" \
  && pass "summary shows deleted and skipped" || fail "summary"$'\n'"$out"
[ "$(grep -c "will permanently delete" <<< "$out")" -eq 3 ] \
  && grep -q "peer still holds: //peer//home/peer/mount/alpha/alpha" <<< "$out" \
  && pass "each name gets its own listing (with peer report)" || fail "per-name listings"$'\n'"$out"
[ ! -e "$H/mount/vera-state/.unison/arC1" ] \
  && pass "deleted name's vault archive removed" || fail "arC1 left"

# Wrong-but-close text: a name plus extra text, or a name with trailing word.
setup
out=$(run_delete $'alpha beta\n' "$MNT" "" -i alpha); rc=$?
[ "$rc" -eq 0 ] && [ -e "$H/volume/alpha" ] && grep -q "alpha: skipped" <<< "$out" \
  && pass "extra text after the name skips" || fail "extra text rc=$rc"$'\n'"$out"

# --- failed deletion during -i still exits 1 ------------------------------

setup
out=$(run_delete $'alpha\nbeta\n\n' "$MNT" "mount/beta" -i alpha beta gamma); rc=$?
[ "$rc" -eq 1 ] && pass "refused dismount under -i -> rc 1" || fail "-i failure rc=$rc"$'\n'"$out"
grep -q "  alpha: deleted" <<< "$out" && grep -q "  beta: failed" <<< "$out" \
  && grep -q "  gamma: skipped" <<< "$out" \
  && pass "summary: deleted, failed, skipped" || fail "summary"$'\n'"$out"
[ -e "$H/volume/beta.hc" ] && [ -L "$H/beta" ] \
  && pass "failed name left intact" || fail "beta partly removed"

# --- unknown name with -i: error before any prompt ------------------------

setup; before=$(snapshot)
out=$(run_delete $'alpha\nnosuch\n' "$MNT" "" -i alpha nosuch); rc=$?
[ "$rc" -ne 0 ] && grep -q "No container file for 'nosuch'" <<< "$out" \
  && pass "-i unknown name -> error, rc=$rc" || fail "-i unknown name rc=$rc"$'\n'"$out"
grep -q "will permanently delete" <<< "$out" && fail "-i unknown name still listed/prompted"
[ "$(snapshot)" = "$before" ] && [ ! -e "$H/.mocklog" ] \
  && pass "-i unknown name -> nothing changed" || fail "-i unknown name changed the tree"

# --- -i --dry-run: listings, no prompt, no change -------------------------

setup; before=$(snapshot)
out=$(run_delete $'alpha\nbeta\ngamma\n' "$MNT" "" -i --dry-run); rc=$?
[ "$rc" -eq 0 ] && [ "$(snapshot)" = "$before" ] && [ ! -e "$H/.mocklog" ] \
  && pass "-i --dry-run rc 0, nothing changed" || fail "-i --dry-run rc=$rc"$'\n'"$out"
grep -q "alpha: would be deleted (dry run)" <<< "$out" \
  && grep -q "gamma: would be deleted (dry run)" <<< "$out" \
  && ! grep -q "vera-state" <<< "$(grep 'would be deleted' <<< "$out")" \
  && pass "-i --dry-run reports each non-vault container" || fail "-i --dry-run summary"$'\n'"$out"

# --- the prompt on a terminal (read -p prints only to a tty) ----------------

if command -v script >/dev/null 2>&1; then
  setup
  # Input only to end the run: a pty discards text typed before the read
  # starts, so deletion by typed name is asserted by the piped runs above.
  out=$(printf '\n' | PATH="$BIN:$PATH" HOME="$H" MOUNTED="$MNT" FAIL_ON="" \
    script -q /dev/null "$PROJECT_ROOT/bin/delete_veracrypt.sh" -i gamma 2>&1 | tr -d '\r')
  grep -q "Type 'gamma' to delete it (Enter skips):" <<< "$out" && [ -e "$H/volume/gamma" ] \
    && pass "on a tty: per-name prompt shown; no input skips" || fail "tty prompt"$'\n'"$out"
fi

# Local pair through -i: same listing as without -i.
setup
rm -f "$H/mount/beta/.unison"/ar*
write_archive "$H/mount/beta/.unison/arL1" thishost "$H/mount/beta/beta" \
  thishost /Volumes/ssd/beta
write_archive "$H/mount/beta/.unison/arL2" thishost /Volumes/ssd/beta \
  thishost "$H/mount/beta/beta"
out=$(run_delete $'\n' "$MNT" "" -i beta); rc=$?
[ "$(grep -c "peer //thishost//Volumes/ssd/beta: its state was in this container too; removed with it" <<< "$out")" -eq 1 ] \
  && ! grep -q "//thishost/$H/mount/beta/beta\|still holds" <<< "$out" \
  && pass "-i local pair: one removed-with-it line, no self line" \
  || fail "-i local pair listing"$'\n'"$out"

# --- empty ~/volume -------------------------------------------------------

setup
rm -f "$H/volume/alpha" "$H/volume/beta.hc" "$H/volume/gamma"
out=$(run_delete "" "$MNT" "" -i); rc=$?
[ "$rc" -eq 0 ] && grep -q "No containers in" <<< "$out" \
  && pass "-i with only the vault in ~/volume offers nothing, rc 0" || fail "empty rc=$rc"$'\n'"$out"

if [ "$FAILED" -ne 0 ]; then
  echo "test_delete_interactive: FAILED"
  exit 1
fi
echo "Test passed: vera delete -i."
