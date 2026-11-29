#!/usr/bin/env bash
# Test script for `vera diag sync` on a node with no sync records.
#
# COVERS: diag.sync-subcommand
#
# A node that only responds to syncs never writes ~/.vera-sync/last-sync.*,
# because only the initiator records a sync. Placement does not depend on
# that record, so diag must still report placement, the resolved unison dir
# and the archives, and skip only the comparisons against the record. Before
# the fix it returned at "no cached tuple" and a responder got nothing.
#
# Runs against a synthetic $HOME with a PATH-injected veracrypt mock. No
# sudo, no network, no real containers.

set -u

usage() {
  cat <<EOF
Usage: $0 [-h|--help]
  Unit test for vera diag sync on a node with no cached tuples.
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

TEST_DIR=$(mktemp -d /tmp/vu096_test.XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
BIN="$TEST_DIR/bin"
mkdir -p "$H/.unison" "$BIN"   # no ~/.vera-sync at all: a pure responder

# Containers as `vera mount` leaves them: symlink + an (empty) state dir.
for n in migrated unmigrated fresh; do
  mkdir -p "$H/mount/$n/$n" "$H/mount/$n/.unison"
  ln -s "$H/mount/$n/$n" "$H/$n"
done

# Header layout as measured from real archives (see test_state_relocation.sh).
write_ar() {  # <file> <own root> <other root>
  printf 'Unison archive format 23\nArchive for root //thishost/%s synchronizing roots //peer/%s, //thishost/%s\n\001\002\003' \
    "$2" "$3" "$2" > "$1"
}
root_of() { (cd -P "$H/$1" && pwd -P); }

# migrated: its archive lives in the container's state dir.
write_ar "$H/mount/migrated/.unison/arMIGRATED" "$(root_of migrated)" "/Users/test/migrated"
# unmigrated: its archive is still in the default unison dir.
write_ar "$H/.unison/arUNMIGRATED" "$(root_of unmigrated)" "/Users/test/unmigrated"
# fresh: no archive anywhere.

cat > "$BIN/veracrypt" <<MOCK
#!/usr/bin/env bash
case "\$*" in
  *"--text --list"*)
    echo "1 /Users/test/volume/migrated 1G $H/mount/migrated"
    echo "2 /Users/test/volume/unmigrated 1G $H/mount/unmigrated"
    echo "3 /Users/test/volume/fresh 1G $H/mount/fresh"
    ;;
esac
MOCK
chmod +x "$BIN/veracrypt"

run_diag() {
  PATH="$BIN:$PATH" HOME="$H" UNISON="$H/.unison" \
    "$PROJECT_ROOT/bin/vera_diag.sh" sync "$@" 2>&1 </dev/null
}
block() {  # <output> <container>: that container's section
  awk -v h="== $2 ==" '$0 == h {on=1; print; next} /^== / {on=0} on' <<< "$1"
}
local_section() { sed -n '/^Local archives:/,/^$/p' <<< "$1"; }

# 1. The no-record note no longer claims the container never synced, and the
#    report continues past it.
out=$(run_diag migrated); rc=$?
if [ "$rc" -eq 0 ] \
   && grep -qF "no cached tuple on this node -- normal on a node that only responds" <<< "$out" \
   && ! grep -qF "has not yet been synced" <<< "$out" \
   && grep -qF "Local archives:" <<< "$out" \
   && grep -qF "Findings:" <<< "$out"; then
  pass "no record: reworded note, and the report goes on to placement and findings"
else
  fail "no-record report stopped early or kept the old wording (rc=$rc)"; echo "$out"
fi

# 2. A responder's migrated container reports relocated, lists its archive,
#    and raises no cache-comparison finding.
if grep -qE "placement +relocated" <<< "$(local_section "$out")" \
   && grep -qF "unison-dir" <<< "$out" \
   && grep -qF "$H/migrated/../.unison" <<< "$out" \
   && grep -qF "arMIGRATED" <<< "$out" \
   && ! grep -qF "log gap" <<< "$out" \
   && grep -qF "(none -- no sync record on this node to compare against)" <<< "$out"; then
  pass "responder, migrated: relocated, archive listed, no cache findings"
else
  fail "responder migrated container misreported"; echo "$out"
fi

# 3. A responder's un-migrated container reports not migrated with the
#    migrate-state finding (decided from the archive header, not a record).
out=$(run_diag unmigrated)
if grep -qF "legacy (plaintext unison directory) -- not migrated; run 'vera migrate-state'" <<< "$(local_section "$out")" \
   && grep -qF -- "- not migrated on this node" <<< "$out" \
   && grep -qF "arUNMIGRATED" <<< "$out" \
   && ! grep -qF "log gap" <<< "$out" \
   && ! grep -qF "never synced" <<< "$out"; then
  pass "responder, un-migrated: not migrated, with the migrate-state finding"
else
  fail "responder un-migrated container misreported"; echo "$out"
fi

# 4. No archive anywhere and no record: placement is still reported and the
#    container is named as never synced on this node.
out=$(run_diag fresh)
if grep -qE "placement +" <<< "$(local_section "$out")" \
   && grep -qF -- "- never synced on this node" <<< "$out"; then
  pass "never synced: placement reported, and named as never synced"
else
  fail "never-synced container misreported"; echo "$out"
fi

# 5. Bare `vera diag sync` on a responder covers every mounted container,
#    each with a placement line -- the Stage C check as an operator runs it.
out=$(run_diag)
all_ok=true
for n in migrated unmigrated fresh; do
  grep -qE "placement +" <<< "$(block "$out" "$n")" || all_ok=false
done
if [ "$all_ok" = true ]; then
  pass "bare diag sync: a placement line for every mounted container"
else
  fail "bare diag sync left a container without placement"; echo "$out"
fi

# 6. With a record present the cache comparisons still run (regression).
mkdir -p "$H/.vera-sync"
printf 'canonical_local_root=%s\nlocal_archive_hash=\n' "$H/unmigrated" \
  > "$H/.vera-sync/last-sync.unmigrated"
out=$(run_diag unmigrated)
if grep -qF "canonical_local_root" <<< "$out" \
   && grep -qF "log gap" <<< "$out" \
   && ! grep -qF "no cached tuple" <<< "$out"; then
  pass "record present: tuple printed and cache comparisons still run"
else
  fail "record-present path regressed"; echo "$out"
fi

if [ "$FAILED" -eq 0 ]; then
  echo "Test passed: vera diag sync reports placement without a sync record."
  exit 0
fi
echo "Test FAILED"
exit 1
