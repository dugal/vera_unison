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
# Placement is decided PER SIDE: each side uses its state
# directory once that holds an archive, otherwise its default unison
# directory, and nothing refuses before Stage D -- an un-migrated side is a
# warning, a skip offer on a terminal, and a summary annotation. The
# assertions that matter most are the four initiator/peer combinations
# (including the v2.2.0 hole, where a migrated peer was never dictated its
# state dir), the empty-state-dir fallback that replaced the half-migration
# refusal, and the channel sweep (a remote channel left probing the peer for
# $UNISON reports one directory while unison writes to another).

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
# beta has synced before too, so it is an un-migrated container rather than a
# first sync (which is relocated by construction on the peer).
echo "canonical_local_root=$H/beta" > "$H/.vera-sync/last-sync.beta"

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
  PATH="$BIN:$PATH" HOME="$H" "$PROJECT_ROOT/bin/sync_volumes.sh" "$@" 2>&1 </dev/null
}

# The unison line for one container, from -E output.
unison_line() { grep -F "Would run" <<< "$1" | grep -F "$H/$2 " || true; }
# The summary line for one container.
summary_line() { sed -n '/^Per-repository outcomes:/,$p' <<< "$1" | grep -E "  $2\$" || true; }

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
# 2. Per-side placement, all four initiator/peer
#    combinations. Each side uses its state directory if that holds an
#    archive, otherwise its default unison directory, and -servercmd is
#    dictated only when the PEER is migrated. Nothing refuses before Stage D.
#    alpha = local migrated, beta = local not migrated (no state dir).
#    MOCK_SSH_REPLY "1 1 0" = peer migrated; "1 0 4" = peer not migrated.
#############################################################################
# (a) local migrated + peer migrated: section 1's run -- state dirs on both.
if summary_line "$out" alpha | grep -qF "needs migration"; then
  fail "a container migrated on both sides was reported as needing migration"
else
  pass "migrated on both sides: no migration annotation"
fi
# (b) local NOT migrated + peer migrated: the v2.2.0 hole. The peer's
#     archives are in its container, so it must be dictated there even
#     though this side is still on the legacy directory.
bl=$(unison_line "$out" beta)
if grep -qF "env UNISON=$H/.unison unison vera-sync" <<< "$bl"; then
  pass "local not migrated: this side keeps the legacy unison directory"
else
  fail "local not migrated: wrong local state dir: $bl"
fi
if grep -qF -- "-servercmd" <<< "$bl"; then
  pass "peer migrated: -servercmd is dictated even though this side is not"
else
  fail "peer migrated but not dictated -- the peer would re-fingerprint from an empty ~/.unison"
fi
if summary_line "$out" beta | grep -qF "dry-run (needs migration: local)"; then
  pass "summary names the lagging side: $(summary_line "$out" beta | sed 's/^ *//')"
else
  fail "beta summary wrong: '$(summary_line "$out" beta)'"
fi
if [ -e "$H/.mounts/beta/.unison" ]; then
  fail "vera sync created a state directory (that is mount's and migrate-state's job)"
else
  pass "vera sync creates no state directory"
fi
out=$(MOCK_SSH_REPLY="1 0 4" run_sync -E -r user@peer)
rc=$?
# (c) local migrated + peer NOT migrated: mixed placement, no refusal.
al=$(unison_line "$out" alpha)
if grep -qF "env UNISON=$STATE_ALPHA unison vera-sync" <<< "$al" && ! grep -qF -- "-servercmd" <<< "$al"; then
  pass "peer not migrated: this side uses its state dir, the peer keeps its default (no -servercmd)"
else
  fail "mixed placement wrong for alpha: $al"
fi
if summary_line "$out" alpha | grep -qF "dry-run (needs migration: user@peer)"; then
  pass "summary names the peer as the lagging side"
else
  fail "alpha summary wrong: '$(summary_line "$out" alpha)'"
fi
# (d) neither side migrated: legacy on both, both named.
bl=$(unison_line "$out" beta)
if grep -qF "env UNISON=$H/.unison unison vera-sync" <<< "$bl" && ! grep -qF -- "-servercmd" <<< "$bl"; then
  pass "neither side migrated: legacy unison directory on both sides"
else
  fail "neither-migrated placement wrong for beta: $bl"
fi
if summary_line "$out" beta | grep -qF "dry-run (needs migration: local, user@peer)"; then
  pass "summary names both lagging sides"
else
  fail "beta summary wrong: '$(summary_line "$out" beta)'"
fi
if grep -qF "skipped: remote not relocated" <<< "$out" || grep -qF "Refusing" <<< "$out"; then
  fail "a one-sided migration was refused (refusals are Stage D)"
else
  pass "no refusal for any combination"
fi
[ "$rc" -eq 0 ] && pass "exit 0 with un-migrated sides" || fail "exit $rc with un-migrated sides"
if grep -qF "WARNING: 'alpha' is not migrated on: user@peer." <<< "$out" \
   && grep -qF "WARNING: 'beta' is not migrated on: local, user@peer." <<< "$out" \
   && [ "$(grep -cF "Run 'vera migrate-state'" <<< "$out")" -eq 2 ]; then
  pass "a top-of-sync warning per un-migrated container names the sides and vera migrate-state"
else
  fail "top-of-sync warnings missing or wrong"
  grep -F WARNING <<< "$out"
fi
if grep -qF "until it is migrated?" <<< "$out"; then
  fail "prompted with non-TTY stdin"
else
  pass "non-TTY stdin: warning printed, no prompt, sync proceeds"
fi

#############################################################################
# 3. The v2.2.0 half-migration refusal is now a fallback: an empty state dir
#    with a prior sync and legacy archives syncs against the legacy
#    directory, warning, rather than refusing.
#############################################################################
mv "$H/.mounts/alpha/.unison/ar0000alpha" "$TEST_DIR/parked_ar"
out=$(MOCK_SSH_REPLY="1 1 0" run_sync -E -r user@peer)
if grep -qF "skipped: half-migrated state dir" <<< "$out"; then
  fail "the half-migrated case still refuses"
else
  pass "empty state dir + cached tuple + legacy archives: no refusal"
fi
if grep -qF "env UNISON=$H/.unison unison vera-sync" <<< "$(unison_line "$out" alpha)"; then
  pass "it syncs against the legacy archives that exist, not the empty state dir"
else
  fail "half-migrated fallback used the wrong state dir: $(unison_line "$out" alpha)"
fi
if grep -qF "vera migrate-state" <<< "$out" && summary_line "$out" alpha | grep -qF "needs migration: local"; then
  pass "the fallback warns with 'vera migrate-state' and annotates the summary"
else
  fail "fallback warning/annotation missing"
fi
mv "$TEST_DIR/parked_ar" "$H/.mounts/alpha/.unison/ar0000alpha"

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

#############################################################################
# 4b. A missing cached tuple is not proof of a first sync. With B1 every
#     mounted container has a state directory, so trusting the record's
#     absence would send an un-migrated container whose record went missing
#     (deleted ~/.vera-sync, an unrestored home, a hub that only ever
#     responded) to an EMPTY archive set -- resurrected deletions. A legacy
#     ar* whose header names the container's root counts as a prior sync, on
#     each side.
#############################################################################
# Header layout as measured against real unison: line 1 format, line 2 roots.
write_ar() {  # <file> <own root> <other root>
  printf 'Unison archive format 23\nArchive for root //thishost/%s synchronizing roots //thishost/%s, //peer/%s\n\001\002\003' \
    "$2" "$2" "$3" > "$1"
}
ALPHA_ROOT=$(cd -P "$H/alpha" && pwd -P)
BETA_ROOT=$(cd -P "$H/beta" && pwd -P)
mv "$H/.mounts/alpha/.unison/ar0000alpha" "$TEST_DIR/parked_ar"
mv "$H/.vera-sync/last-sync.alpha" "$TEST_DIR/parked_cache"

# (a) local: record missing, legacy archive names alpha -> stay on legacy.
write_ar "$H/.unison/ar1111alpha" "$ALPHA_ROOT" "/home/peer/alpha"
out=$(MOCK_SSH_REPLY="1 1 0 0 0" run_sync -E -r user@peer)
if grep -qF "env UNISON=$H/.unison unison vera-sync" <<< "$(unison_line "$out" alpha)" \
   && summary_line "$out" alpha | grep -qF "needs migration: local"; then
  pass "record missing + a legacy ar* naming the container: falls back to the legacy dir, not the empty state dir"
else
  fail "record missing sent an un-migrated container to its empty state dir: $(unison_line "$out" alpha)"
fi
rm "$H/.unison/ar1111alpha"

# (b) local: a legacy archive of a DIFFERENT container does not block a new one.
write_ar "$H/.unison/ar2222beta" "$BETA_ROOT" "/home/peer/beta"
out=$(MOCK_SSH_REPLY="1 1 0 0 0" run_sync -E -r user@peer)
if grep -qF "env UNISON=$STATE_ALPHA unison vera-sync" <<< "$(unison_line "$out" alpha)"; then
  pass "another container's legacy ar* does not stop a new container going straight to its state dir"
else
  fail "a new container was held on the legacy dir by another container's archive: $(unison_line "$out" alpha)"
fi
rm "$H/.unison/ar2222beta"
mv "$TEST_DIR/parked_ar" "$H/.mounts/alpha/.unison/ar0000alpha"

# (c) remote: record missing, peer's legacy dir holds alpha's archive
#     (probe field 5) -> the peer keeps its default, no -servercmd.
out=$(MOCK_SSH_REPLY="1 0 3 0 1" run_sync -E -r user@peer)
al=$(unison_line "$out" alpha)
if ! grep -qF -- "-servercmd" <<< "$al" && summary_line "$out" alpha | grep -qF "needs migration: user@peer"; then
  pass "record missing + peer legacy ar* of the container: peer is not dictated an empty state dir"
else
  fail "peer with a legacy archive was dictated its empty state dir: $al"
fi
out=$(MOCK_SSH_REPLY="1 0 3 0 0" run_sync -E -r user@peer)
if grep -qF -- "-servercmd" <<< "$(unison_line "$out" alpha)"; then
  pass "record missing + no legacy ar* of the container on the peer: a first sync, dictated"
else
  fail "a genuine first sync was not dictated to the peer"
fi
out=$(MOCK_SSH_REPLY="1 0 3 0 7" run_sync -E -r user@peer)
summary_line "$out" alpha | grep -qF "skipped: remote state probe failed" \
  && pass "an invalid field 5 is an unreadable probe" \
  || fail "invalid field 5 accepted: '$(summary_line "$out" alpha)'"
mv "$TEST_DIR/parked_cache" "$H/.vera-sync/last-sync.alpha"

# (d) The probe's remote script itself. The ssh mocks above match strings and
#     never run them, so execute the real command under /bin/sh with a fake
#     peer home, as the peer's shell would.
PEER_H="$TEST_DIR/peerhome"
mkdir -p "$PEER_H/.unison" "$PEER_H/m/alpha/alpha" "$PEER_H/m/alpha/.unison" "$PEER_H/m/beta/beta"
ln -s "$PEER_H/m/alpha/alpha" "$PEER_H/alpha"
ln -s "$PEER_H/m/beta/beta" "$PEER_H/beta"
P_ALPHA=$(cd -P "$PEER_H/alpha" && pwd -P)
write_ar "$PEER_H/.unison/ar3333" "$P_ALPHA" "/elsewhere/alpha"
: > "$PEER_H/.unison/ar4444empty"
EVAL_BIN="$TEST_DIR/evalbin"; mkdir -p "$EVAL_BIN"
cat > "$EVAL_BIN/ssh" <<MOCK4
#!/usr/bin/env bash
cmd=""; for cmd; do :; done
HOME="$PEER_H" exec /bin/sh -c "\$cmd"
MOCK4
chmod +x "$EVAL_BIN/ssh"
probe_of() { PATH="$EVAL_BIN:$PATH" bash -c "source lib/common.sh; remote_state_probe peer '$1'"; }
pa=$(probe_of alpha); pb=$(probe_of beta)
if [ "$pa" = "1 0 2 0 1" ] && [ "$pb" = "0 0 2 0 0" ]; then
  pass "the real probe script reports field 5 by header: alpha '$pa', beta '$pb'"
else
  fail "real probe script: alpha '$pa' (want '1 0 2 0 1'), beta '$pb' (want '0 0 2 0 0')"
fi

#############################################################################
# 5. Probe failure, and -X. A failed probe leaves the peer's archive location
#    unknown, so the container is skipped rather than guessed at. -X bypasses
#    the probe and keeps the v2.2.0 rule: dictate iff this side is relocated.
#############################################################################
out=$(MOCK_SSH_REPLY="garbage" run_sync -E -r user@peer)
rc=$?
if summary_line "$out" alpha | grep -qF "skipped: remote state probe failed" \
   && [ -z "$(unison_line "$out" alpha)" ]; then
  pass "an unreadable peer probe skips the container"
else
  fail "probe failure did not skip alpha"
  echo "$out"
fi
[ "$rc" -ne 0 ] && pass "a probe failure makes the run exit non-zero ($rc)" || fail "probe failure exited 0"
out=$(MOCK_SSH_REPLY="garbage" run_sync -E -X -r user@peer)
if grep -qF -- "-servercmd" <<< "$(unison_line "$out" alpha)" \
   && ! grep -qF -- "-servercmd" <<< "$(unison_line "$out" beta)" \
   && ! grep -qF "probe failed" <<< "$out"; then
  pass "-X skips the probe and dictates only for the locally relocated container"
else
  fail "-X placement wrong"
  grep -F 'Would run' <<< "$out"
fi

#############################################################################
# 5c. An interrupted `vera migrate-state`. While a staging
#     directory exists the state directory may hold only part of a pair, so
#     the container is skipped -- on either side -- and the run exits
#     non-zero; other containers still sync. A three-field probe reply (no
#     staging field) still reads as not migrating.
#############################################################################
mkdir -p "$H/.mounts/alpha/.unison/.migrate-staging"
out=$(MOCK_SSH_REPLY="1 1 0 0" run_sync -E -r user@peer); rc=$?
if summary_line "$out" alpha | grep -qF "skipped: migration in progress" \
   && [ -z "$(unison_line "$out" alpha)" ] \
   && grep -qF "vera migrate-state -c alpha" <<< "$out" \
   && [ -n "$(unison_line "$out" beta)" ]; then
  pass "a local staging directory skips the container, names the re-run, and beta still syncs"
else
  fail "local staging guard did not skip alpha"
  echo "$out"
fi
[ "$rc" -ne 0 ] && pass "a local migration in progress exits non-zero ($rc)" || fail "local migration in progress exited 0"
rmdir "$H/.mounts/alpha/.unison/.migrate-staging"

out=$(MOCK_SSH_REPLY="1 1 0 1" run_sync -E -r user@peer); rc=$?
if summary_line "$out" alpha | grep -qF "skipped: remote migration in progress" \
   && [ -z "$(unison_line "$out" alpha)" ] && [ "$rc" -ne 0 ]; then
  pass "a peer staging directory (probe field 4) skips the container, exit non-zero"
else
  fail "remote staging guard did not skip alpha (rc=$rc)"
  echo "$out"
fi
out=$(MOCK_SSH_REPLY="1 1 0" run_sync -E -r user@peer)
if grep -qF "env UNISON=$STATE_ALPHA unison vera-sync" <<< "$out"; then
  pass "a three-field probe reply still reads as not migrating"
else
  fail "three-field probe reply no longer accepted"
fi

#############################################################################
# 5b. The skip offer, on a real terminal (expect). Default proceeds; y skips
#     as `skipped: needs migration` without touching the exit status; -i
#     merges it into the one Proceed prompt; -q still shows it.
#############################################################################
if command -v expect >/dev/null 2>&1; then
  # run_tty <answer> <sync args...>: answers every [y/N] prompt with <answer>.
  cat > "$TEST_DIR/tty.exp" <<'EXP'
set timeout 20
log_user 1
spawn -noecho {*}$argv
expect {
  -re {\[y/N\] $} { send "$env(ANS)\r"; exp_continue }
  eof
}
lassign [wait] pid spawnid os rc
puts "EXPECT_RC=$rc"
EXP
  run_tty() {
    local ans="$1"; shift
    ANS="$ans" MOCK_SSH_REPLY="1 0 4" PATH="$BIN:$PATH" HOME="$H" \
      expect "$TEST_DIR/tty.exp" "$PROJECT_ROOT/bin/sync_volumes.sh" "$@" 2>&1 | tr -d '\r'
  }
  out=$(run_tty "" -E -r user@peer)
  n=$(grep -cF "until it is migrated? [y/N]" <<< "$out")
  if [ "$n" -eq 2 ] && summary_line "$out" alpha | grep -qF "dry-run (needs migration: user@peer)"; then
    pass "on a TTY each un-migrated container is offered a skip; Enter proceeds"
  else
    fail "TTY default: $n prompts; alpha summary '$(summary_line "$out" alpha)'"
    echo "$out"
  fi
  out=$(run_tty y -E -r user@peer)
  if summary_line "$out" alpha | grep -qF "skipped: needs migration" \
     && summary_line "$out" beta | grep -qF "skipped: needs migration" \
     && [ -z "$(unison_line "$out" alpha)" ] \
     && grep -qF "EXPECT_RC=0" <<< "$out"; then
    pass "answering y skips as 'skipped: needs migration' and exits 0"
  else
    fail "answering y did not skip cleanly"
    echo "$out"
  fi
  out=$(run_tty n -E -i -r user@peer)
  n_alpha=$(grep -cE "\[y/N\]" <<< "$(sed -n "/'alpha' is not migrated/,/'beta' is not migrated/p" <<< "$out")")
  if [ "$n_alpha" -eq 1 ] && grep -qF "Proceed with 'alpha' (not migrated on: user@peer)? [y/N]" <<< "$out" \
     && summary_line "$out" alpha | grep -qF "skipped: needs migration"; then
    pass "-i asks exactly one prompt per container, carrying the migration question"
  else
    fail "-i prompt count for alpha is $n_alpha"
    echo "$out"
  fi
  out=$(run_tty "" -E -q -r user@peer)
  if grep -qF "WARNING: 'alpha' is not migrated" <<< "$out" && grep -qF "until it is migrated? [y/N]" <<< "$out"; then
    pass "-q still shows the warning and the skip offer"
  else
    fail "-q suppressed the migration warning or prompt"
    echo "$out"
  fi
else
  fail "expect not found; the TTY prompt tests cannot run"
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

#############################################################################
# 13. `vera diag sync` reports placement by the same rule vera sync acts on
#     It is Stage C's evidence, so an EMPTY state directory -- what
#     `vera mount` now creates for every container -- must not read as
#     relocated, and the peer's placement is its own.
#############################################################################
mkdir -p "$H/.mounts/beta/.unison"   # as vera mount now leaves it: empty
run_diag() {
  PATH="$BIN:$PATH" HOME="$H" "$PROJECT_ROOT/bin/vera_diag.sh" sync "$@" 2>&1 </dev/null
}
out=$(MOCK_SSH_REPLY="1 0 4" run_diag -r user@peer alpha)
if grep -qE "placement +relocated" <<< "$(sed -n '/^Local archives:/,/^$/p' <<< "$out")" \
   && grep -qF "not migrated; run 'vera migrate-state' on user@peer" <<< "$out" \
   && grep -qF -- "- not migrated on user@peer" <<< "$out"; then
  pass "diag: local relocated, peer reported as not migrated on its own"
else
  fail "diag placement wrong for alpha"
  echo "$out"
fi
out=$(MOCK_SSH_REPLY="1 1 0" run_diag -r user@peer beta)
if grep -qF "legacy (plaintext unison directory) -- not migrated" <<< "$(sed -n '/^Local archives:/,/^$/p' <<< "$out")" \
   && grep -qF -- "- not migrated on this node" <<< "$out" \
   && grep -qE "placement +relocated" <<< "$(sed -n '/^Remote archives/,/^$/p' <<< "$out")"; then
  pass "diag: an empty state dir is not 'relocated'; a migrated peer is"
else
  fail "diag placement wrong for beta"
  echo "$out"
fi
rmdir "$H/.mounts/beta/.unison"

if [ "$FAILED" -eq 0 ]; then
  echo "Test passed: state relocation: per-side placement, no refusal before Stage D, archive contained."
  exit 0
fi
echo "Test FAILED"
exit 1
