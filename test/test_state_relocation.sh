#!/usr/bin/env bash
# Test script for internal-sibling unison state relocation.
#
# COVERS: sync.state-relocation
# COVERS: safety.no-plaintext-state-fallback
#
# The archives (ar*/fp*) hold a complete plaintext index of every synced
# container's tree -- `strings` on one archive recovered 6,673 filenames from a
# 53 GB encrypted container -- and unison cannot be told to do without them.
# Relocation is the only mitigation that keeps sync working, and the placement
# is internal-sibling: inside the container, above the replica root, so unison
# never traverses it and containment is structural rather than an ignore.
#
# Placement is decided PER SIDE, and since v3.0.0 every
# side that is not relocated is REFUSED (the lock close):
# a side is relocated when its state directory holds an archive, or on a
# first sync (the state directory exists and no legacy ar* names the
# container); a side whose archive is still in its default unison directory
# is lagging, and the pair is refused naming every lagging side and
# `vera clean`; a missing state directory, here or on the peer, is refused
# outright as a container not fully initialized. No prompt, no fallback, no local bypass (--allow-unvaulted-peer
# covers only the remote half). Placement reads archive contents only -- the last-sync
# record is never consulted (docs/spec.md Decision 2026-12-03). The
# assertions that matter most are the refusals in both directions, the
# first-sync and new-pairing cases that must NOT refuse, record
# independence, and the channel sweep (a remote channel left probing the
# peer for $UNISON reports one directory while unison writes to another).

# Runs entirely against a synthetic $HOME with PATH-injected dscl / veracrypt /
# ssh / unison mocks and --dry-run (print, do not execute). No sudo, no network, no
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
# beta: mounted, LAGGING -- an empty state dir (as `vera mount` leaves it)
# while a legacy ar* naming its root is still in ~/.unison (written below).
mkdir -p "$H/.mounts/beta/beta" "$H/.mounts/beta/.unison"
ln -s "$H/.mounts/beta/beta" "$H/beta"
# gamma: a container that is not mounted -- the symlink dangles.
ln -s "$H/.mounts/gamma/gamma" "$H/gamma"
# plaindir: what every `-d` additional directory is.
mkdir -p "$H/plaindir"
# A legacy plaintext archive that names no container here (no header).
: > "$H/.unison/ar9999legacy"
# Header layout as measured against real unison: line 1 format, line 2 roots.
write_ar() {  # <file> <own root> <other root>
  printf 'Unison archive format 23\nArchive for root //thishost/%s synchronizing roots //thishost/%s, //peer/%s\n\001\002\003' \
    "$2" "$2" "$3" > "$1"
}
ALPHA_ROOT=$(cd -P "$H/alpha" && pwd -P)
BETA_ROOT=$(cd -P "$H/beta" && pwd -P)
write_ar "$H/.unison/ar5555beta" "$BETA_ROOT" "/home/peer/beta"
# Sync records. Placement never reads them; section 14 proves it.
echo "canonical_local_root=$H/alpha" > "$H/.vera-sync/last-sync.alpha"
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
    [ "\${MOCK_VAULT:-0}" = 1 ] && echo "3 /Users/test/vera-state 256M $H/.mounts/vera-state"
    ;;
  *) exit 0 ;;
esac
MOCK

# unison mock: only -version is ever reached (--dry-run prints the command instead of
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
  # --plain-peer probe: MOCK_KIND (default dir), no vault.
  # MOCK_NO_VC=1: the peer does not run veracrypt. With no vault the
  # --plain-peer runs below need --allow-unvaulted-peer, the lock close's
  # one remote bypass.
  *"vk=other"*) echo "\${MOCK_KIND:-dir} none 0 0 0"; exit 0 ;;
  *"command -v veracrypt"*) [ "\${MOCK_NO_VC:-0}" = 1 ] && exit 1; exit 0 ;;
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

# The unison line for one container, from --dry-run output.
unison_line() { grep -F "Would run" <<< "$1" | grep -F "$H/$2 " || true; }
# The summary line for one container.
summary_line() { sed -n '/^Per-repository outcomes:/,$p' <<< "$1" | grep -E "  $2\$" || true; }

STATE_ALPHA="$H/alpha/../.unison"

#############################################################################
# 1. Adoption by presence, and the dictated value reaching both sides.
#############################################################################
out=$(MOCK_SSH_REPLY="1 1 0" run_sync --dry-run -r user@peer)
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
# 2. Per-side placement under the lock close. alpha =
#    local relocated; beta = local lagging (empty state dir, a legacy ar*
#    naming it). Probe replies: "1 1 0" = peer relocated; "1 0 4 0 1" = peer
#    lagging (field 5); "1 0 4 0 0" = peer first sync (state dir present and
#    empty, no legacy ar* of the container); "0 0 4 0 0" = no state dir.
#############################################################################
# (a) local relocated + peer relocated: section 1's run -- state dirs on both.
if summary_line "$out" alpha | grep -qE "  dry-run +alpha$"; then
  pass "relocated on both sides: syncs, no refusal"
else
  fail "alpha summary wrong with both sides relocated: '$(summary_line "$out" alpha)'"
fi
# (b) local LAGGING + peer relocated: refused, naming `local`. (The v2.2.0
#     hole's intent -- a migrated peer is dictated whatever this side is --
#     is checked in (e) with this side on a first sync.)
if summary_line "$out" beta | grep -qF "refused: plaintext unison state (local)" \
   && [ -z "$(unison_line "$out" beta)" ] \
   && grep -qF "Refusing 'beta': its unison state is still in a plaintext unison directory on: local." <<< "$out"; then
  pass "local lagging + peer relocated: refused, naming 'local'; no unison run"
else
  fail "local lagging not refused: '$(summary_line "$out" beta)' $(unison_line "$out" beta)"
fi
out=$(MOCK_SSH_REPLY="1 0 4 0 1" run_sync --dry-run -r user@peer)
rc=$?
# (c) local relocated + peer LAGGING: refused, naming the host.
if summary_line "$out" alpha | grep -qF "refused: plaintext unison state (user@peer)" \
   && [ -z "$(unison_line "$out" alpha)" ] \
   && grep -qF "Refusing 'alpha': its unison state is still in a plaintext unison directory on: user@peer." <<< "$out"; then
  pass "local relocated + peer lagging: refused, naming the host; no unison run"
else
  fail "peer lagging not refused: '$(summary_line "$out" alpha)' $(unison_line "$out" alpha)"
fi
# (d) neither side relocated: one refusal names both.
if summary_line "$out" beta | grep -qF "refused: plaintext unison state (local, user@peer)"; then
  pass "neither side relocated: one refusal names both lagging sides"
else
  fail "beta summary wrong: '$(summary_line "$out" beta)'"
fi
[ "$rc" -ne 0 ] && pass "refusals make the run exit non-zero ($rc)" || fail "exit 0 with refused containers"
if [ "$(grep -cF "Run 'vera clean' on each listed node to remove that plaintext state; the next sync starts fresh." <<< "$out")" -eq 2 ]; then
  pass "each refusal names 'vera clean' and says the next sync starts fresh"
else
  fail "refusal remedy missing"; grep -F WARNING <<< "$out"
fi
if grep -qF "[y/N]" <<< "$out"; then
  fail "a refusal prompted"
else
  pass "no prompt: the skip offer is gone"
fi

# (e) the v2.2.0 hole, under the lock close: this side on a FIRST sync (its
#     state dir empty, no legacy ar* naming it) and the peer relocated -- the
#     peer must still be dictated its state dir. And the mirror: this side
#     relocated, the peer on a first sync.
mv "$H/.mounts/alpha/.unison/ar0000alpha" "$TEST_DIR/parked_ar"
out=$(MOCK_SSH_REPLY="1 1 0 0 0" run_sync --dry-run -r user@peer)
al=$(unison_line "$out" alpha)
if grep -qF "env UNISON=$STATE_ALPHA unison vera-sync" <<< "$al" && grep -qF -- "-servercmd" <<< "$al"; then
  pass "local first sync + peer relocated: both placed in their state dirs (-servercmd dictated)"
else
  fail "peer migrated but not dictated -- the peer would re-fingerprint from an empty ~/.unison: $al"
fi
mv "$TEST_DIR/parked_ar" "$H/.mounts/alpha/.unison/ar0000alpha"
out=$(MOCK_SSH_REPLY="1 0 4 0 0" run_sync --dry-run -r user@peer)
al=$(unison_line "$out" alpha)
if grep -qF "env UNISON=$STATE_ALPHA unison vera-sync" <<< "$al" && grep -qF -- "-servercmd" <<< "$al"; then
  pass "local relocated + peer first sync: the peer is dictated its (empty) state dir"
else
  fail "peer first sync not dictated: $al"
fi

#############################################################################
# 2b. A peer with NO state directory is refused, naming the host -- unison
#     creating the directory there is the failure now, not the fix.
#############################################################################
out=$(MOCK_SSH_REPLY="0 0 4 0 0" run_sync --dry-run -r user@peer); rc=$?
if summary_line "$out" alpha | grep -qF "refused: no state directory on user@peer" \
   && [ -z "$(unison_line "$out" alpha)" ] \
   && grep -qF "Refusing 'alpha': user@peer has no unison state directory for it" <<< "$out" \
   && grep -qF "On user@peer, container alpha not fully initialized. unmount and remount using vera mount" <<< "$out" \
   && [ "$rc" -ne 0 ]; then
  pass "peer with no state directory: refused, naming the host and the remount"
else
  fail "peer with no state directory not refused (rc=$rc)"; echo "$out"
fi
out=$(MOCK_SSH_REPLY="0 0 4 0 1" run_sync --dry-run -r user@peer)
summary_line "$out" alpha | grep -qF "refused: no state directory on user@peer" \
  && pass "no peer state dir wins over a peer legacy archive (the directory is the first remedy)" \
  || fail "no-state-dir + legacy peer: '$(summary_line "$out" alpha)'"

#############################################################################
# 3. The half-migrated case is REFUSED again (v2.2.0 refused it, v2.3.0
#    fell back to the legacy dir with a warning): an empty state dir while a
#    legacy ar* names the container.
#############################################################################
mv "$H/.mounts/alpha/.unison/ar0000alpha" "$TEST_DIR/parked_ar"
write_ar "$H/.unison/ar1111alpha" "$ALPHA_ROOT" "/home/peer/alpha"
out=$(MOCK_SSH_REPLY="1 1 0" run_sync --dry-run -r user@peer)
if summary_line "$out" alpha | grep -qF "refused: plaintext unison state (local)" \
   && [ -z "$(unison_line "$out" alpha)" ]; then
  pass "empty state dir + a legacy ar* naming the container: refused, nothing run"
else
  fail "half-migrated container not refused: $(unison_line "$out" alpha)"
fi
rm "$H/.unison/ar1111alpha"
mv "$TEST_DIR/parked_ar" "$H/.mounts/alpha/.unison/ar0000alpha"

#############################################################################
# 3b. A container with NO local state directory is refused at once as not
#     fully initialized, naming the remount (`vera mount` creates it), and
#     vera sync still creates nothing.
#############################################################################
mv "$H/.mounts/beta/.unison" "$TEST_DIR/parked_beta_state"
out=$(MOCK_SSH_REPLY="1 1 0" run_sync --dry-run -r user@peer); rc=$?
if summary_line "$out" beta | grep -qE "refused: no state directory +beta$" \
   && [ -z "$(unison_line "$out" beta)" ] \
   && grep -qF "container beta not fully initialized. unmount and remount using vera mount" <<< "$out" \
   && [ "$rc" -ne 0 ]; then
  pass "missing local state dir: refused as not fully initialized, naming the remount"
else
  fail "missing local state dir not refused (rc=$rc)"; echo "$out"
fi
if [ -e "$H/.mounts/beta/.unison" ]; then
  fail "vera sync created a state directory (that is mount's job)"
else
  pass "vera sync creates no state directory"
fi
mv "$TEST_DIR/parked_beta_state" "$H/.mounts/beta/.unison"

#############################################################################
# 4. First sync of a brand-new container proceeds, by construction: a
#    container created by `vera create` has an empty state dir on both sides,
#    no legacy ar* naming it anywhere, and no record.
#############################################################################
mv "$H/.mounts/alpha/.unison/ar0000alpha" "$TEST_DIR/parked_ar"
mv "$H/.vera-sync/last-sync.alpha" "$TEST_DIR/parked_cache"
out=$(MOCK_SSH_REPLY="1 0 2 0 0" run_sync --dry-run -r user@peer)
al=$(unison_line "$out" alpha)
if grep -qF "env UNISON=$STATE_ALPHA unison vera-sync" <<< "$al" && grep -qF -- "-servercmd" <<< "$al" \
   && ! grep -qF "Refusing 'alpha'" <<< "$out"; then
  pass "a brand-new container's first sync proceeds into the state dirs on both sides"
else
  fail "new container did not adopt the in-container state dirs: $al"
fi
mv "$TEST_DIR/parked_cache" "$H/.vera-sync/last-sync.alpha"
mv "$TEST_DIR/parked_ar" "$H/.mounts/alpha/.unison/ar0000alpha"

#############################################################################
# 4b. A missing record is not proof of a first sync, and its presence is not
#     proof of a prior one: only an archive is. A legacy ar* whose header
#     names the container's root is a prior sync, on each side.
#############################################################################
mv "$H/.mounts/alpha/.unison/ar0000alpha" "$TEST_DIR/parked_ar"
mv "$H/.vera-sync/last-sync.alpha" "$TEST_DIR/parked_cache"

# (a) local: record missing, legacy archive names alpha -> lagging, refused.
write_ar "$H/.unison/ar1111alpha" "$ALPHA_ROOT" "/home/peer/alpha"
out=$(MOCK_SSH_REPLY="1 1 0 0 0" run_sync --dry-run -r user@peer)
if [ -z "$(unison_line "$out" alpha)" ] \
   && summary_line "$out" alpha | grep -qF "refused: plaintext unison state (local)"; then
  pass "record missing + a legacy ar* naming the container: refused, not sent to the empty state dir"
else
  fail "record missing sent an un-migrated container to its empty state dir: $(unison_line "$out" alpha)"
fi
rm "$H/.unison/ar1111alpha"

# (b) local: a legacy archive of a DIFFERENT container does not block a new one.
write_ar "$H/.unison/ar2222beta" "$BETA_ROOT" "/home/peer/beta"
out=$(MOCK_SSH_REPLY="1 1 0 0 0" run_sync --dry-run -r user@peer)
if grep -qF "env UNISON=$STATE_ALPHA unison vera-sync" <<< "$(unison_line "$out" alpha)"; then
  pass "another container's legacy ar* does not stop a new container going straight to its state dir"
else
  fail "a new container was held back by another container's archive: $(unison_line "$out" alpha)"
fi
rm "$H/.unison/ar2222beta"
mv "$TEST_DIR/parked_ar" "$H/.mounts/alpha/.unison/ar0000alpha"

# (c) remote: record missing, peer's legacy dir holds alpha's archive
#     (probe field 5) -> refused, naming the host.
out=$(MOCK_SSH_REPLY="1 0 3 0 1" run_sync --dry-run -r user@peer)
if [ -z "$(unison_line "$out" alpha)" ] && summary_line "$out" alpha | grep -qF "refused: plaintext unison state (user@peer)"; then
  pass "record missing + peer legacy ar* of the container: refused, the peer is not dictated an empty state dir"
else
  fail "peer with a legacy archive was not refused: $(unison_line "$out" alpha)"
fi
out=$(MOCK_SSH_REPLY="1 0 3 0 0" run_sync --dry-run -r user@peer)
if grep -qF -- "-servercmd" <<< "$(unison_line "$out" alpha)"; then
  pass "record missing + no legacy ar* of the container on the peer: a first sync, dictated"
else
  fail "a genuine first sync was not dictated to the peer"
fi
out=$(MOCK_SSH_REPLY="1 0 3 0 7" run_sync --dry-run -r user@peer)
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
# 5. Probe failure, and --plain-peer. A failed probe leaves the peer's
#    archive location unknown, so the container is skipped rather than
#    guessed at. --plain-peer declares the peer side plain: no
#    container state probe, and a container state dir is never dictated,
#    whatever this side is. Neither it nor --allow-unvaulted-peer bypasses
#    the local half: a lagging or state-dir-less local side is refused
#    (since v3.0.0).
#############################################################################
out=$(MOCK_SSH_REPLY="garbage" run_sync --dry-run -r user@peer)
rc=$?
if summary_line "$out" alpha | grep -qF "skipped: remote state probe failed" \
   && [ -z "$(unison_line "$out" alpha)" ]; then
  pass "an unreadable peer probe skips the container"
else
  fail "probe failure did not skip alpha"
  echo "$out"
fi
[ "$rc" -ne 0 ] && pass "a probe failure makes the run exit non-zero ($rc)" || fail "probe failure exited 0"
out=$(MOCK_NO_VC=1 MOCK_SSH_REPLY="garbage" run_sync --dry-run --plain-peer alpha --plain-peer beta --allow-unvaulted-peer -r user@peer)
if [ -n "$(unison_line "$out" alpha)" ] \
   && ! grep -qF -- "-servercmd" <<< "$(unison_line "$out" alpha)" \
   && ! grep -qF "probe failed" <<< "$out" && ! grep -qF "ex=1; sc=" "$SSH_LOG"; then
  pass "--plain-peer, peer without veracrypt: no container state probe, nothing dictated (beta: below)"
else
  fail "--plain-peer placement wrong"
  grep -F 'Would run' <<< "$out"
fi
if summary_line "$out" beta | grep -qF "refused: plaintext unison state (local)" \
   && [ -z "$(unison_line "$out" beta)" ]; then
  pass "no local bypass: a lagging local side is still refused"
else
  fail "--plain-peer let a lagging local side sync: '$(summary_line "$out" beta)'"
fi
mv "$H/.mounts/beta/.unison" "$TEST_DIR/parked_beta_state"
out=$(MOCK_NO_VC=1 MOCK_SSH_REPLY="garbage" run_sync --dry-run --plain-peer alpha --plain-peer beta --allow-unvaulted-peer -r user@peer)
if summary_line "$out" beta | grep -qE "refused: no state directory +beta$" \
   && [ -z "$(unison_line "$out" beta)" ]; then
  pass "no local bypass: a missing local state dir is still refused"
else
  fail "--plain-peer let a state-dir-less local side sync: '$(summary_line "$out" beta)'"
fi
mv "$TEST_DIR/parked_beta_state" "$H/.mounts/beta/.unison"

#############################################################################
# 5c. The probe's reserved field 4 set by the peer does not change
#     placement -- alpha syncs from its state dir and the peer is dictated
#     as usual. A three-field probe reply is still accepted.
#############################################################################
out=$(MOCK_SSH_REPLY="1 1 0 1" run_sync --dry-run -r user@peer)
if grep -qF "env UNISON=$STATE_ALPHA unison vera-sync" <<< "$(unison_line "$out" alpha)" \
   && grep -qF -- "-servercmd" <<< "$(unison_line "$out" alpha)"; then
  pass "probe field 4 set by the peer is ignored: alpha synced, peer dictated"
else
  fail "probe field 4 changed alpha's placement"
  echo "$out"
fi
out=$(MOCK_SSH_REPLY="1 1 0" run_sync --dry-run -r user@peer)
if grep -qF "env UNISON=$STATE_ALPHA unison vera-sync" <<< "$out"; then
  pass "a three-field probe reply is still accepted"
else
  fail "three-field probe reply no longer accepted"
fi

#############################################################################
# 5b. No prompt on a real terminal (expect): the v2.3.0 skip offer is gone.
#     A lagging pair is refused on a TTY, under -i (no Proceed prompt is
#     reached for it), and under -q (the refusal still prints), and the run
#     exits non-zero.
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
    ANS="$ans" MOCK_SSH_REPLY="1 0 4 0 1" PATH="$BIN:$PATH" HOME="$H" \
      expect "$TEST_DIR/tty.exp" "$PROJECT_ROOT/bin/sync_volumes.sh" "$@" 2>&1 | tr -d '\r'
  }
  out=$(run_tty "" --dry-run -r user@peer)
  if ! grep -qF "[y/N]" <<< "$out" \
     && summary_line "$out" alpha | grep -qF "refused: plaintext unison state (user@peer)" \
     && ! grep -qF "EXPECT_RC=0" <<< "$out"; then
    pass "on a TTY a lagging pair is refused with no prompt, exit non-zero"
  else
    fail "TTY: prompted or not refused; alpha '$(summary_line "$out" alpha)'"
    echo "$out"
  fi
  out=$(run_tty y --dry-run -i -r user@peer)
  if ! grep -qF "Proceed" <<< "$out" \
     && summary_line "$out" alpha | grep -qF "refused: plaintext unison state (user@peer)" \
     && [ -z "$(unison_line "$out" alpha)" ]; then
    pass "-i: a lagging pair is refused before the Proceed prompt; answering y cannot sync it"
  else
    fail "-i prompted for, or synced, a lagging pair"
    echo "$out"
  fi
  out=$(run_tty "" --dry-run -q -r user@peer)
  if grep -qF "Refusing 'alpha'" <<< "$out" && ! grep -qF "[y/N]" <<< "$out"; then
    pass "-q still shows the refusal"
  else
    fail "-q suppressed the refusal or prompted"
    echo "$out"
  fi
else
  fail "expect not found; the TTY tests cannot run"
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
  # Peer kind probe: MOCK_KIND (default dir, a plain peer for the --plain-peer runs
  # below), no vault.
  *"vk=other"*) echo "\${MOCK_KIND:-dir} none 0 0 0"; exit 0 ;;
  *"command -v veracrypt"*) [ "\${MOCK_NO_VC:-0}" = 1 ] && exit 1; exit 0 ;;
  *"veracrypt --text --list"*) echo "1 /home/peer/volume/alpha 1G /home/peer/.mounts/alpha"; exit 0 ;;
  *"unison -version"*) echo "unison version 2.54.0 (ocaml 5.4.1)"; exit 0 ;;
  *"test -L "*) exit 0 ;;
  *) printf '%s\n' "\${MOCK_SSH_REPLY:-}"; exit 0 ;;
esac
MOCK3
chmod +x "$BIN/ssh"
out=$(printf 'local\n' | MOCK_SSH_REPLY="1 1 0" PATH="$BIN:$PATH" HOME="$H" \
  "$PROJECT_ROOT/bin/sync_volumes.sh" --dry-run -r user@peer -F local 2>&1)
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
out=$(MOCK_NO_VC=1 MOCK_SSH_REPLY="1 1 0" run_sync --dry-run --plain-peer alpha --plain-peer beta --allow-unvaulted-peer -a -r user@peer)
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
out=$(MOCK_NO_VC=1 MOCK_SSH_REPLY="1 1 0" run_sync --dry-run --plain-peer alpha --plain-peer beta --allow-unvaulted-peer -r user@peer)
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
out=$(MOCK_NO_VC=1 MOCK_SSH_REPLY="1 1 0" run_sync --dry-run --plain-peer alpha --plain-peer beta --allow-unvaulted-peer -r user@peer -d gamma)
if [ -e "$H/.mounts/gamma" ]; then
  fail "a plaintext directory was created under an unmounted container"
else
  pass "unmounted container: nothing is created (ENOENT, fails closed)"
fi

#############################################################################
# 10. `-d` plain directories never use a derived state dir. The derivation
#     FAILS OPEN for them -- `..` is applied after the symlink, so for a plain
#     directory it lands back on ~/.unison while reporting itself as
#     relocated. The root-kind gate prevents that. Since v3.0.0 a plain side
#     goes to the node's state vault, and a node with no vault is REFUSED
#     rather than falling back to the plaintext ~/.unison.
#############################################################################
out=$(MOCK_NO_VC=1 MOCK_SSH_REPLY="1 1 0" run_sync --dry-run --plain-peer alpha --plain-peer beta --allow-unvaulted-peer -r user@peer -d plaindir --plain-peer plaindir)
plain_line=$(grep -F "Would run" <<< "$out" | grep -F "/plaindir" || true)
if [ -z "$plain_line" ] \
   && summary_line "$out" plaindir | grep -qF "refused: no state vault" \
   && grep -qF "'vera create --vault'" <<< "$out"; then
  pass "a -d plain directory on a node with no vault is refused, naming 'vera create --vault'"
else
  fail "-d plain directory with no vault: '$(summary_line "$out" plaindir)' $plain_line"
fi
# With a mounted vault: the vault's state dir, never the fail-open derivation.
mkdir -p "$H/.mounts/vera-state/vera-state" "$H/.mounts/vera-state/.unison"
ln -s "$H/.mounts/vera-state/vera-state" "$H/vera-state"
out=$(MOCK_NO_VC=1 MOCK_VAULT=1 MOCK_SSH_REPLY="1 1 0" run_sync --dry-run --plain-peer alpha --plain-peer beta --allow-unvaulted-peer -r user@peer -d plaindir --plain-peer plaindir)
plain_line=$(grep -F "Would run" <<< "$out" | grep -F "/plaindir" || true)
if grep -qF "env UNISON=$H/vera-state/../.unison " <<< "$plain_line"; then
  pass "a -d plain directory with a mounted vault uses the vault's state dir"
else
  fail "-d plain directory got the wrong state dir: $plain_line"
fi
if grep -qF "plaindir/../.unison" <<< "$plain_line"; then
  fail "the fail-open derivation was applied to a plain directory"
fi
rm "$H/vera-state"; rm -rf "$H/.mounts/vera-state"

#############################################################################
# 11. Option B seeding: a container's profile is authoritative, seeded ONCE
#     from the global profile when that is non-empty (so existing
#     customizations are not stranded) and preserved byte-for-byte after.
#############################################################################
printf '# operator profile\nignore = Name Secret\n' > "$H/.unison/vera-sync.prf"
cp "$H/.unison/vera-sync.prf" "$TEST_DIR/seed.expected"
rm -f "$H/.mounts/alpha/.unison/vera-sync.prf"
out=$(MOCK_NO_VC=1 MOCK_SSH_REPLY="1 1 0" run_sync --dry-run --plain-peer alpha --plain-peer beta --allow-unvaulted-peer -r user@peer)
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
out=$(MOCK_NO_VC=1 MOCK_SSH_REPLY="1 1 0" run_sync --dry-run --plain-peer alpha --plain-peer beta --allow-unvaulted-peer -r user@peer)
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
out=$(MOCK_NO_VC=1 MOCK_SSH_REPLY="1 1 0" run_sync --dry-run --plain-peer alpha --plain-peer beta --allow-unvaulted-peer -r user@peer)
if grep -qF "backupdir' resolves outside the container" <<< "$out" \
   && grep -qF "$TEST_DIR/outside-backups" <<< "$out"; then
  pass "a backupdir outside the container warns and names the path"
else
  fail "no warning for a backupdir outside the container"
  echo "$out" | grep -i backup
fi
printf 'log = false\nbackupdir = backups\n' > "$prof"
out=$(MOCK_NO_VC=1 MOCK_SSH_REPLY="1 1 0" run_sync --dry-run --plain-peer alpha --plain-peer beta --allow-unvaulted-peer -r user@peer)
if grep -qF "resolves outside the container" <<< "$out"; then
  fail "a relative backupdir (inside the state dir) warned anyway"
else
  pass "a relative backupdir resolves against the state dir and does not warn"
fi
printf 'log = true\nlogfile = %s/outside.log\n' "$TEST_DIR" > "$prof"
out=$(MOCK_NO_VC=1 MOCK_SSH_REPLY="1 1 0" run_sync --dry-run --plain-peer alpha --plain-peer beta --allow-unvaulted-peer -r user@peer)
if grep -qF "logfile' resolves outside the container" <<< "$out"; then
  pass "re-enabling logging with a logfile outside the container warns"
else
  fail "no warning for a logfile outside the container with log = true"
fi

#############################################################################
# 13. `vera diag sync` reports placement by the same rule vera sync acts on.
#     An EMPTY state directory with a legacy ar* naming the container (beta)
#     is not relocated, a missing one is reported as such, and the peer's
#     placement is its own.
#############################################################################
run_diag() {
  PATH="$BIN:$PATH" HOME="$H" "$PROJECT_ROOT/bin/vera_diag.sh" sync "$@" 2>&1 </dev/null
}
out=$(MOCK_KIND=link MOCK_SSH_REPLY="1 0 4 0 1" run_diag -r user@peer alpha)
if grep -qE "placement +relocated" <<< "$(sed -n '/^Local archives:/,/^$/p' <<< "$out")" \
   && grep -qF "its state on user@peer is still in plaintext; vera sync refuses this container until 'vera clean' runs on user@peer (the next sync starts fresh)" <<< "$out" \
   && grep -qF -- "- plaintext state on user@peer" <<< "$out"; then
  pass "diag: local relocated, peer reported as plaintext state on its own, naming 'vera clean'"
else
  fail "diag placement wrong for alpha"
  echo "$out"
fi
out=$(MOCK_KIND=link MOCK_SSH_REPLY="1 1 0" run_diag -r user@peer beta)
if grep -qF "legacy (plaintext unison directory) -- its state is still in plaintext; vera sync refuses this container until 'vera clean' removes that state" <<< "$(sed -n '/^Local archives:/,/^$/p' <<< "$out")" \
   && grep -qF -- "- plaintext state on this node" <<< "$out" \
   && grep -qF "Run 'vera clean' here; the next sync starts fresh." <<< "$out" \
   && grep -qE "placement +relocated" <<< "$(sed -n '/^Remote archives/,/^$/p' <<< "$out")"; then
  pass "diag: an empty state dir with a legacy ar* is not 'relocated'; a relocated peer is"
else
  fail "diag placement wrong for beta"
  echo "$out"
fi
out=$(MOCK_KIND=link MOCK_SSH_REPLY="0 0 4 0 0" run_diag -r user@peer alpha)
if grep -qF "none -- on user@peer, container alpha not fully initialized (no state directory)" <<< "$out" \
   && grep -qF -- "- On user@peer, container alpha not fully initialized (no state directory), so vera sync refuses it. unmount and remount using vera mount" <<< "$out"; then
  pass "diag: a peer with no state directory is reported as such"
else
  fail "diag: peer with no state dir misreported"; echo "$out"
fi
mv "$H/.mounts/beta/.unison" "$TEST_DIR/parked_beta_state"
out=$(MOCK_SSH_REPLY="1 1 0" run_diag -r user@peer beta)
if grep -qF "none -- container beta not fully initialized (no state directory); vera sync refuses it until it is unmounted and remounted using vera mount" <<< "$(sed -n '/^Local archives:/,/^$/p' <<< "$out")" \
   && grep -qF -- "- container beta not fully initialized on this node (no state directory), so vera sync refuses it. unmount and remount using vera mount" <<< "$out"; then
  pass "diag: a missing local state directory is reported as such"
else
  fail "diag: missing local state dir misreported"; echo "$out"
fi
mv "$TEST_DIR/parked_beta_state" "$H/.mounts/beta/.unison"

#############################################################################
# 14. Record independence (docs/spec.md Decision 2026-12-03): placement reads
#     archive contents only. Deleting or planting ~/.vera-sync/last-sync.<name>
#     changes neither side's placement -- checked on the functions directly
#     and through a sync run. The sharpest case is the first sync with a
#     record present and unrelated archives in ~/.unison, which v2.3.0 sent
#     to the legacy dir.
#############################################################################
REC="$H/.vera-sync/last-sync.alpha"
cp "$REC" "$TEST_DIR/rec.alpha"
csr() {  # <name> -> container_state_relocated's rc
  PATH="$BIN:$PATH" HOME="$H" bash -c 'source lib/common.sh; container_state_relocated "$1"; echo $?' _ "$1"
}
psr() {  # <probe reply> -> peer_state_relocated's rc
  PATH="$BIN:$PATH" HOME="$H" bash -c 'source lib/common.sh; peer_state_relocated alpha "$1"; echo $?' _ "$1"
}
rec_state() {  # present | absent | planted
  case "$1" in
    present) cp "$TEST_DIR/rec.alpha" "$REC" ;;
    absent)  rm -f "$REC" ;;
    planted) printf 'canonical_local_root=%s\ncanonical_remote_spec=ssh://user@elsewhere:22/alpha\n' "$H/alpha" > "$REC" ;;
  esac
}
# Local: relocated (archive in state dir), first sync (empty state dir, no
# legacy ar* naming it), lagging (a legacy ar* naming it), no state dir.
local_rcs() {
  local r=""
  r="$r $(csr alpha)"
  mv "$H/.mounts/alpha/.unison/ar0000alpha" "$TEST_DIR/parked_ar"
  r="$r $(csr alpha)"
  write_ar "$H/.unison/ar1111alpha" "$ALPHA_ROOT" "/home/peer/alpha"
  r="$r $(csr alpha)"
  rm "$H/.unison/ar1111alpha"
  mv "$H/.mounts/alpha/.unison" "$TEST_DIR/parked_alpha_state"
  r="$r $(csr alpha)"
  mv "$TEST_DIR/parked_alpha_state" "$H/.mounts/alpha/.unison"
  mv "$TEST_DIR/parked_ar" "$H/.mounts/alpha/.unison/ar0000alpha"
  echo "$r"
}
peer_rcs() {
  echo "$(psr "1 1 0 0 0") $(psr "1 0 3 0 0") $(psr "1 0 3 0 1") $(psr "0 0 3 0 0")"
}
rec_ok=true
for st in present absent planted; do
  rec_state "$st"
  l=$(local_rcs); p=$(peer_rcs)
  if [ "$l" != " 0 0 1 2" ] || [ "$p" != "0 0 1 4" ]; then
    rec_ok=false
    fail "record $st: container_state_relocated '$l' (want ' 0 0 1 2'), peer_state_relocated '$p' (want '0 0 1 4')"
  fi
done
$rec_ok && pass "functions: relocated/first-sync/lagging/no-dir answers identical with the record present, absent and planted"

# Through a sync run: first sync on both sides, unrelated ar* in ~/.unison.
mv "$H/.mounts/alpha/.unison/ar0000alpha" "$TEST_DIR/parked_ar"
lines=""
for st in present absent planted; do
  rec_state "$st"
  out=$(MOCK_SSH_REPLY="1 0 3 0 0" run_sync --dry-run -r user@peer)
  lines="$lines
$st|$(unison_line "$out" alpha | sed 's/.*Would run: //')|$(summary_line "$out" alpha | sed 's/^ *//')"
done
mv "$TEST_DIR/parked_ar" "$H/.mounts/alpha/.unison/ar0000alpha"
n_distinct=$(printf '%s\n' "$lines" | sed '/^$/d' | cut -d'|' -f2- | sort -u | wc -l | tr -d ' ')
if [ "$n_distinct" -eq 1 ] \
   && grep -qF "env UNISON=$STATE_ALPHA unison vera-sync" <<< "$lines" \
   && grep -qF -- "-servercmd" <<< "$lines"; then
  pass "sync: the record present, deleted or planted gives the same placement (state dirs, dictated)"
else
  fail "sync placement depends on the record:$lines"
fi
rec_state present

#############################################################################
# 15. First sync of a NEW pairing for a container that has synced to another
#     target before: the record names the other target, the new peer's state
#     dir exists and is empty, and no legacy ar* names the container on
#     either side. It proceeds into the state dirs, local and peer -- with
#     this side's state dir empty, and with it holding the other pairing's
#     archive. (A record-gated discriminator refused this.)
#############################################################################
printf 'canonical_local_root=%s\ncanonical_remote_spec=ssh://user@other:22/alpha\n' "$H/alpha" > "$REC"
for variant in other-archive empty; do
  [ "$variant" = empty ] && mv "$H/.mounts/alpha/.unison/ar0000alpha" "$TEST_DIR/parked_ar"
  out=$(MOCK_SSH_REPLY="1 0 2 0 0" run_sync --dry-run -r user@peer)
  al=$(unison_line "$out" alpha)
  if grep -qF "env UNISON=$STATE_ALPHA unison vera-sync" <<< "$al" && grep -qF -- "-servercmd" <<< "$al" \
     && summary_line "$out" alpha | grep -qE "  dry-run +alpha$"; then
    pass "new pairing ($variant local state dir): proceeds into the state dirs on both sides"
  else
    fail "new pairing ($variant local state dir) refused or misplaced: '$(summary_line "$out" alpha)' $al"
  fi
  [ "$variant" = empty ] && mv "$TEST_DIR/parked_ar" "$H/.mounts/alpha/.unison/ar0000alpha"
done
rec_state present
if [ "$FAILED" -eq 0 ]; then
  echo "Test passed: state relocation: per-side placement, lock close refusals, archive contained."
  exit 0
fi
echo "Test FAILED"
exit 1
