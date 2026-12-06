#!/usr/bin/env bash
# Test script for `vera clean`'s stray unison state class and --retire <path>
# (--retire-dir folded into --retire in v3.1.0).
#
# Scratch, canonicalized $HOME with a pre-vera ~/home/.unison (8-hex
# archives, a lock, a bak-arch/ dir), a deep unison.log, the in-use
# ~/.unison and a ~/Library decoy; PATH-injected pgrep / veracrypt. Never
# touches the real ~/.unison, real containers or any host.
#
# COVERS: clean.residue

set -u

# `make test` runs each test with `sh`; this test uses process substitution.
if shopt -qo posix 2>/dev/null || [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi

usage() {
  cat <<EOF
Usage: $0 [-h|--help]
  Unit test for vera clean's stray class and --retire <path>:
  listed but never deleted by default; --retire deletes exactly a
  listed path; unlisted paths, paths outside \$HOME and a listed path mixed
  with an unlisted item are refused with nothing changed; --keep moves into
  the vault; --dry-run changes nothing.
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

TEST_DIR=$(mktemp -d /tmp/vu110_clean.XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
BIN="$TEST_DIR/bin"
U="$H/.unison"
OLD="$H/home/.unison"
DEEPLOG="$H/deep/projects/a/b/unison.log"
DECOY="$H/Library/Mobile Documents/x/.unison"
OUTSIDE="$TEST_DIR/outside/.unison"
VC_LIST="$TEST_DIR/vc_list"

write_ar() {  # <file> <own root> <other root>
  printf 'Unison archive format 22\nArchive for root //oldhost/%s synchronizing roots //oldpeer/%s, //oldhost/%s\n\001\002' \
    "$2" "$3" "$2" > "$1"
}

build_fixture() {
  rm -rf "$H" "$TEST_DIR/outside"
  mkdir -p "$U" "$H/plain" "$OLD/bak-arch" "$(dirname "$DEEPLOG")" "$DECOY" \
           "$OUTSIDE" "$H/arbitrary" "$BIN"
  # in use: a live archive whose root exists
  write_ar "$U/ar0123456789abcdef0123456789abcdef" "$H/plain" "/Users/test/plain"
  echo "root = x" > "$U/default.prf"
  # stray: pre-vera state, 8-hex names
  write_ar "$OLD/ar1a2b3c4d" "/home/peer/home" "/home/peer/home"
  : > "$OLD/lk0badf00d"
  echo fp > "$OLD/fp1a2b3c4d"
  write_ar "$OLD/bak-arch/arcafebabe" "/home/peer/old" "/home/peer/old"
  touch -t 202103040000 "$OLD"/ar* "$OLD"/fp* "$OLD/lk0badf00d" "$OLD/bak-arch/arcafebabe"
  echo log > "$DEEPLOG"
  # never listed: ~/Library is pruned; outside $HOME is never walked
  write_ar "$DECOY/arfeedface" "/x" "/x"
  write_ar "$OUTSIDE/ardeadbeef" "/x" "/x"
  : > "$VC_LIST"

  cat > "$BIN/pgrep" <<'MOCK'
#!/usr/bin/env bash
[ -n "${MOCK_UNISON_RUNNING:-}" ] && exit 0
exit 1
MOCK
  cat > "$BIN/veracrypt" <<MOCK
#!/usr/bin/env bash
cat "$VC_LIST"
MOCK
  chmod +x "$BIN/pgrep" "$BIN/veracrypt"
}

mount_vault() {
  mkdir -p "$H/mount/vera-state/vera-state" "$H/volume"
  : > "$H/volume/vera-state"
  ln -s "$H/mount/vera-state/vera-state" "$H/vera-state"
  echo "1: $H/volume/vera-state /dev/disk8 $H/mount/vera-state" > "$VC_LIST"
}

run_clean() {
  PATH="$BIN:$PATH" HOME="$H" env -u UNISON "$PROJECT_ROOT/bin/clean_state.sh" "$@" 2>&1
}
snapshot() { (cd "$H" && find . \( -type f -o -type d \) -print | LC_ALL=C sort); }
section() {  # <output> <heading prefix>: lines of that section up to a blank line
  awk -v h="$2" 'index($0, h) == 1 {on=1; next} on && /^$/ {on=0} on' <<< "$1"
}

#############################################################################
echo "1. --help names the class and the flag"
out=$(./bin/vera clean --help 2>&1); rc=$?
[ "$rc" -eq 0 ] && grep -q -- "--retire <path>" <<< "$out" && grep -q "stray " <<< "$out" \
  && grep -qF "[--retire <item>...]" <<< "$out" && ! grep -qF -- "--retire-dir" <<< "$out" \
  && pass "--help names the stray class and --retire <path>" || fail "--help: $out"

#############################################################################
echo "2. default runs list stray state with facts and never delete it"
build_fixture
before=$(snapshot)
out=$(run_clean --dry-run); rc=$?
[ "$rc" -eq 0 ] || fail "--dry-run exited $rc"
[ "$(snapshot)" = "$before" ] || fail "--dry-run changed files"
st=$(section "$out" "Stray unison state (report-only;")
grep -qF "dir  $OLD" <<< "$st" || fail "stray: $OLD not listed: $out"
grep -qF "log  $DEEPLOG" <<< "$st" && grep -q "KB, last written" <<< "$st" || fail "stray: deep log not listed with facts"
grep -q "5 entries, .* KB, newest 2021-03-04, 4 unison state file(s)" <<< "$st" \
  || fail "stray: facts line wrong: $st"
grep -qF "archive /home/peer/home <-> //oldpeer//home/peer/home" <<< "$st" \
  && grep -qF "archive /home/peer/old <-> //oldpeer//home/peer/old" <<< "$st" \
  || fail "stray: archive roots missing: $st"
grep -qF "$DECOY" <<< "$out" && fail "stray: ~/Library decoy listed"
grep -qF "$OUTSIDE" <<< "$out" && fail "stray: path outside \$HOME listed"
grep -qF "$U" <<< "$st" && fail "stray: in-use dir listed"
grep -qF "$OLD" <<< "$(section "$out" "Dead")" && fail "stray dir in the dead set"
[ "$FAILED" -eq 0 ] && pass "stray state listed with facts, outside the dead set"
out=$(run_clean --yes); rc=$?
[ "$rc" -eq 0 ] || fail "--yes exited $rc: $out"
[ -d "$OLD" ] && [ -f "$DEEPLOG" ] && pass "default --yes leaves stray state in place" \
  || fail "default --yes deleted stray state"

#############################################################################
echo "3. --retire on an unlisted path is refused, nothing changes"
build_fixture
before=$(snapshot)
for p in "$U" "$H/arbitrary" "$OUTSIDE" "$DECOY" "$TEST_DIR/nonexistent"; do
  out=$(run_clean --retire "$p" --yes); rc=$?
  [ "$rc" -eq 1 ] || fail "--retire $p exited $rc (want 1): $out"
done
out=$(run_clean --retire "$OLD" --retire "$H/arbitrary" --yes); rc=$?
[ "$rc" -eq 1 ] || fail "--retire listed+unlisted exited $rc (want 1)"
# An archive inside a stray dir is not itself a listed item: only the dir is.
out=$(run_clean --retire "$OLD" --retire 1a2b3c4d --yes); rc=$?
[ "$rc" -eq 1 ] && grep -q "not listed as retirable" <<< "$out" || fail "--retire path + unlisted hash: rc=$rc $out"
out=$(run_clean --retire-dir "$OLD" --yes); rc=$?
[ "$rc" -eq 1 ] && grep -qF -- "--retire-dir was removed" <<< "$out" || fail "--retire-dir: rc=$rc $out"
out=$(run_clean --retire); rc=$?
[ "$rc" -eq 1 ] || fail "--retire with no item exited $rc"
[ "$(snapshot)" = "$before" ] && pass "every refusal changed nothing" || fail "a refusal changed files"

#############################################################################
echo "4. --retire <path> --dry-run and a declined prompt change nothing"
out=$(run_clean --retire "$OLD" --dry-run); rc=$?
[ "$rc" -eq 0 ] && grep -q "Dry run: 1 item(s) would be deleted" <<< "$out" \
  || fail "--retire --dry-run: rc=$rc $out"
grep -qF "stray unison dir $OLD" <<< "$(section "$out" "Retire (delete):")" \
  || fail "--retire did not show the path: $out"
out=$(run_clean --retire "$OLD" < /dev/null); rc=$?
[ "$rc" -eq 0 ] && grep -q "Nothing deleted" <<< "$out" || fail "declined: rc=$rc $out"
out=$(MOCK_UNISON_RUNNING=1 run_clean --retire "$OLD" --yes); rc=$?
[ "$rc" -eq 1 ] || fail "unison running: exited $rc (want 1)"
[ "$(snapshot)" = "$before" ] && pass "dry run, decline and running unison changed nothing" \
  || fail "dry run / decline / running unison changed files"

#############################################################################
echo "5. --retire deletes exactly the named listed paths"
# A non-canonical spelling of a listed path is accepted (resolved).
out=$(run_clean --retire "$H/deep/../home/.unison" --yes); rc=$?
[ "$rc" -eq 0 ] || fail "--retire exited $rc: $out"
expect=$(grep -v -e '^\./home/\.unison' <<< "$before")
[ "$(snapshot)" = "$expect" ] && pass "--retire removed $OLD and nothing else" \
  || fail "--retire: $(diff <(echo "$expect") <(snapshot))"
out=$(run_clean --retire "$DEEPLOG" --yes); rc=$?
[ "$rc" -eq 0 ] && [ ! -e "$DEEPLOG" ] && [ -d "$(dirname "$DEEPLOG")" ] \
  && pass "--retire removed the stray log only" || fail "--retire log: rc=$rc $out"
out=$(run_clean --dry-run)
grep -q "^  none" <<< "$(section "$out" "Stray unison state")" \
  && pass "stray section reads none afterwards" || fail "stray none: $out"

#############################################################################
echo "6. --keep moves a retired stray dir into the vault"
build_fixture
mount_vault
out=$(run_clean --retire "$OLD" --keep --yes); rc=$?
[ "$rc" -eq 0 ] || fail "--keep exited $rc: $out"
kept=$(find "$H/mount/vera-state/kept" -type d -path "*$OLD" 2>/dev/null | head -1)
if [ ! -e "$OLD" ] && [ -n "$kept" ] && [ -f "$kept/ar1a2b3c4d" ] \
   && [ -f "$kept/bak-arch/arcafebabe" ] && [ -f "$DEEPLOG" ]; then
  pass "--keep moved $OLD into the vault, nothing else"
else
  fail "--keep: kept='$kept' $out"
fi

if [ "$FAILED" -ne 0 ]; then
  exit 1
fi
echo "Test passed: vera clean reports stray unison state and retires only named, listed paths."
