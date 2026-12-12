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
mkdir -p "$H/.unison" "$BIN"   # no sync record anywhere: a pure responder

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
# nostate: mounted, but with no state directory at all (refused).
mkdir -p "$H/mount/nostate/nostate"
ln -s "$H/mount/nostate/nostate" "$H/nostate"

cat > "$BIN/veracrypt" <<MOCK
#!/usr/bin/env bash
case "\$*" in
  *"--text --list"*)
    echo "1 /Users/test/volume/migrated 1G $H/mount/migrated"
    echo "2 /Users/test/volume/unmigrated 1G $H/mount/unmigrated"
    echo "3 /Users/test/volume/fresh 1G $H/mount/fresh"
    echo "4 /Users/test/volume/nostate 1G $H/mount/nostate"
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
   && grep -qF "Sync record: none on this node -- normal on a node that only responds" <<< "$out" \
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

# 3. A responder's un-migrated container reports its plaintext state with the
#    'vera clean' finding (decided from the archive header, not a record).
out=$(run_diag unmigrated)
if grep -qF "legacy (plaintext unison directory) -- its state is still in plaintext; vera sync refuses this container until 'vera clean' removes that state (the next sync starts fresh)" <<< "$(local_section "$out")" \
   && grep -qF -- "- plaintext state on this node" <<< "$out" \
   && grep -qF "Run 'vera clean' here; the next sync starts fresh." <<< "$out" \
   && grep -qF "arUNMIGRATED" <<< "$out" \
   && ! grep -qF "log gap" <<< "$out" \
   && ! grep -qF "never synced" <<< "$out"; then
  pass "responder, un-migrated: plaintext state, with the 'vera clean' finding"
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
#    The record lives beside the side's unison state, one per target;
#    a pre-v3.0.0 ~/.vera-sync record is not read at all.
mkdir -p "$H/.vera-sync"
printf 'canonical_local_root=%s\nlocal_archive_hash=LEGACY\n' "$H/migrated" \
  > "$H/.vera-sync/last-sync.migrated"
out=$(run_diag migrated)
if grep -qF "Sync record: none on this node" <<< "$out" && ! grep -qF "LEGACY" <<< "$out"; then
  pass "a legacy ~/.vera-sync record is ignored"
else
  fail "legacy ~/.vera-sync record was read"; echo "$out"
fi
rdir="$H/mount/migrated/.unison/vera-last-sync"
mkdir -p "$rdir"
key() { bash -c "source '$PROJECT_ROOT/lib/common.sh'; sync_record_key \"\$1\"" _ "$1"; }
older="ssh://old.example:22/migrated"; newer="/Volumes/SSD/migrated"
printf 'canonical_local_root=%s\ncanonical_remote_spec=%s\nlocal_archive_hash=\nlast_success_timestamp=2026-11-01T00:00:00Z\n' \
  "$H/migrated" "$older" > "$rdir/migrated.$(key "$older")"
printf 'canonical_local_root=%s\ncanonical_remote_spec=%s\nlocal_archive_hash=\nlast_success_timestamp=2026-12-01T00:00:00Z\n' \
  "$H/migrated" "$newer" > "$rdir/migrated.$(key "$newer")"
out=$(run_diag migrated)
if grep -qF "Sync record ($H/migrated/../.unison/vera-last-sync/migrated.$(key "$newer")):" <<< "$out" \
   && grep -qF "log gap" <<< "$out" \
   && grep -A1 -F "Other sync targets recorded for 'migrated':" <<< "$out" | grep -qF "$older" \
   && ! grep -qF "Sync record: none" <<< "$out"; then
  pass "record present: newest target compared, cache comparisons run, other targets listed"
else
  fail "record-present path regressed"; echo "$out"
fi
out=$(run_diag --all)
if grep -qF "== migrated ==" <<< "$out" && ! grep -qF "== unmigrated ==" <<< "$out"; then
  pass "--all iterates names with a record in a mounted container"
else
  fail "--all did not discover in-container records"; echo "$out"
fi
rm -rf "$rdir" "$H/.vera-sync"

# 7. Placement follows the root kind, as vera sync decides it. A `-d`
#    symlink into a plain tree (cloud) and a symlink to a container that is
#    not mounted here (gone) are not container sides: no plaintext-state
#    finding for a container.
mkdir -p "$TEST_DIR/cloudstore/cloud"
ln -s "$TEST_DIR/cloudstore/cloud" "$H/cloud"
ln -s "$H/mount/gone/gone" "$H/gone"
for n in cloud gone; do
  out=$(run_diag "$n")
  if grep -qF "does not resolve into a mounted container here" <<< "$(local_section "$out")" \
     && ! grep -qF "plaintext state on this node" <<< "$out"; then
    pass "symlink not into a mount ($n): plaintext placement, no container finding"
  else
    fail "symlink not into a mount ($n) misreported"; echo "$out"
  fi
done

# 8. The peer's placement follows the PEER's root kind. Here the
#    local side is a migrated container and the peer's root is a plain
#    directory: no "plaintext state on peer" finding, no state probe.
SSH_LOG="$TEST_DIR/ssh.log"
cat > "$BIN/ssh" <<MOCK
#!/usr/bin/env bash
cmd=""; for cmd; do :; done
printf '%s\n' "--- \$cmd" >> "$SSH_LOG"
case "\$cmd" in
  *"vk=other"*) echo "\${MOCK_KIND:-dir} \${MOCK_VAULT:-none} 1 0 \${MOCK_VLM:-0}"; exit 0 ;;
  *"ex=1; sc="*) echo "\${MOCK_SSH_REPLY:-1 0 4}"; exit 0 ;;
  *"if [ -n"*) echo "/home/peer/.unison"; exit 0 ;;
  *"path="*"'vera-state/../.unison'"*) echo "/home/peer/mount/vera-state/.unison"; exit 0 ;;
  *) exit 0 ;;
esac
MOCK
chmod +x "$BIN/ssh"
: > "$SSH_LOG"
out=$(MOCK_KIND=dir run_diag -r peer migrated)
if grep -qF "plain directory on peer, not a container" <<< "$out" \
   && ! grep -qF "plaintext state on peer" <<< "$out" \
   && ! grep -qF "ex=1; sc=" "$SSH_LOG"; then
  pass "peer root is a plain directory: reported as such, not as a container peer"
else
  fail "plain-directory peer misreported"; echo "$out"
fi
# A plain peer with a mounted state vault reports the vault, and one
# whose legacy dir still names its root reports its plaintext state.
out=$(MOCK_KIND=dir MOCK_VAULT=link run_diag -r peer migrated)
if grep -qF "vault (plain directory on peer; state in its state vault)" <<< "$out"; then
  pass "plain peer with a mounted vault: reported as vault"
else
  fail "plain peer with a vault misreported"; echo "$out"
fi
out=$(MOCK_KIND=dir MOCK_VAULT=link MOCK_VLM=1 run_diag -r peer migrated)
if grep -qF "plain directory's state on peer is still in plaintext; vera sync refuses this pair until 'vera clean' runs on peer (the next sync starts fresh)" <<< "$out"; then
  pass "plain peer with a vault and a legacy archive: reported as plaintext state, naming 'vera clean'"
else
  fail "plain peer lagging misreported"; echo "$out"
fi
# ...and a `-d` plain side here with a container peer is still probed.
out=$(MOCK_KIND=link MOCK_SSH_REPLY="1 0 4 0 1" run_diag -r peer cloud)
if grep -qF "plaintext state on peer" <<< "$out"; then
  pass "plain side here, container peer: the peer's placement is probed"
else
  fail "container peer of a plain side not probed"; echo "$out"
fi

# No state directory, here and on a container peer, reports the
# refusal vera sync now makes rather than a plaintext placement.
out=$(run_diag nostate)
if grep -qF "none -- container nostate not fully initialized (no state directory); vera sync refuses it until it is unmounted and remounted using vera mount" <<< "$(local_section "$out")"; then
  pass "container with no state dir: reported as not fully initialized, naming the remount"
else
  fail "no-state-dir container misreported"; echo "$out"
fi
out=$(MOCK_KIND=link MOCK_SSH_REPLY="0 0 4 0 0" run_diag -r peer migrated)
if grep -qF "none -- on peer, container migrated not fully initialized (no state directory); vera sync refuses it until it is unmounted and remounted there using vera mount" <<< "$out"; then
  pass "container peer with no state dir: reported as refused, naming the host"
else
  fail "no-state-dir peer misreported"; echo "$out"
fi

# The residue section reports stray unison state -- a `.unison` dir
# other than the one in use, with its facts, and a deep unison.log -- each
# with the --retire hint; with none, the none line names stray state.
# Its own $HOME with no containers under it: the fixture's container mounts
# above are plain dirs on $HOME's device, so the -xdev walk would enter them,
# which a real mount never allows (test_stray_state.sh covers the boundary).
H2="$TEST_DIR/home2"
mkdir -p "$H2/.unison"
run_diag2() {
  PATH="$BIN:$PATH" HOME="$H2" UNISON="$H2/.unison" \
    "$PROJECT_ROOT/bin/vera_diag.sh" sync 2>&1 </dev/null
}
residue() { awk '/^== residue/ {on=1} on' <<< "$1"; }
res=$(residue "$(run_diag2)")
if grep -qF "none (no dormant unison dir, no stray unison.log, no stray unison state, nothing orphaned)" <<< "$res"; then
  pass "no stray state: the none line names it"
else
  fail "none line missing or misworded"; echo "$res"
fi
mkdir -p "$H2/home/.unison/bak-arch" "$H2/deep/er"
printf 'Unison archive format 22\nArchive for root //oldhost//Users/test/home synchronizing roots //gone//Users/test/home, //oldhost//Users/test/home\n' \
  > "$H2/home/.unison/ar0a1b2c3d"
: > "$H2/home/.unison/lk0a1b2c3d"
: > "$H2/deep/er/unison.log"
res=$(residue "$(run_diag2)")
if grep -qE "stray unison dir +$H2/home/.unison \(3 entries, .*2 unison state file\(s\)\)" <<< "$res" \
   && grep -qF "archive /Users/test/home <-> //gone//Users/test/home" <<< "$res" \
   && grep -qE "stray unison log +$H2/deep/er/unison.log \(" <<< "$res" \
   && grep -qF "vera clean --retire '$H2/home/.unison'" <<< "$res" \
   && grep -qF "vera clean --retire '$H2/deep/er/unison.log'" <<< "$res" \
   && ! grep -qF "$H2/.unison " <<< "$res" \
   && ! grep -qF "none (" <<< "$res"; then
  pass "stray dir and deep log reported with facts and a --retire hint"
else
  fail "stray unison state not reported"; echo "$res"
fi

if [ "$FAILED" -eq 0 ]; then
  echo "Test passed: vera diag sync reports placement without a sync record."
  exit 0
fi
echo "Test FAILED"
exit 1
