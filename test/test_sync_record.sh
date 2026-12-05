#!/usr/bin/env bash
#
# test_sync_record.sh -- the last-sync record lives beside the unison
# state the side used, one file per sync target, and never in plaintext.
#
#   <unison_dir>/vera-last-sync/<name>.<sha256(canonical_remote_spec)[0:16]>
#
# Runs a real (mocked-unison) `vera sync` -- not --dry-run -- because the record is
# written only after a successful unison run.

usage() {
  cat <<EOF
Usage: $(basename "$0") [-h|--help]

  Unit test for per-target sync records. Builds a throwaway HOME with
  mocked veracrypt, unison, ssh and dscl, runs vera sync against an SSD and a
  peer, and checks where records land.

Example:
  test/test_sync_record.sh
EOF
}
case "${1:-}" in -h|--help) usage; exit 0 ;; esac

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1

FAILED=0
fail() { echo "Test failed: $*"; FAILED=1; }
pass() { echo "  ok: $*"; }

TEST_DIR=$(mktemp -d /tmp/vu094_test.XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
BIN="$TEST_DIR/bin"
VOLS="$TEST_DIR/Volumes"
mkdir -p "$H/.unison" "$BIN" "$VOLS/SSD"

write_ar() {  # <file> <own root> <other root>
  printf 'Unison archive format 23\nArchive for root //thishost/%s synchronizing roots //peer/%s, //thishost/%s\n\001\002\003' \
    "$2" "$3" "$2" > "$1"
}

# alpha: mounted and relocated (its state dir holds an archive).
mkdir -p "$H/.mounts/alpha/alpha" "$H/.mounts/alpha/.unison"
ln -s "$H/.mounts/alpha/alpha" "$H/alpha"
: > "$H/.mounts/alpha/.unison/ar0000alpha"
# beta: mounted, NOT migrated -- a legacy archive in ~/.unison names its root.
mkdir -p "$H/.mounts/beta/beta" "$H/.mounts/beta/.unison"
ln -s "$H/.mounts/beta/beta" "$H/beta"
write_ar "$H/.unison/arBETA" "$(cd -P "$H/beta" && pwd -P)" "/home/peer/beta"

# The SSD carries its own mounted copy of each container, `vera mount SSD`
# layout: SSD mode syncs the containers mounted from the SSD.
for n in alpha beta; do
  mkdir -p "$VOLS/SSD/mount/$n/$n" "$VOLS/SSD/mount/$n/.unison"
  ln -s "$VOLS/SSD/mount/$n/$n" "$VOLS/SSD/$n"
done

cat > "$BIN/dscl" <<MOCK
#!/usr/bin/env bash
case "\$*" in
  *NFSHomeDirectory*) echo "NFSHomeDirectory: $H" ;;
  *) exit 0 ;;
esac
MOCK
cat > "$BIN/veracrypt" <<MOCK
#!/usr/bin/env bash
case "\$*" in
  *"--text --list"*)
    echo "1 /Users/test/alpha 1G $H/.mounts/alpha"
    echo "2 /Users/test/beta 1G $H/.mounts/beta"
    echo "3 $VOLS/SSD/volume/alpha 1G $VOLS/SSD/mount/alpha"
    echo "4 $VOLS/SSD/volume/beta 1G $VOLS/SSD/mount/beta"
    ;;
  *) exit 0 ;;
esac
MOCK
# unison mock: version probe, otherwise a successful run that leaves an
# archive behind in \$UNISON (as a real first sync would).
cat > "$BIN/unison" <<'MOCK'
#!/usr/bin/env bash
case "${1:-}" in
  -version) echo "unison version ${MOCK_UNISON_VER:-2.54.0} (ocaml 5.4.1)" ;;
  *) [ -n "${UNISON:-}" ] && [ -d "$UNISON" ] && : > "$UNISON/ar1111new"; exit 0 ;;
esac
MOCK
cat > "$BIN/ssh" <<'MOCK'
#!/usr/bin/env bash
if [ "${1:-}" = "-G" ]; then
  shift; target="$1"; user="$(id -un)"
  if [[ "$target" == *@* ]]; then user="${target%@*}"; target="${target##*@}"; fi
  echo "user $user"; echo "hostname $target"; echo "port 22"; exit 0
fi
cmd=""; for cmd; do :; done
case "$cmd" in
  *"command -v veracrypt"*) exit 0 ;;
  *"veracrypt --text --list"*)
    echo "1 /home/peer/volume/alpha 1G /home/peer/.mounts/alpha"; exit 0 ;;
  *"unison -version"*) echo "unison version 2.54.0 (ocaml 5.4.1)"; exit 0 ;;
  *"test -L "*) exit 0 ;;
  *) printf '%s\n' "1 1 0"; exit 0 ;;
esac
MOCK
cat > "$BIN/diskutil" <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK
chmod +x "$BIN"/*

run_sync() {
  PATH="$BIN:$PATH" HOME="$H" VERA_SYNC_VOLUMES_DIR="$VOLS" \
    "$PROJECT_ROOT/bin/sync_volumes.sh" "$@" 2>&1 </dev/null
}
key() { bash -c "source '$PROJECT_ROOT/lib/common.sh'; sync_record_key \"\$1\"" _ "$1"; }

RDIR="$H/.mounts/alpha/.unison/vera-last-sync"
SSD_SPEC="$VOLS/SSD/alpha"
SSD_REC="$RDIR/alpha.$(key "$SSD_SPEC")"

#############################################################################
# 1. SSD sync: the relocated side gets a record for this target, inside the
#    container; the un-migrated side gets none; nothing lands in $HOME.
#############################################################################
out=$(run_sync SSD); rc=$?
if [ -f "$SSD_REC" ] \
   && grep -qxF "canonical_remote_spec=$SSD_SPEC" "$SSD_REC" \
   && grep -qxF "canonical_local_root=$H/alpha" "$SSD_REC" \
   && grep -qxF "unison_version=2.54.0" "$SSD_REC"; then
  pass "SSD sync: record written in the container's state dir, keyed by target"
else
  fail "SSD sync record missing or wrong (rc=$rc): $(ls -la "$RDIR" 2>&1)"; echo "$out"
fi
if grep -qF "First sync for 'alpha' with $SSD_SPEC" <<< "$out"; then
  pass "no record yet: first-sync notice names the pair"
else
  fail "first-sync notice missing"; echo "$out"
fi
if [ ! -e "$H/.vera-sync" ] && [ ! -e "$H/.unison/vera-last-sync" ] \
   && [ ! -e "$H/.mounts/beta/.unison/vera-last-sync" ]; then
  pass "un-migrated side: no record anywhere, and no plaintext ~/.vera-sync"
else
  fail "a record landed in plaintext or for an un-migrated side: $(ls -a "$H" "$H/.unison")"
fi

#############################################################################
# 2. A second target for the same container: its own record, the first kept.
#############################################################################
out=$(run_sync -r user@peer); rc=$?
PEER_SPEC="ssh://user@peer:22/alpha"
PEER_REC="$RDIR/alpha.$(key "$PEER_SPEC")"
if [ -f "$PEER_REC" ] && grep -qxF "canonical_remote_spec=$PEER_SPEC" "$PEER_REC" \
   && [ -f "$SSD_REC" ] && [ "$(ls "$RDIR" | wc -l | tr -d ' ')" -eq 2 ]; then
  pass "peer sync: a second record beside the SSD one"
else
  fail "per-target records wrong (rc=$rc): $(ls "$RDIR" 2>&1)"; echo "$out"
fi
if ! grep -qF "differs from the last recorded sync" <<< "$out"; then
  pass "alternating targets no longer reports a target change"
else
  fail "target-change message still emitted"; echo "$out"
fi

#############################################################################
# 3. Same target again: no first-sync notice; a unison version change is
#    reported against this pair's record.
#############################################################################
out=$(MOCK_UNISON_VER=2.55.0 run_sync SSD)
if ! grep -qF "First sync for 'alpha'" <<< "$out" \
   && grep -qF "Canonicalized unison version 'alpha': 2.54.0 -> 2.55.0" <<< "$out" \
   && grep -qxF "unison_version=2.55.0" "$SSD_REC"; then
  pass "repeat sync: diff against this pair's record, record refreshed"
else
  fail "repeat sync diff wrong"; echo "$out"
fi

#############################################################################
# 4. A legacy ~/.vera-sync record is neither read nor rewritten.
#############################################################################
mkdir -p "$H/.vera-sync"
printf 'canonical_local_root=/elsewhere\nunison_version=1.0\n' > "$H/.vera-sync/last-sync.alpha"
cp "$H/.vera-sync/last-sync.alpha" "$TEST_DIR/legacy.expected"
out=$(run_sync SSD)
if ! grep -qF "/elsewhere" <<< "$out" && ! grep -qF -- "1.0 ->" <<< "$out" \
   && cmp -s "$H/.vera-sync/last-sync.alpha" "$TEST_DIR/legacy.expected"; then
  pass "legacy ~/.vera-sync record ignored and untouched"
else
  fail "legacy record read or rewritten"; echo "$out"
fi

#############################################################################
# 5. A plain (-d) side with a mounted state vault: its record goes in the
#    vault, and `vera diag sync --all` finds it there.
#############################################################################
mkdir -p "$H/.mounts/vera-state/vera-state" "$H/.mounts/vera-state/.unison" "$H/plain" "$VOLS/SSD/plain"
ln -s "$H/.mounts/vera-state/vera-state" "$H/vera-state"
cat > "$BIN/veracrypt" <<MOCK
#!/usr/bin/env bash
case "\$*" in
  *"--text --list"*)
    echo "1 /Users/test/alpha 1G $H/.mounts/alpha"
    echo "2 /Users/test/beta 1G $H/.mounts/beta"
    echo "3 $VOLS/SSD/volume/alpha 1G $VOLS/SSD/mount/alpha"
    echo "4 $VOLS/SSD/volume/beta 1G $VOLS/SSD/mount/beta"
    echo "5 /Users/test/vera-state 1G $H/.mounts/vera-state"
    ;;
  *) exit 0 ;;
esac
MOCK
out=$(run_sync -d plain SSD); rc=$?
VREC="$H/.mounts/vera-state/.unison/vera-last-sync/plain.$(key "$VOLS/SSD/plain")"
if [ -f "$VREC" ] && grep -qxF "canonical_remote_spec=$VOLS/SSD/plain" "$VREC" \
   && [ ! -e "$H/.unison/vera-last-sync" ]; then
  pass "-d side with a vault: record in the vault"
else
  fail "-d record not in the vault (rc=$rc): $(ls -R "$H/.mounts/vera-state/.unison" 2>&1)"; echo "$out"
fi
dout=$(PATH="$BIN:$PATH" HOME="$H" "$PROJECT_ROOT/bin/vera_diag.sh" sync --all 2>&1 </dev/null)
if grep -qF "== plain ==" <<< "$dout" && grep -qF "== alpha ==" <<< "$dout" \
   && grep -qF "Sync record ($H/vera-state/../.unison/vera-last-sync/plain." <<< "$dout"; then
  pass "diag sync --all: finds records in containers and in the vault"
else
  fail "diag --all discovery wrong"; echo "$dout"
fi

if [ "$FAILED" -eq 0 ]; then
  echo "Test passed: per-target sync records live beside the side's unison state."
  exit 0
fi
echo "Test FAILED"
exit 1
