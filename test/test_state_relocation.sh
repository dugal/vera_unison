#!/usr/bin/env bash
# Test script for internal-sibling unison state relocation.
#
# COVERS: sync.state-relocation
#
# The archives (ar*/fp*) hold a complete plaintext index of every synced
# container's tree -- `strings` on one archive recovered 6,673 filenames from a
# 53 GB encrypted container -- and unison cannot be told to do without them.
# Relocation is the only mitigation that keeps sync working, and the placement
# is internal-sibling: inside the container, above the replica root, so unison
# never traverses it and containment is structural rather than an ignore.
#
# Adoption is by PRESENCE of the state directory, not by a flag, so the two
# assertions that matter most are the guards: the half-finished relocation
# (configuration flipped before the bytes were moved, which would otherwise
# re-fingerprint the whole tree from an empty archive directory) and the
# channel sweep (a remote channel left probing the peer for $UNISON reports one
# directory while unison writes to another -- footgun 2 reintroduced by the
# mechanism chosen to fix it).
#
# Runs entirely against a synthetic $HOME with PATH-injected dscl / veracrypt /
# ssh / unison mocks and -E (print, do not execute). No sudo, no network, no
# real containers. Responder-side behavior is EMULATED here: the live-peer and
# real-sshd runs are pre-merge independent verification, per the precedent
# that a pattern-matching ssh mock cannot observe an injection at all.

set -u

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1

FAILED=0
fail() { echo "Test failed: $*"; FAILED=1; }
pass() { echo "  ok: $*"; }

TEST_DIR=$(mktemp -d /tmp/vu066_test.XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
BIN="$TEST_DIR/bin"
SSH_LOG="$TEST_DIR/ssh.log"
mkdir -p "$H/.unison" "$H/.vera-sync" "$BIN" "$TEST_DIR/ssd"

# alpha: mounted, RELOCATED -- the state dir exists and holds an archive.
mkdir -p "$H/.mounts/alpha/alpha" "$H/.mounts/alpha/.unison"
ln -s "$H/.mounts/alpha/alpha" "$H/alpha"
: > "$H/.mounts/alpha/.unison/ar0000alpha"
# beta: mounted, NOT relocated -- no state dir, so today's behavior.
mkdir -p "$H/.mounts/beta/beta"
ln -s "$H/.mounts/beta/beta" "$H/beta"
# gamma: a container that is not mounted -- the symlink dangles.
ln -s "$H/.mounts/gamma/gamma" "$H/gamma"
# plaindir: what every `-d` additional directory is.
mkdir -p "$H/plaindir"
# The legacy plaintext archives both guards compare against.
: > "$H/.unison/ar9999legacy"
# A prior successful sync for alpha, so the guard is not in its first-sync case.
echo "canonical_local_root=$H/alpha" > "$H/.vera-sync/last-sync.alpha"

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
    ;;
  *) exit 0 ;;
esac
MOCK

# unison mock: only -version is ever reached (-E prints the command instead of
# running it), but the version probe is a hard failure upstream if absent.
cat > "$BIN/unison" <<'MOCK'
#!/usr/bin/env bash
case "${1:-}" in
  -version) echo "unison version 2.54.0 (ocaml 5.4.1)" ;;
  *) exit 0 ;;
esac
MOCK

# ssh mock: records every remote command string so the channel sweep can assert
# what was and was not asked of the peer. Pattern-matching, never evaluating.
cat > "$BIN/ssh" <<MOCK
#!/usr/bin/env bash
if [ "\${1:-}" = "-G" ]; then
  shift; target="\$1"; user="\$(id -un)"
  if [[ "\$target" == *@* ]]; then user="\${target%@*}"; target="\${target##*@}"; fi
  echo "user \$user"; echo "hostname \$target"; echo "port 22"; exit 0
fi
cmd=""; for cmd; do :; done
printf '%s\n' "--- \$cmd" >> "$SSH_LOG"
case "\$cmd" in
  *"command -v veracrypt"*) exit 0 ;;
  *"veracrypt --text --list"*)
    echo "1 /home/peer/volume/alpha 1G /home/peer/.mounts/alpha"
    echo "2 /home/peer/volume/beta 1G /home/peer/.mounts/beta"
    exit 0 ;;
  *"unison -version"*) echo "unison version 2.54.0 (ocaml 5.4.1)"; exit 0 ;;
  *"test -L "*) exit 0 ;;
  *) printf '%s\n' "\${MOCK_SSH_REPLY:-}"; exit 0 ;;
esac
MOCK
chmod +x "$BIN"/dscl "$BIN"/veracrypt "$BIN"/unison "$BIN"/ssh

run_sync() {
  : > "$SSH_LOG"
  PATH="$BIN:$PATH" HOME="$H" "$PROJECT_ROOT/bin/sync_volumes.sh" "$@" 2>&1
}

STATE_ALPHA="$H/alpha/../.unison"

#############################################################################
# 1. Adoption by presence, and the dictated value reaching both sides.
#############################################################################
out=$(MOCK_SSH_REPLY="1 1 0" run_sync -E -r user@peer)
if ! grep -qF "env UNISON=$STATE_ALPHA unison vera-sync" <<< "$out"; then
  fail "relocated container: unison not invoked with the in-container state dir"
  echo "$out"
else
  pass "a container whose state dir holds archives is adopted: UNISON=$STATE_ALPHA"
fi
# The responder is told the same path inline. $HOME is left for ITS shell to
# expand; the remainder is inert. Quoting the whole value would make $HOME
# literal and the path would never resolve.
if grep -qF -- "-servercmd env\\ UNISON=" <<< "$out"; then
  pass "the remote invocation carries -servercmd for the relocated container"
else
  fail "-servercmd missing from the remote invocation"
  grep -F 'Would run' <<< "$out"
fi
# The rendered debug line is %q-escaped, so assert the VALUE at the library
# level: one quoting construction, checked exactly once.
servercmd=$(PATH="$BIN:$PATH" HOME="$H" bash -c 'source lib/common.sh; remote_servercmd_for_container alpha')
if [ "$servercmd" = "env UNISON=\"\$HOME\"/'alpha/../.unison' unison" ]; then
  pass "-servercmd value leaves \$HOME for the responder and quotes the rest inert"
else
  fail "wrong -servercmd value: $servercmd"
fi
if grep -qF "relocated into the container" <<< "$out"; then
  pass "the run says which containers are relocated"
else
  fail "no placement message for the relocated container"
fi

#############################################################################
# 2. A container with no state dir is untouched: today's behavior, and nothing
#    creates the directory -- its absence IS the "not migrated" answer.
#############################################################################
if grep -qF "env UNISON=$H/.unison unison vera-sync" <<< "$out"; then
  pass "a container with no state dir keeps using the legacy unison directory"
else
  fail "non-relocated container did not use the legacy unison directory"
fi
if [ -e "$H/.mounts/beta/.unison" ]; then
  fail "a state directory was created for a container that has not migrated"
else
  pass "no state directory is created behind the operator's back"
fi
if grep -qF "-servercmd" <<< "$(grep -F "UNISON=$H/.unison" <<< "$out")"; then
  fail "a non-relocated container dictated \$UNISON to the responder"
else
  pass "no -servercmd for a non-relocated container"
fi

#############################################################################
# 3. Q4's mandatory guard: configuration flipped before the bytes were moved.
#############################################################################
mv "$H/.mounts/alpha/.unison/ar0000alpha" "$TEST_DIR/parked_ar"
out=$(MOCK_SSH_REPLY="1 1 0" run_sync -E -r user@peer)
if grep -qF "skipped: half-migrated state dir" <<< "$out" \
   && grep -qF "half-finished relocation" <<< "$out"; then
  pass "half-migrated state dir refuses with a named outcome"
else
  fail "half-migrated state dir was not refused"
  echo "$out"
fi
if grep -qE "Would run: env UNISON=[^ ]*alpha[^ ]* unison" <<< "$out"; then
  fail "unison ran for a container the guard should have refused"
else
  pass "the refused container is not handed to unison at all"
fi
if grep -qF "showarchive" <<< "$out"; then
  pass "the refusal names the tool that identifies a pair's archives"
else
  fail "the refusal does not say how to find the right archives"
fi

#############################################################################
# 4. First sync for a pair is correct by construction, not refused: a container
#    created by `vera create` has an empty state dir and no cached tuple.
#############################################################################
mv "$H/.vera-sync/last-sync.alpha" "$TEST_DIR/parked_cache"
out=$(MOCK_SSH_REPLY="1 0 0" run_sync -E -r user@peer)
if grep -qF "skipped: half-migrated state dir" <<< "$out"; then
  fail "first sync for a pair was refused by the migration guard"
else
  pass "an empty state dir with no prior sync is adopted, not refused"
fi
if grep -qF "env UNISON=$STATE_ALPHA unison vera-sync" <<< "$out"; then
  pass "a newly created container is relocated by construction"
else
  fail "new container did not adopt the in-container state dir"
fi
mv "$TEST_DIR/parked_cache" "$H/.vera-sync/last-sync.alpha"
mv "$TEST_DIR/parked_ar" "$H/.mounts/alpha/.unison/ar0000alpha"

#############################################################################
# 5. The responder-side half of the guard. The initiator dictates the path, so
#    a peer that has not migrated re-fingerprints from an empty directory --
#    footgun 1 from the other end, invisible to the initiator-side guard.
#############################################################################
out=$(MOCK_SSH_REPLY="1 0 4" run_sync -E -r user@peer)
if grep -qF "skipped: remote not relocated" <<< "$out"; then
  pass "a peer holding archives only in its own unison directory is refused"
else
  fail "responder-side guard did not fire"
  echo "$out"
fi
out=$(MOCK_SSH_REPLY="1 0 4" run_sync -E -X -r user@peer)
if grep -qF "skipped: remote not relocated" <<< "$out"; then
  fail "-X did not bypass the responder-side guard"
else
  pass "-X bypasses the responder-side probe, like every other remote check"
fi

#############################################################################
# 6. Q3's channel sweep, at the library level: every remote channel is driven
#    from one computed value and none asks the peer what \$UNISON is. A test
#    that fails if any single channel is left probing.
#############################################################################
sweep_log="$TEST_DIR/sweep.log"
( : > "$sweep_log"
  cat > "$BIN/ssh" <<MOCK2
#!/usr/bin/env bash
cmd=""; for cmd; do :; done
{ echo "=== invocation"; printf '%s\n' "\$cmd"; } >> "$sweep_log"
exit 0
MOCK2
  chmod +x "$BIN/ssh"
  PATH="$BIN:$PATH" HOME="$H" bash -c '
    source lib/common.sh
    expr_=$(remote_state_dir_expr alpha)
    find_unison_dir peer --unison-expr "$expr_" >/dev/null
    capture_remote_archive_hash peer "$expr_" >/dev/null
    remote_state_probe peer alpha >/dev/null
  ' )
n=$(grep -c "^=== invocation" "$sweep_log")
if [ "$n" -eq 3 ]; then
  pass "all three remote channels ran ($n ssh invocations)"
else
  fail "expected 3 remote channels, saw $n"
fi
if grep -q 'UNISON:-' "$sweep_log"; then
  fail "a remote channel still probes the peer for \$UNISON"
  grep -n 'UNISON:-' "$sweep_log"
else
  pass "no channel asks the peer for \$UNISON when the path is dictated"
fi
if [ "$(grep -c "alpha/\.\./\.unison" "$sweep_log")" -eq 3 ]; then
  pass "every channel carries the same dictated path"
else
  fail "channels disagree on the dictated path"
  cat "$sweep_log"
fi

#############################################################################
# 7. Two-layer quoting under a hostile container name. Emulated by evaluating
#    the expression the way the responder's shell would; the authoritative
#    check is a real sshd (a mocked ssh once survived 11 green scenarios).
#############################################################################
hostile="sp ace'q\$d\`e"
expr_out=$(PATH="$BIN:$PATH" HOME="$H" bash -c '
  source lib/common.sh
  remote_state_dir_expr "$1"' _ "$hostile")
resolved=$(HOME=/peerhome bash -c "printf '%s\n' $expr_out")
if [ "$resolved" = "/peerhome/$hostile/../.unison" ]; then
  pass "a name with a space, quote, \$ and backtick survives the remote shell"
else
  fail "hostile name mangled: got '$resolved'"
fi

#############################################################################
# 8. Containment is structural: the state dir is above the replica root, so
#    unison cannot reach it -- including under -F, whose -ignorearchives
#    -force targets the replica root.
#############################################################################
state_real=$(cd "$H/.mounts/alpha/.unison" && pwd -P)
root_real=$(cd "$H/alpha" && pwd -P)
case "$state_real" in
  "$root_real"/*|"$root_real") fail "state dir is inside the replica root" ;;
  *) pass "state dir ($state_real) is outside the replica root ($root_real)" ;;
esac
cat > "$BIN/ssh" <<MOCK3
#!/usr/bin/env bash
if [ "\${1:-}" = "-G" ]; then
  shift; target="\$1"; user="\$(id -un)"
  if [[ "\$target" == *@* ]]; then user="\${target%@*}"; target="\${target##*@}"; fi
  echo "user \$user"; echo "hostname \$target"; echo "port 22"; exit 0
fi
cmd=""; for cmd; do :; done
case "\$cmd" in
  *"command -v veracrypt"*) exit 0 ;;
  *"veracrypt --text --list"*) echo "1 /home/peer/volume/alpha 1G /home/peer/.mounts/alpha"; exit 0 ;;
  *"unison -version"*) echo "unison version 2.54.0 (ocaml 5.4.1)"; exit 0 ;;
  *"test -L "*) exit 0 ;;
  *) printf '%s\n' "\${MOCK_SSH_REPLY:-}"; exit 0 ;;
esac
MOCK3
chmod +x "$BIN/ssh"
out=$(printf 'local\n' | MOCK_SSH_REPLY="1 1 0" PATH="$BIN:$PATH" HOME="$H" \
  "$PROJECT_ROOT/bin/sync_volumes.sh" -E -r user@peer -F local 2>&1)
if grep -qF -- "-force $H/alpha" <<< "$out"; then
  pass "-F local forces the replica root, which cannot reach the state dir"
else
  fail "-F local did not target the replica root"
  grep -F 'Would run' <<< "$out"
fi

#############################################################################
# 8b. `-a` widens container discovery; it cannot widen it to a path above a
#     replica root, because the state directory is not a container.
#############################################################################
out=$(MOCK_SSH_REPLY="1 1 0" run_sync -E -X -a -r user@peer)
if grep -qE "Discovered VeraCrypt container\(s\):.*\.unison" <<< "$out" \
   || grep -qF "Would run: env UNISON=" <<< "$(grep -F '/.unison ssh://' <<< "$out")"; then
  fail "-a pulled the state directory into the sync set"
  grep -F 'Discovered' <<< "$out"
else
  pass "-a cannot reach the state directory: it is not a container"
fi

#############################################################################
# 8c. With no global profile to seed from, the in-container profile is seeded
#     from the baseline -- fenced, so a future reconciler can reconcile a region that is
#     already delimited rather than guessing which lines vera-sync wrote.
#############################################################################
rm -f "$H/.unison/vera-sync.prf" "$H/.mounts/alpha/.unison/vera-sync.prf"
out=$(MOCK_SSH_REPLY="1 1 0" run_sync -E -X -r user@peer)
cprof="$H/.mounts/alpha/.unison/vera-sync.prf"
if grep -qF "# BEGIN vera-sync managed section: baseline-prefs" "$cprof" \
   && grep -qF "# END vera-sync managed section: baseline-ignores" "$cprof" \
   && grep -qF "log = false" "$cprof"; then
  pass "a baseline-seeded in-container profile carries the guard markers"
else
  fail "in-container baseline seed is missing markers or log = false"
  cat "$cprof" 2>/dev/null | head
fi

#############################################################################
# 9. The unmounted case fails closed. With the container unmounted the symlink
#    dangles, so the state path is ENOENT rather than a fresh plaintext
#    directory -- the backstop the symlink layout gives for free.
#############################################################################
out=$(MOCK_SSH_REPLY="1 1 0" run_sync -E -X -r user@peer -d gamma)
if [ -e "$H/.mounts/gamma" ]; then
  fail "a plaintext directory was created under an unmounted container"
else
  pass "unmounted container: nothing is created (ENOENT, fails closed)"
fi

#############################################################################
# 10. `-d` plain directories keep the plaintext unison directory. The
#     derivation FAILS OPEN for them -- `..` is applied after the symlink, so
#     for a plain directory it lands back on ~/.unison while reporting itself
#     as relocated. The symlink gate is what prevents that.
#############################################################################
out=$(MOCK_SSH_REPLY="1 1 0" run_sync -E -X -r user@peer -d plaindir)
plain_line=$(grep -F "Would run" <<< "$out" | grep -F "/plaindir" || true)
if grep -qF "env UNISON=$H/.unison " <<< "$plain_line"; then
  pass "a -d plain directory uses the legacy unison directory, not a derived one"
else
  fail "-d plain directory got the wrong state dir: $plain_line"
fi
if grep -qF "plaindir/../.unison" <<< "$plain_line"; then
  fail "the fail-open derivation was applied to a plain directory"
fi

#############################################################################
# 11. Option B seeding: a container's profile is authoritative, seeded ONCE
#     from the global profile when that is non-empty (so existing
#     customizations are not stranded) and preserved byte-for-byte after.
#############################################################################
printf '# operator profile\nignore = Name Secret\n' > "$H/.unison/vera-sync.prf"
cp "$H/.unison/vera-sync.prf" "$TEST_DIR/seed.expected"
rm -f "$H/.mounts/alpha/.unison/vera-sync.prf"
out=$(MOCK_SSH_REPLY="1 1 0" run_sync -E -X -r user@peer)
if cmp -s "$H/.mounts/alpha/.unison/vera-sync.prf" "$TEST_DIR/seed.expected"; then
  pass "the in-container profile is seeded byte-for-byte from the global one"
else
  fail "in-container profile not seeded from the global profile"
fi
if cmp -s "$H/.unison/vera-sync.prf" "$TEST_DIR/seed.expected"; then
  pass "the global profile is left untouched (it is a seed template now)"
else
  fail "the global profile was rewritten"
fi
printf '# edited after seeding\n' >> "$H/.mounts/alpha/.unison/vera-sync.prf"
cp "$H/.mounts/alpha/.unison/vera-sync.prf" "$TEST_DIR/edited.expected"
out=$(MOCK_SSH_REPLY="1 1 0" run_sync -E -X -r user@peer)
if cmp -s "$H/.mounts/alpha/.unison/vera-sync.prf" "$TEST_DIR/edited.expected"; then
  pass "a non-empty in-container profile is preserved byte-for-byte"
else
  fail "the in-container profile was rewritten after seeding"
fi

#############################################################################
# 12. Q5: the extension points that can put plaintext back outside the
#     container are reported. backupdir is the sharp one -- it holds previous
#     file CONTENTS, not just names.
#############################################################################
prof="$H/.mounts/alpha/.unison/vera-sync.prf"
printf 'log = false\nbackupdir = %s/outside-backups\n' "$TEST_DIR" > "$prof"
out=$(MOCK_SSH_REPLY="1 1 0" run_sync -E -X -r user@peer)
if grep -qF "backupdir' resolves outside the container" <<< "$out" \
   && grep -qF "$TEST_DIR/outside-backups" <<< "$out"; then
  pass "a backupdir outside the container warns and names the path"
else
  fail "no warning for a backupdir outside the container"
  echo "$out" | grep -i backup
fi
printf 'log = false\nbackupdir = backups\n' > "$prof"
out=$(MOCK_SSH_REPLY="1 1 0" run_sync -E -X -r user@peer)
if grep -qF "resolves outside the container" <<< "$out"; then
  fail "a relative backupdir (inside the state dir) warned anyway"
else
  pass "a relative backupdir resolves against the state dir and does not warn"
fi
printf 'log = true\nlogfile = %s/outside.log\n' "$TEST_DIR" > "$prof"
out=$(MOCK_SSH_REPLY="1 1 0" run_sync -E -X -r user@peer)
if grep -qF "logfile' resolves outside the container" <<< "$out"; then
  pass "re-enabling logging with a logfile outside the container warns"
else
  fail "no warning for a logfile outside the container with log = true"
fi

if [ "$FAILED" -eq 0 ]; then
  echo "Test passed: state relocation adopts by presence, guards both sides, and contains the archive."
  exit 0
fi
echo "Test FAILED"
exit 1
