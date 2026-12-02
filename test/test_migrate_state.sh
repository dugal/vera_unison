#!/usr/bin/env bash
# Test script for `vera migrate-state`.
#
# COVERS: sync.state-relocation
# COVERS: sync.state-migration
#
# Runs bin/migrate_state.sh against a synthetic $HOME with a PATH-injected
# veracrypt mock (only `--text --list` is used). Archives are synthetic files
# carrying the real unison header layout
# ("Unison archive format 23" / "Archive for root //<host>//<path>
# synchronizing roots ..."), followed by binary bytes. No unison, no sudo, no
# network; the real-unison end-to-end run is
# tests/verification/vu_088_migrate_state.sh.

set -u

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1

FAILED=0
fail() { echo "Test failed: $*"; FAILED=1; }
pass() { echo "  ok: $*"; }

TEST_DIR=$(mktemp -d /tmp/vu088_migrate.XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
BIN="$TEST_DIR/bin"
MOUNTED="$TEST_DIR/mounted"
ORIG="$TEST_DIR/orig"
HOSTN="hostA"
SSD_ROOT="/Volumes/SSD/mount/alpha/alpha"
mkdir -p "$BIN"

cat > "$BIN/veracrypt" <<MOCK
#!/usr/bin/env bash
if [[ " \$* " == *" --list "* ]]; then cat "$MOUNTED"; exit 0; fi
exit 0
MOCK
chmod +x "$BIN/veracrypt"

# make_ar <file> <root_host> <root_path> <h1> <p1> <h2> <p2>
make_ar() {
  printf 'Unison archive format 23\nArchive for root //%s/%s synchronizing roots //%s/%s, //%s/%s\n' \
    "$2" "$3" "$4" "$5" "$6" "$7" > "$1"
  printf '\000\001\002binary-body-%s\n' "$(basename "$1")" >> "$1"
}
make_fp() {
  printf 'Unison fingerprint cache format 3\n\000\003fp-%s\n' "$(basename "$1")" > "$1"
}

# mount_container <name>: the layout `vera mount` leaves (mount point,
# internal dir, $HOME/<name> symlink), recorded in the veracrypt listing.
mount_container() {
  local n="$1"
  : > "$H/volume/$n.hc"
  mkdir -p "$H/mount/$n/$n"
  ln -s "$H/mount/$n/$n" "$H/$n"
  echo "1: $H/volume/$n.hc /dev/disk9 $H/mount/$n" >> "$MOUNTED"
}

# Fixture:
#   alpha  mounted, state dir exists (vera mount made it). Three pairs:
#          an SSD pair (two local ar + fp), a remote pair with peer 'mini'
#          (one local ar, no fp). Plus an old-root archive that names alpha
#          but not its current root (must be left in place).
#   beta   mounted, NO state dir (mounted by hand): one remote pair.
#   gamma  has a container file but is not mounted; its archive stays.
#   delta  mounted, no archives anywhere.
#   plus   an ar* with an unrecognizable header.
setup() {
  rm -rf "$H" "$ORIG"
  : > "$MOUNTED"
  mkdir -p "$H/volume" "$H/.unison" "$ORIG"
  mount_container alpha
  mkdir -p "$H/mount/alpha/.unison"
  mount_container beta
  rmdir "$H/mount/beta/.unison" 2>/dev/null
  mount_container delta
  : > "$H/volume/gamma.hc"

  A="$H/mount/alpha/alpha"; B="$H/mount/beta/beta"
  U="$H/.unison"
  make_ar "$U/ar11aa" "$HOSTN" "$A"        "$HOSTN" "$A" "$HOSTN" "$SSD_ROOT"
  make_ar "$U/ar22aa" "$HOSTN" "$SSD_ROOT" "$HOSTN" "$A" "$HOSTN" "$SSD_ROOT"
  make_fp "$U/fp11aa"; make_fp "$U/fp22aa"
  make_ar "$U/ar33aa" "$HOSTN" "$A"        "$HOSTN" "$A" "mini" "/Users/test/mount/alpha/alpha"
  make_ar "$U/ar44aa" "$HOSTN" "/Volumes/OLD/mount/alpha/alpha" "$HOSTN" "/Volumes/OLD/mount/alpha/alpha" "mini" "/x/y"
  make_ar "$U/ar55bb" "$HOSTN" "$B"        "$HOSTN" "$B" "mini" "/Users/test/mount/beta/beta"
  make_fp "$U/fp55bb"
  make_ar "$U/ar66cc" "$HOSTN" "$H/mount/gamma/gamma" "$HOSTN" "$H/mount/gamma/gamma" "mini" "/z"
  printf 'not an archive\n' > "$U/ar77zz"
  printf 'unison profile\n' > "$U/vera-sync.prf"
  cp -p "$U"/* "$ORIG/"
}

run_migrate() {
  PATH="$BIN:$PATH" HOME="$H" env -u UNISON "$PROJECT_ROOT/bin/migrate_state.sh" "$@" 2>&1
}

# Byte-level snapshot of the whole fixture tree: path, size, mode, mtime,
# content hash.
snapshot() {
  find "$H" -exec stat -f '%N %z %p %m' {} + | sort
  find "$H" -type f -exec shasum {} + | sort
}

same_bytes() { cmp -s "$1" "$ORIG/$(basename "$1")"; }

ALPHA_FILES="ar11aa ar22aa fp11aa fp22aa ar33aa"
alpha_fully_moved() {
  local f
  for f in $ALPHA_FILES; do
    [ -f "$H/mount/alpha/.unison/$f" ] && same_bytes "$H/mount/alpha/.unison/$f" || return 1
    [ ! -e "$H/.unison/$f" ] || return 1
  done
  [ ! -e "$H/mount/alpha/.unison/.migrate-staging" ]
}

summary_line() { grep -E "^  .*  $2\$" <<< "$1"; }

#############################################################################
# 1. Help, and the dispatcher lists the verb.
#############################################################################
out=$("$PROJECT_ROOT/bin/vera" migrate-state --help 2>&1); rc=$?
if [ "$rc" -eq 0 ] && grep -q "Usage: vera migrate-state" <<< "$out" && grep -q "^Examples:" <<< "$out"; then
  pass "vera migrate-state --help prints usage with examples, exit 0"
else
  fail "migrate-state --help (rc=$rc): $out"
fi
out=$("$PROJECT_ROOT/bin/migrate_state.sh" -h 2>&1); rc=$?
[ "$rc" -eq 0 ] && pass "-h exits 0" || fail "-h exited $rc"
if "$PROJECT_ROOT/bin/vera" --help | grep -q "^  migrate-state "; then
  pass "migrate-state is listed in vera --help"
else
  fail "migrate-state missing from vera --help"
fi
out=$(run_migrate mySSD); rc=$?
if [ "$rc" -ne 0 ] && grep -q "takes no SSD_NAME" <<< "$out"; then
  pass "a positional SSD_NAME is refused"
else
  fail "SSD_NAME positional was not refused (rc=$rc): $out"
fi

#############################################################################
# 2. --dry-run prints the plan and changes nothing, byte for byte.
#############################################################################
setup
before=$(snapshot)
out=$(run_migrate --dry-run); rc=$?
after=$(snapshot)
if [ "$before" = "$after" ]; then
  pass "--dry-run leaves the filesystem byte-identical"
else
  fail "--dry-run changed the filesystem"; echo "$before" > "$TEST_DIR/b"; echo "$after" > "$TEST_DIR/a"; diff "$TEST_DIR/b" "$TEST_DIR/a"
fi
[ "$rc" -eq 0 ] && pass "--dry-run exits 0" || fail "--dry-run exited $rc"
if grep -q "move    ar11aa" <<< "$out" && grep -q "move    fp22aa" <<< "$out" \
   && grep -q "create  '$H/mount/beta/.unison'" <<< "$out"; then
  pass "--dry-run plan lists the files and the state directory it would create"
else
  fail "dry-run plan incomplete: $out"
fi
grep -q "tmutil deletelocalsnapshots" <<< "$out" \
  && pass "--dry-run prints the snapshot-residue cleanup" || fail "no residue note in dry-run"

#############################################################################
# 3. A full run (no -c, --yes): every mounted container is processed.
#############################################################################
setup
out=$(run_migrate --yes); rc=$?
[ "$rc" -eq 0 ] && pass "full run exits 0" || { fail "full run exited $rc"; echo "$out"; }
if alpha_fully_moved; then
  pass "alpha: all three pairs (SSD pair's two ar + fp, remote pair) moved byte-identical"
else
  fail "alpha not fully moved"; ls -la "$H/.unison" "$H/mount/alpha/.unison"
fi
if [ -f "$H/mount/beta/.unison/ar55bb" ] && [ -f "$H/mount/beta/.unison/fp55bb" ] \
   && [ ! -e "$H/.unison/ar55bb" ] && [ ! -e "$H/.unison/fp55bb" ]; then
  pass "beta: state directory created (Q5) and its pair moved with its fp"
else
  fail "beta not migrated"
fi
if [ -d "$H/mount/delta/.unison" ] && summary_line "$out" delta | grep -q "nothing to migrate"; then
  pass "delta: no archives -> 'nothing to migrate', state directory created"
else
  fail "delta outcome wrong: $(summary_line "$out" delta)"
fi
if summary_line "$out" gamma | grep -q "skipped: not mounted" && same_bytes "$H/.unison/ar66cc"; then
  pass "gamma: not mounted -> skipped with its name, archive untouched, run continued"
else
  fail "gamma outcome wrong: $(summary_line "$out" gamma)"
fi
if same_bytes "$H/.unison/ar44aa" && grep -q "ar44aa: names 'alpha' but not its current root" <<< "$out"; then
  pass "an ar* naming alpha under an old root is reported and left in place"
else
  fail "old-root archive not reported/left: $out"
fi
if same_bytes "$H/.unison/ar77zz" && grep -q "ar77zz: header not recognized" <<< "$out"; then
  pass "an ar* with an unrecognized header is reported and left in place"
else
  fail "unrecognized archive not reported/left"
fi
same_bytes "$H/.unison/vera-sync.prf" && pass "the legacy profile is not touched" || fail "profile touched"
if grep -q "mini holds the other side of 'alpha'" <<< "$out" \
   && ! grep -q "hostA holds the other side" <<< "$out"; then
  pass "peer report names mini for the remote pair, nothing for the SSD pair"
else
  fail "peer report wrong: $out"
fi
grep -q "tmutil deletelocalsnapshots" <<< "$out" \
  && pass "prints the snapshot-residue cleanup" || fail "no residue note"

# Idempotent re-run: already migrated, no changes.
before=$(snapshot)
out=$(run_migrate --yes); rc=$?
after=$(snapshot)
if [ "$rc" -eq 0 ] && [ "$before" = "$after" ] && summary_line "$out" alpha | grep -q "already migrated"; then
  pass "re-run on a migrated node is a no-op ('already migrated', exit 0)"
else
  fail "re-run not a no-op (rc=$rc): $(summary_line "$out" alpha)"
fi

#############################################################################
# 4. -c narrows the run; only the named container's files move, across all
#    of its pairs. An unknown -c name is an error before anything moves.
#############################################################################
setup
out=$(run_migrate -c alpha --yes); rc=$?
if [ "$rc" -eq 0 ] && alpha_fully_moved && same_bytes "$H/.unison/ar55bb" \
   && same_bytes "$H/.unison/fp55bb" && same_bytes "$H/.unison/ar66cc" \
   && [ ! -d "$H/mount/beta/.unison" ] && ! summary_line "$out" beta >/dev/null; then
  pass "-c alpha moves only alpha's files (all pairs); beta untouched and not processed"
else
  fail "-c alpha scope wrong (rc=$rc): $out"
fi

setup
out=$(run_migrate -c alpha -c beta --yes)
if summary_line "$out" alpha >/dev/null && summary_line "$out" beta >/dev/null \
   && ! summary_line "$out" delta >/dev/null && ! summary_line "$out" gamma >/dev/null; then
  pass "-c alpha -c beta processes exactly those two"
else
  fail "-c a -c b processed the wrong set: $out"
fi

setup
before=$(snapshot)
out=$(run_migrate -c alpha -c nosuch --yes); rc=$?
after=$(snapshot)
if [ "$rc" -ne 0 ] && grep -q "No container named 'nosuch'" <<< "$out" && [ "$before" = "$after" ]; then
  pass "an unknown -c name is an error naming it, and nothing moves"
else
  fail "unknown -c (rc=$rc): $out"
fi

#############################################################################
# 5. One container failing does not stop the others; exit non-zero.
#############################################################################
setup
mkdir -p "$H/mount/beta/.unison"
printf 'newer state\n' > "$H/mount/beta/.unison/ar55bb"
out=$(run_migrate --yes); rc=$?
if [ "$rc" -ne 0 ] && summary_line "$out" beta | grep -q "^  fail" && alpha_fully_moved \
   && same_bytes "$H/.unison/ar55bb"; then
  pass "a conflict fails beta (both copies kept), alpha still migrates, exit non-zero"
else
  fail "failure isolation wrong (rc=$rc): $out"
fi

setup
: > "$H/.unison/lk55bb"
out=$(run_migrate -c beta --yes); rc=$?
if [ "$rc" -ne 0 ] && grep -q "unison lock" <<< "$out" && same_bytes "$H/.unison/ar55bb"; then
  pass "a unison lock file for the pair fails the container and moves nothing"
else
  fail "lock file not honored (rc=$rc): $out"
fi

#############################################################################
# 6. Prompting: declined moves nothing; yes moves.
#############################################################################
setup
out=$(printf 'n\n' | run_migrate -c alpha)
if summary_line "$out" alpha | grep -q "skipped: declined" && same_bytes "$H/.unison/ar11aa"; then
  pass "answering n declines and moves nothing"
else
  fail "decline wrong: $out"
fi
out=$(printf 'y\n' | run_migrate -c alpha)
alpha_fully_moved && pass "answering y migrates" || fail "y did not migrate: $out"

#############################################################################
# 7. Interrupted runs: abort after each operation of each phase; the
#    staging directory must remain whenever the state directory could hold
#    a partial set (so vera sync skips the container), and a re-run must
#    complete the move.
#############################################################################
for phase in copy rename unlink; do
  for n in 1 2 4; do
    setup
    # Subshell: under `sh` (POSIX mode) an assignment prefixed to a function
    # call persists after it, which would abort every later run too.
    ( export VERA_MIGRATE_TEST_ABORT="$phase:$n"; run_migrate -c alpha --yes >/dev/null ); rc=$?
    staging="$H/mount/alpha/.unison/.migrate-staging"
    if [ "$rc" -eq 137 ] && [ -d "$staging" ]; then
      pass "abort at $phase #$n leaves the staging directory (vera sync is held off)"
    else
      fail "abort at $phase #$n: rc=$rc staging=$([ -d "$staging" ] && echo yes || echo no)"
    fi
    out=$(run_migrate -c alpha --yes); rc=$?
    if [ "$rc" -eq 0 ] && alpha_fully_moved && summary_line "$out" alpha | grep -q "^  migrated"; then
      pass "re-run after abort at $phase #$n completes the move"
    else
      fail "re-run after abort at $phase #$n did not complete (rc=$rc): $out"
    fi
  done
done

# A leftover staging directory holding a truncated copy.
setup
mkdir -p "$H/mount/alpha/.unison/.migrate-staging"
head -c 10 "$H/.unison/ar11aa" > "$H/mount/alpha/.unison/.migrate-staging/ar11aa"
out=$(run_migrate -c alpha --yes); rc=$?
if [ "$rc" -eq 0 ] && alpha_fully_moved; then
  pass "a truncated staged copy is discarded and the move completes from the source"
else
  fail "truncated staging not recovered (rc=$rc): $out"
fi

# A staged file with no source and no placed copy is the only copy: refuse.
setup
mkdir -p "$H/mount/alpha/.unison/.migrate-staging"
printf 'orphan\n' > "$H/mount/alpha/.unison/.migrate-staging/ar99orphan"
out=$(run_migrate -c alpha --yes); rc=$?
if [ "$rc" -ne 0 ] && [ -f "$H/mount/alpha/.unison/.migrate-staging/ar99orphan" ] \
   && same_bytes "$H/.unison/ar11aa"; then
  pass "an orphan staged file fails the container and is left for inspection"
else
  fail "orphan staged file not refused (rc=$rc): $out"
fi

#############################################################################
# 8. Degenerate: no archives anywhere.
#############################################################################
setup
rm -f "$H/.unison"/*
out=$(run_migrate --yes); rc=$?
if [ "$rc" -eq 0 ] && summary_line "$out" alpha | grep -q "nothing to migrate"; then
  pass "no archives anywhere: no-op, exit 0"
else
  fail "no-archives run (rc=$rc): $out"
fi
rm -rf "$H/.unison"
out=$(run_migrate --yes); rc=$?
[ "$rc" -eq 0 ] && pass "no unison directory at all: exit 0" || fail "missing unison dir exited $rc: $out"

#############################################################################
# 9. Mixed pairs (v2.4.0 removed the v2.3.2 guard): an archive whose other
#    root, on ANOTHER host, is not container-shaped belongs to a pair that
#    host syncs from a `-d` plain directory. Since v2.4.0 that initiator
#    dictates this node's placement, so the archive moves with its fp; the
#    host is named as a `-d` peer that must run v2.4.0+, not as a peer to
#    migrate. The same-host case (a local `vera sync -d <name> <SSD>` pair)
#    moves too since v2.4.0, which places that sync's state in the container.
#    The SSD pair (other root /Volumes/SSD/mount/alpha/alpha) and the remote
#    container pair are covered by alpha_fully_moved in sections 3-7.
#############################################################################
setup_mixed() {
  setup
  mount_container eps
  E="$H/mount/eps/eps"
  OD="/Users/dougtech/Library/CloudStorage/OneDrive-example"
  make_ar "$U/ar88ee" "$HOSTN" "$E" "laptop" "$OD" "$HOSTN" "$E"
  make_fp "$U/fp88ee"
  make_ar "$U/ar99ee" "$HOSTN" "$E" "$HOSTN" "$E" "mini" "/Users/test/mount/eps/eps"
  make_fp "$U/fp99ee"
  cp -p "$U"/ar88ee "$U"/fp88ee "$U"/ar99ee "$U"/fp99ee "$ORIG/"
}

setup_mixed
before=$(snapshot)
out=$(run_migrate -c eps --dry-run); rc=$?
after=$(snapshot)
if [ "$rc" -eq 0 ] && [ "$before" = "$after" ] \
   && grep -q "move    ar88ee" <<< "$out" && grep -q "move    fp88ee" <<< "$out" \
   && grep -q "move    ar99ee" <<< "$out" && ! grep -q "left in place  ar88ee" <<< "$out" \
   && grep -q -- "-d peer laptop syncs into it from a plain directory: laptop must run vera v2.4.0 or later" <<< "$out"; then
  pass "mixed pair: --dry-run plans the move (no mixed-pair guard), names the -d peer and its version floor, changes nothing"
else
  fail "mixed-pair dry-run wrong (rc=$rc): $out"
fi

out=$(run_migrate -c eps --yes); rc=$?
if [ "$rc" -eq 0 ] \
   && same_bytes "$H/mount/eps/.unison/ar88ee" && same_bytes "$H/mount/eps/.unison/fp88ee" \
   && [ ! -e "$H/.unison/ar88ee" ] && [ ! -e "$H/.unison/fp88ee" ] \
   && same_bytes "$H/mount/eps/.unison/ar99ee" && same_bytes "$H/mount/eps/.unison/fp99ee" \
   && [ ! -e "$H/.unison/ar99ee" ] && summary_line "$out" eps | grep -q "^  migrated"; then
  pass "mixed pair: ar/fp move into the container with the container pair; outcome migrated, exit 0"
else
  fail "mixed-pair run wrong (rc=$rc): $out"; ls -la "$H/.unison" "$H/mount/eps/.unison"
fi
if ! grep -q "laptop holds the other side" <<< "$out" && grep -q "mini holds the other side of 'eps'" <<< "$out" \
   && grep -q "laptop syncs 'eps' from a plain directory (-d): it must run vera v2.4.0 or later before its next sync" <<< "$out"; then
  pass "mixed pair: the -d host is named with its version floor, not as a peer to migrate"
else
  fail "mixed-pair peer report wrong: $out"
fi

# Same-host mixed pair: only a local `vera sync -d eps <SSD>` run here makes
# one. Since v2.4.0 that sync places a mounted container's state in the
# container, so both of the pair's archives move (as an SSD container pair's
# do) and no host is named: the initiator is this node.
setup_mixed
rm -f "$H/.unison/ar88ee" "$H/.unison/fp88ee" "$H/.unison/ar99ee" "$H/.unison/fp99ee"
make_ar "$U/ar77ee" "$HOSTN" "$E" "$HOSTN" "$E" "$HOSTN" "/Volumes/SSD/eps"
make_ar "$U/ar78ee" "$HOSTN" "/Volumes/SSD/eps" "$HOSTN" "$E" "$HOSTN" "/Volumes/SSD/eps"
make_fp "$U/fp77ee"
cp -p "$U"/ar77ee "$U"/ar78ee "$U"/fp77ee "$ORIG/"
out=$(run_migrate -c eps --yes); rc=$?
if [ "$rc" -eq 0 ] \
   && same_bytes "$H/mount/eps/.unison/ar77ee" && same_bytes "$H/mount/eps/.unison/ar78ee" \
   && same_bytes "$H/mount/eps/.unison/fp77ee" \
   && [ ! -e "$H/.unison/ar77ee" ] && [ ! -e "$H/.unison/ar78ee" ] && [ ! -e "$H/.unison/fp77ee" ] \
   && ! grep -q "left in place  ar7[78]ee" <<< "$out" \
   && ! grep -q -- "-d peer\|holds the other side\|from a plain directory" <<< "$out" \
   && summary_line "$out" eps | grep -q "^  migrated"; then
  pass "same-host mixed pair (local -d SSD sync): both archives + fp move, no host named"
else
  fail "same-host mixed pair wrong (rc=$rc): $out"
fi

if [ "$FAILED" -ne 0 ]; then
  echo "Test failed: vera migrate-state"
  exit 1
fi
echo "Test passed: vera migrate-state behaves as specified."
