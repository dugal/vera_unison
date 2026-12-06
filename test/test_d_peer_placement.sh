#!/usr/bin/env bash
# Test script: a `-d` initiator decides the PEER's unison state
# placement when the peer's root for the name is a container.
#
# COVERS: sync.state-relocation
# COVERS: sync.supported-pairings
# COVERS: sync.additional-dirs
#
# Placement is per side. Before v2.4.0 the remote half ran only for container
# repos, so `vera sync -d <name>` never dictated $UNISON; a peer that had
# kept its archive for the pair in its container
# was sent to its default unison directory, found no archive, and unison
# failed "inconsistent state" (rc=3; a-onedrive, three times). Option B: when
# the peer's root is a container -- the name is in its veracrypt mounted list
# AND its $HOME/<name> is a resolving symlink -- the peer is probed and
# dictated exactly as for a container pair.
#
# Runs against a synthetic $HOME with PATH-injected dscl / veracrypt / ssh /
# unison mocks and --dry-run (print, do not execute). No sudo, no network, no real
# containers, no real ~/.unison. The ssh mock pattern-matches the command
# string and never evaluates it, so it proves what is ASKED of the peer and
# what -servercmd is SENT -- not that a live responder honors it (that needs
# a live peer).
#
# The lock close: this node has a mounted state vault, so its plain
# side is placed in the vault, and the peer has one too unless a scenario is
# about the peer's vault. A side that is not relocated -- a lagging peer, a
# peer with no state directory, a plain side on a node with no vault -- is
# REFUSED rather than synced against plaintext state, and placement never
# reads the ~/.vera-sync record.

set -u

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1

FAILED=0
fail() { echo "Test failed: $*"; FAILED=1; }
pass() { echo "  ok: $*"; }

TEST_DIR=$(mktemp -d /tmp/vu099_test.XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
BIN="$TEST_DIR/bin"
SSH_LOG="$TEST_DIR/ssh.log"
mkdir -p "$H/.unison" "$H/.vera-sync" "$BIN"

# onedrive: a plain local directory synced with -d into a peer container.
mkdir -p "$H/onedrive"
# home: a plain local directory whose peer side is plain too (pure -d pair).
mkdir -p "$H/home"
: > "$H/.unison/ar1111legacy"
# A prior sync of the pair from here. Since v3.0.0 placement ignores it; it
# is kept to prove that (section 2).
echo "canonical_local_root=$H/onedrive" > "$H/.vera-sync/last-sync.onedrive"
# This node's state vault, mounted (the `vera mount` layout), with its state
# directory: every plain side here lives in it.
mkdir -p "$H/volume" "$H/mount/vera-state/vera-state" "$H/mount/vera-state/.unison"
: > "$H/volume/vera-state"
ln -s "$H/mount/vera-state/vera-state" "$H/vera-state"
VSTATE_EXPR="$H/vera-state/../.unison"

cat > "$BIN/dscl" <<MOCK
#!/usr/bin/env bash
case "\$*" in
  *NFSHomeDirectory*) echo "NFSHomeDirectory: $H" ;;
  *) exit 0 ;;
esac
MOCK

# No local containers but the vault: this node's side is plain for every
# repo here. MOCK_NO_LOCAL_VAULT=1 unlists the vault (and the test removes
# its symlink): a node with no vault.
cat > "$BIN/veracrypt" <<MOCK
#!/usr/bin/env bash
case "\$*" in
  *"--list"*)
    [ "\${MOCK_NO_LOCAL_VAULT:-0}" = 1 ] || echo "1: $H/volume/vera-state /dev/disk8 $H/mount/vera-state" ;;
esac
exit 0
MOCK

cat > "$BIN/unison" <<'MOCK'
#!/usr/bin/env bash
case "${1:-}" in
  -version) echo "unison version 2.54.0 (ocaml 5.4.1)" ;;
  *) exit 0 ;;
esac
MOCK

# ssh mock. Knobs:
#   MOCK_KIND         the peer's $HOME/<name> kind (link|dangling|dir|none),
#                     answered to remote_d_peer_probe and to
#                     remote_root_kind; MOCK_KIND_FAIL=1 makes that round
#                     trip fail (exit 255)
#   MOCK_VAULT        the peer's $HOME/vera-state (link|dangling|other|none;
#                     default link) and MOCK_VEX / MOCK_VMP / MOCK_VLM the
#                     probe's vault fields (defaults 1 0 0); MOCK_VAULT=link
#                     also lists vera-state as mounted on the peer
#   MOCK_SSH_REPLY    reply to remote_state_probe
#   MOCK_TEST_L_RC    exit status of the `test -L` probe (default 1)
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
  *"vk=other"*)
    [ "\${MOCK_KIND_FAIL:-0}" = 1 ] && exit 255
    echo "\${MOCK_KIND:-link} \${MOCK_VAULT:-link} \${MOCK_VEX:-1} \${MOCK_VMP:-0} \${MOCK_VLM:-0}"; exit 0 ;;
  *"echo dangling"*)
    [ "\${MOCK_KIND_FAIL:-0}" = 1 ] && exit 255
    echo "\${MOCK_KIND:-link}"; exit 0 ;;
  *"command -v veracrypt"*) exit 0 ;;
  *"veracrypt --text --list"*)
    echo "1 /home/peer/volume/onedrive 1G /home/peer/.mounts/onedrive"
    [ "\${MOCK_VAULT:-link}" = link ] && echo "2 /home/peer/volume/vera-state 1G /home/peer/.mounts/vera-state"
    exit 0 ;;
  *"unison -version"*) echo "unison version 2.54.0 (ocaml 5.4.1)"; exit 0 ;;
  *"test -L "*) exit "\${MOCK_TEST_L_RC:-1}" ;;
  *) printf '%s\n' "\${MOCK_SSH_REPLY:-}"; exit 0 ;;
esac
MOCK
chmod +x "$BIN"/dscl "$BIN"/veracrypt "$BIN"/unison "$BIN"/ssh

run_sync() {
  : > "$SSH_LOG"
  PATH="$BIN:$PATH" HOME="$H" env -u UNISON "$PROJECT_ROOT/bin/sync_volumes.sh" "$@" 2>&1 </dev/null
}
unison_line() { grep -F "Would run" <<< "$1" | grep -F "$H/$2 " || true; }
summary_line() { sed -n '/^Per-repository outcomes:/,$p' <<< "$1" | grep -E "  $2\$" || true; }
kind_probed() { grep -qF "vk=other" "$SSH_LOG"; }
# remote_state_probe only (the container state probe): match the state
# probe's own shape.
state_probed() { grep -qF "ex=1; sc=" "$SSH_LOG"; }

#############################################################################
# 1. -d local + container peer, peer relocated -> UNISON dictated to the
#    peer's in-container state dir; this side is in its state vault.
#############################################################################
out=$(MOCK_KIND=link MOCK_SSH_REPLY="1 1 0 0 0" run_sync --dry-run -r user@peer -d onedrive)
ol=$(unison_line "$out" onedrive)
if grep -qF "env UNISON=$VSTATE_EXPR unison vera-sync" <<< "$ol"; then
  pass "relocated peer: this (-d) side is in this node's state vault"
else
  fail "relocated peer: wrong local state dir: $ol"; echo "$out"
fi
if grep -qF -- "-servercmd env\\ UNISON=" <<< "$ol" && grep -qF "onedrive/../.unison" <<< "$ol"; then
  pass "relocated peer: -servercmd dictates the peer's in-container state dir"
else
  fail "relocated peer not dictated (the mixed-pair failure): $ol"
fi
if kind_probed && state_probed; then
  pass "a mounted peer container is probed for kind and for state"
else
  fail "probes missing: $(cat "$SSH_LOG")"
fi
if summary_line "$out" onedrive | grep -qF "plaintext unison state"; then
  fail "a relocated peer was reported as holding plaintext state"
else
  pass "relocated peer: no plaintext-state annotation ($(summary_line "$out" onedrive | sed 's/^ *//'))"
fi
# The dictated value is the container pair's, one construction.
expected=$(PATH="$BIN:$PATH" HOME="$H" bash -c 'source lib/common.sh; remote_servercmd_for_container onedrive')
if [ "$expected" = "env UNISON=\"\$HOME\"/'onedrive/../.unison' unison" ]; then
  pass "-servercmd value is remote_servercmd_for_container's (\$HOME left for the peer)"
else
  fail "unexpected servercmd construction: $expected"
fi

#############################################################################
# 2. -d local + container peer, peer state still in plaintext -> REFUSED
#    (since v3.0.0), naming the peer and `vera clean`; unison never runs.
#    An empty peer state
#    dir with no legacy archive of its own is a first sync whatever the
#    record here says.
#############################################################################
out=$(MOCK_KIND=link MOCK_SSH_REPLY="1 0 3 0 1" run_sync --dry-run -r user@peer -d onedrive); rc=$?
if [ -z "$(unison_line "$out" onedrive)" ] && [ "$rc" -ne 0 ] \
   && grep -qF "Refusing 'onedrive': its unison state is still in a plaintext unison directory on: user@peer." <<< "$out" \
   && grep -qF "Run 'vera clean' on each listed node to remove that plaintext state; the next sync starts fresh." <<< "$out" \
   && summary_line "$out" onedrive | grep -qF "refused: plaintext unison state (user@peer)"; then
  pass "peer state in plaintext: refused naming the host and 'vera clean', no unison run, rc=$rc"
else
  fail "peer plaintext state not refused (rc=$rc): $out"
fi
# Empty peer state dir, no legacy archive of its own, and a record here: the
# record is not consulted, so this is a first sync and the peer is dictated.
out=$(MOCK_KIND=link MOCK_SSH_REPLY="1 0 2 0 0" run_sync --dry-run -r user@peer -d onedrive)
if grep -qF -- "-servercmd" <<< "$(unison_line "$out" onedrive)"; then
  pass "empty peer state dir, record present: placement ignores the record (dictated)"
else
  fail "the record changed the peer's placement: $out"
fi

#############################################################################
# 3. First sync of the pair (no record, no legacy archive naming the peer's
#    root): relocated by construction, as for a container pair.
#############################################################################
mv "$H/.vera-sync/last-sync.onedrive" "$TEST_DIR/rec"
out=$(MOCK_KIND=link MOCK_SSH_REPLY="1 0 2 0 0" run_sync --dry-run -r user@peer -d onedrive)
if grep -qF -- "-servercmd" <<< "$(unison_line "$out" onedrive)"; then
  pass "first sync: the peer is dictated its in-container state dir"
else
  fail "first sync not dictated: $out"
fi
mv "$TEST_DIR/rec" "$H/.vera-sync/last-sync.onedrive"
# A container peer with NO state directory (probe ex=0) is refused naming the
# host: unison creating it there is the failure since v3.0.0.
out=$(MOCK_KIND=link MOCK_SSH_REPLY="0 0 2 0 0" run_sync --dry-run -r user@peer -d onedrive); rc=$?
if [ -z "$(unison_line "$out" onedrive)" ] && [ "$rc" -ne 0 ] \
   && grep -qF "user@peer has no unison state directory" <<< "$out" \
   && grep -qF "On user@peer, container onedrive not fully initialized. unmount and remount using vera mount" <<< "$out" \
   && summary_line "$out" onedrive | grep -qF "refused: no state directory on user@peer"; then
  pass "peer container with no state directory: refused naming the host"
else
  fail "peer without a state directory not refused (rc=$rc): $out"
fi

#############################################################################
# 4. Skips, never guesses: a failed state probe, a failed kind probe. The
#    probe's reserved field 4 (once the peer's staging flag) is ignored:
#    a reply with it set is placed like any other.
#############################################################################
out=$(MOCK_KIND=link MOCK_SSH_REPLY="1 1 0 1 0" run_sync --dry-run -r user@peer -d onedrive)
if grep -qF -- "-servercmd" <<< "$(unison_line "$out" onedrive)"; then
  pass "probe field 4 set: ignored, the relocated peer is dictated"
else
  fail "probe field 4 changed placement: $out"
fi
out=$(MOCK_KIND=link MOCK_SSH_REPLY="" run_sync --dry-run -r user@peer -d onedrive)
if summary_line "$out" onedrive | grep -qF "skipped: remote state probe failed" \
   && [ -z "$(unison_line "$out" onedrive)" ]; then
  pass "unreadable state probe: skipped"
else
  fail "failed state probe not skipped: $out"
fi
out=$(MOCK_KIND_FAIL=1 MOCK_SSH_REPLY="1 1 0 0 0" run_sync --dry-run -r user@peer -d onedrive)
if summary_line "$out" onedrive | grep -qF "skipped: remote state probe failed" \
   && [ -z "$(unison_line "$out" onedrive)" ]; then
  pass "failed kind probe for a mounted peer container: skipped, not treated as plain"
else
  fail "failed kind probe not skipped: $out"
fi

#############################################################################
# 5. A mounted name whose peer $HOME/<name> is a dangling symlink: the peer's
#    layout is broken, so nothing is dictated, with a warning.
#    A plain directory or nothing there is a PLAIN peer
#    (R2): its vault is dictated when it has one; with no vault on the peer
#    the pair is REFUSED naming the host and `vera create --vault`.
#############################################################################
out=$(MOCK_KIND=dangling MOCK_SSH_REPLY="1 1 0 0 0" run_sync --dry-run -r user@peer -d onedrive)
ol=$(unison_line "$out" onedrive)
if [ -n "$ol" ] && ! grep -qF -- "-servercmd" <<< "$ol" && ! state_probed \
   && grep -qF "is not the mount symlink (dangling)" <<< "$out"; then
  pass "peer \$HOME/onedrive is 'dangling': not dictated, not state-probed, warned"
else
  fail "kind=dangling handled wrongly: $out"
fi
for k in dir none; do
  out=$(MOCK_KIND=$k MOCK_SSH_REPLY="1 1 0 0 0" run_sync --dry-run -r user@peer -d onedrive)
  ol=$(unison_line "$out" onedrive)
  if [ -n "$ol" ] && grep -qF -- "-servercmd" <<< "$ol" && grep -qF "vera-state/../.unison" <<< "${ol#*-servercmd}" \
     && ! state_probed; then
    pass "peer \$HOME/onedrive is '$k': a plain peer, dictated its state vault"
  else
    fail "kind=$k with a peer vault handled wrongly: $out"
  fi
  out=$(MOCK_KIND=$k MOCK_VAULT=none MOCK_SSH_REPLY="1 1 0 0 0" run_sync --dry-run -r user@peer -d onedrive); rc=$?
  if [ -z "$(unison_line "$out" onedrive)" ] && [ "$rc" -ne 0 ] && ! state_probed \
     && grep -qF "user@peer has no state vault" <<< "$out" \
     && grep -qF "vera create --vault" <<< "$out" \
     && summary_line "$out" onedrive | grep -qF "refused: no state vault on user@peer"; then
    pass "peer \$HOME/onedrive is '$k', peer without a vault: refused naming the host and 'vera create --vault'"
  else
    fail "kind=$k without a peer vault not refused (rc=$rc): $out"
  fi
done

#############################################################################
# 6. A pure -d pair (name not mounted on the peer) is a plain peer: one
#    round trip, no container state probe; with a vault on the
#    peer it is dictated and syncs. A peer with no vault, or a node here
#    with no vault, is refused, the peer refusal naming
#    --allow-unvaulted-peer, which never bypasses the local half.
#    --plain-peer declares the peer plain and checks it.
#############################################################################
out=$(MOCK_KIND=dir MOCK_SSH_REPLY="1 1 0 0 0" run_sync --dry-run -r user@peer -d home)
hl=$(unison_line "$out" home)
if [ -n "$hl" ] && grep -qF -- "-servercmd" <<< "$hl" && kind_probed && ! state_probed \
   && [ "$(grep -c "vk=other" "$SSH_LOG")" -eq 1 ] \
   && grep -qF "env UNISON=$VSTATE_EXPR unison vera-sync" <<< "$hl" \
   && ! summary_line "$out" home | grep -qE "skipped|refused"; then
  pass "pure -d pair, vaults on both nodes: one probe, both sides in their vaults, syncs"
else
  fail "pure -d pair changed: $out"; cat "$SSH_LOG"
fi
out=$(MOCK_KIND=dir MOCK_VAULT=none MOCK_SSH_REPLY="1 1 0 0 0" run_sync --dry-run -r user@peer -d home); rc=$?
if [ -z "$(unison_line "$out" home)" ] && [ "$rc" -ne 0 ] \
   && summary_line "$out" home | grep -qF "refused: no state vault on user@peer" \
   && grep -qF "add '--allow-unvaulted-peer'" <<< "$out"; then
  pass "pure -d pair, peer without a vault: refused, naming --allow-unvaulted-peer"
else
  fail "pure -d pair with no peer vault not refused (rc=$rc): $out"
fi
# No vault on THIS node: refused before the peer is asked anything.
mv "$H/vera-state" "$TEST_DIR/vault-link"
out=$(MOCK_NO_LOCAL_VAULT=1 MOCK_KIND=dir MOCK_SSH_REPLY="1 1 0 0 0" run_sync --dry-run -r user@peer -d home); rc=$?
if [ -z "$(unison_line "$out" home)" ] && [ "$rc" -ne 0 ] && ! kind_probed \
   && grep -qF "Refusing 'home': this node has no state vault" <<< "$out" \
   && grep -qF "vera create --vault" <<< "$out" \
   && summary_line "$out" home | grep -qE "refused: no state vault +home"; then
  pass "local node without a vault: refused naming 'vera create --vault', peer not probed"
else
  fail "local no-vault not refused (rc=$rc): $out"
fi
out=$(MOCK_NO_LOCAL_VAULT=1 run_sync --dry-run -r user@peer -d home --allow-unvaulted-peer); rc=$?
if [ -z "$(unison_line "$out" home)" ] && [ "$rc" -ne 0 ] \
   && summary_line "$out" home | grep -qF "refused: no state vault"; then
  pass "--allow-unvaulted-peer does not bypass the local half: no vault here is still refused"
else
  fail "--allow-unvaulted-peer bypassed the local refusal (rc=$rc): $out"
fi
mv "$TEST_DIR/vault-link" "$H/vera-state"
# --plain-peer declares the peer side plain and verifies it: a peer whose
# $HOME/onedrive is a symlink (here a mounted container) is refused, never
# synced into and never dictated a container state dir.
out=$(MOCK_KIND=link MOCK_SSH_REPLY="1 1 0 0 0" run_sync --dry-run -r user@peer -d onedrive --plain-peer onedrive)
ol=$(unison_line "$out" onedrive)
if [ -z "$ol" ] && summary_line "$out" onedrive | grep -qF "skipped: peer not plain" \
   && kind_probed && ! state_probed; then
  pass "--plain-peer against a container peer: refused as not plain, nothing dictated"
else
  fail "--plain-peer against a container peer: $ol / $(summary_line "$out" onedrive)"; cat "$SSH_LOG"
fi

#############################################################################
# 7. Both peer probes quote the name for the peer's shell.
#############################################################################
: > "$SSH_LOG"
PATH="$BIN:$PATH" HOME="$H" MOCK_KIND=link bash -c 'source lib/common.sh; remote_d_peer_probe user@peer "a\$(touch pwned)b"' >/dev/null
if grep -qF "p=\"\$HOME\"/'a\$(touch pwned)b'" "$SSH_LOG"; then
  pass "remote_d_peer_probe single-quotes the name (inert on the peer)"
else
  fail "remote_d_peer_probe name not quoted: $(cat "$SSH_LOG")"
fi
r=$(PATH="$BIN:$PATH" HOME="$H" MOCK_KIND=bogus bash -c 'source lib/common.sh; remote_d_peer_probe user@peer x; echo "rc=$?"')
if [ "$r" = "rc=1" ]; then
  pass "remote_d_peer_probe: an unrecognized reply is a failure, not an answer"
else
  fail "remote_d_peer_probe accepted a bogus reply: $r"
fi
if [ "$FAILED" -eq 0 ]; then
  echo "Test passed: -d initiator dictates a container peer's placement."
  exit 0
fi
echo "Test FAILED"
exit 1
