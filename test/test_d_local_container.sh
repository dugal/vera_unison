#!/usr/bin/env bash
# Test script: a `-d` name that is a mounted container
# on THIS node places this side's unison state as a container does.
#
# COVERS: sync.state-relocation
# COVERS: sync.supported-pairings
# COVERS: sync.additional-dirs
# COVERS: sync.state-migration
#
# Placement must follow each side's root kind, never the flags or who
# initiated, because `vera migrate-state` sees only the roots in an archive
# header. Before v2.4.0 `vera sync -d <name>` always kept this side's state
# in the default unison directory; unison records the realpath'd root, which
# for a mounted container is container-shaped, so migrate-state moved the
# archive into the container and the next `vera sync -d <name>` found no
# archive for its pair ("inconsistent state", or worse, an empty archive set).
#
# Runs against a synthetic $HOME (canonicalized with pwd -P) with
# PATH-injected dscl / veracrypt / ssh / unison mocks, --dry-run (print, do not
# execute) for sync, and synthetic archive headers for migrate-state. SSD
# mode runs against a scratch "Volumes" tree via VERA_SYNC_VOLUMES_DIR. No
# sudo, no network, no real containers, no real ~/.unison. The ssh mock
# pattern-matches command strings and never evaluates them: it proves what is
# asked of the peer and what -servercmd is sent, not that a live responder
# honors it (that is the phase's live three-node check).

set -u

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1

FAILED=0
fail() { echo "Test failed: $*"; FAILED=1; }
pass() { echo "  ok: $*"; }

TEST_DIR=$(mktemp -d /tmp/vu103_test.XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
BIN="$TEST_DIR/bin"
SSH_LOG="$TEST_DIR/ssh.log"
VOLS="$TEST_DIR/Volumes"
HOSTN="hostA"
mkdir -p "$BIN"

cat > "$BIN/dscl" <<MOCK
#!/usr/bin/env bash
case "\$*" in
  *NFSHomeDirectory*) echo "NFSHomeDirectory: $H" ;;
  *) exit 0 ;;
esac
MOCK

# box is mounted here. Its container path is outside /Users etc., so remote
# mode does not also discover it as a container repo: every run below syncs
# it only because of `-d box`.
cat > "$BIN/veracrypt" <<MOCK
#!/usr/bin/env bash
case "\$*" in
  *"--list"*)
    echo "1: $H/volume/box.hc /dev/disk9 $H/mount/box"
    # This node's state vault, mounted unless MOCK_LOCAL_VAULT=0.
    # Since the lock close (v3.0.0) a plain side on a node with no vault is
    # refused, so the plain sides below need one to sync at all.
    [ "\${MOCK_LOCAL_VAULT:-1}" = 1 ] && echo "2: $H/volume/vera-state.hc /dev/disk8 $H/mount/vera-state"
    ;;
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
#   MOCK_PEER_MOUNTED  1 = the peer has a container 'box' mounted
#   MOCK_KIND          the peer's $HOME/box kind, answered to the -d peer
#                      probe (default dir -- a plain peer) and
#                      to remote_root_kind (default link).
#   MOCK_PEER_VAULT    1 (default) = the peer has a mounted state vault with a
#                      state dir, so its plain side is placed there; 0 = no
#                      vault (refused since v3.0.0). Vault edge cases are in
#                      test_state_vault.sh.
#   MOCK_SSH_REPLY     reply to remote_state_probe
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
    if [ "\${MOCK_PEER_VAULT:-1}" = 1 ]; then echo "\${MOCK_KIND:-dir} link 1 0 0"
    else echo "\${MOCK_KIND:-dir} none 0 0 0"; fi
    exit 0 ;;
  *"echo dangling"*) echo "\${MOCK_KIND:-link}"; exit 0 ;;
  *"command -v veracrypt"*) exit 0 ;;
  *"veracrypt --text --list"*)
    [ "\${MOCK_PEER_MOUNTED:-0}" = 1 ] && echo "1 /home/peer/volume/box 1G /home/peer/mount/box"
    [ "\${MOCK_PEER_VAULT:-1}" = 1 ] && echo "2 /home/peer/volume/vera-state 256M /home/peer/mount/vera-state"
    exit 0 ;;
  *"unison -version"*) echo "unison version 2.54.0 (ocaml 5.4.1)"; exit 0 ;;
  *"test -L "*) exit 1 ;;
  *) printf '%s\n' "\${MOCK_SSH_REPLY:-}"; exit 0 ;;
esac
MOCK
chmod +x "$BIN"/dscl "$BIN"/veracrypt "$BIN"/unison "$BIN"/ssh

# make_ar <file> <root_host> <root_path> <h1> <p1> <h2> <p2>: the real header
# layout, then binary bytes.
make_ar() {
  printf 'Unison archive format 23\nArchive for root //%s/%s synchronizing roots //%s/%s, //%s/%s\n' \
    "$2" "$3" "$4" "$5" "$6" "$7" > "$1"
  printf '\000\001\002body-%s\n' "$(basename "$1")" >> "$1"
}

BOXROOT="$H/mount/box/box"
STATE="$H/mount/box/.unison"
STATE_EXPR="$H/box/../.unison"
VAULT_EXPR="$H/vera-state/../.unison"

# Fresh fixture. box: mounted, `vera mount` layout, empty state dir.
# cloud: a user's symlink into a plain tree that happens to have a .unison
# with an archive beside it -- what a naive "is it a symlink" gate would use.
# home: a plain directory.
# vera-state: this node's state vault, mounted, with its state dir.
setup() {
  rm -rf "$H" "$TEST_DIR/cloudstore" "$VOLS"
  mkdir -p "$H/.unison" "$H/.vera-sync" "$H/volume" "$BOXROOT" "$STATE" "$H/home"
  : > "$H/volume/box.hc"
  ln -s "$BOXROOT" "$H/box"
  : > "$H/volume/vera-state.hc"
  mkdir -p "$H/mount/vera-state/vera-state" "$H/mount/vera-state/.unison"
  ln -s "$H/mount/vera-state/vera-state" "$H/vera-state"
  mkdir -p "$TEST_DIR/cloudstore/cloud" "$TEST_DIR/cloudstore/.unison"
  : > "$TEST_DIR/cloudstore/.unison/arCLOUD"
  ln -s "$TEST_DIR/cloudstore/cloud" "$H/cloud"
  : > "$H/.unison/ar0000other"
  echo "canonical_local_root=$H/box" > "$H/.vera-sync/last-sync.box"
  echo "canonical_local_root=$H/cloud" > "$H/.vera-sync/last-sync.cloud"
}

run_sync() {
  : > "$SSH_LOG"
  PATH="$BIN:$PATH" HOME="$H" VERA_SYNC_VOLUMES_DIR="$VOLS" env -u UNISON \
    "$PROJECT_ROOT/bin/sync_volumes.sh" "$@" 2>&1 </dev/null
}
run_migrate() {
  PATH="$BIN:$PATH" HOME="$H" env -u UNISON "$PROJECT_ROOT/bin/migrate_state.sh" "$@" 2>&1 </dev/null
}
unison_lines() { grep -F "Would run" <<< "$1" | grep -F "unison vera-sync" | grep -F "$H/$2 " || true; }
unison_dir_of() { sed -n 's/.*env UNISON=\([^ ]*\) unison vera-sync.*/\1/p' <<< "$1"; }
summary_line() { sed -n '/^Per-repository outcomes:/,$p' <<< "$1" | grep -E "  $2\$" || true; }
kind_probed() { grep -qF "vk=other" "$SSH_LOG"; }
state_probed() { grep -qF "ex=1; sc=" "$SSH_LOG"; }
# servercmd_names <unison line> <name>: -servercmd dictates <name>'s state dir.
servercmd_names() { grep -qF -- "-servercmd" <<< "$1" && grep -qF "$2/../.unison" <<< "${1#*-servercmd}"; }
refused() { summary_line "$1" "$2" | grep -qF "refused: $3" && [ -z "$(unison_lines "$1" "$2")" ]; }

#############################################################################
# 1. -d box, relocated here, peer plain (box not mounted there): this side in
#    the container; the peer is not probed for container state and is never
#    dictated the container's dir -- its plain side goes to ITS vault.
#    Table 2: "L is C, -d" -> container; "R is P" -> the peer's vault.
#    Container to plain needs --plain-peer box since v3.0.0 (the refusal is
#    covered in test_peer_plain.sh).
#############################################################################
setup
: > "$STATE/ar1111box"
out=$(run_sync --dry-run -r user@peer -d box --plain-peer box)
bl=$(unison_lines "$out" box)
if [ "$(grep -c . <<< "$bl")" = 1 ] && [ "$(unison_dir_of "$bl")" = "$STATE_EXPR" ]; then
  pass "relocated -d container: this side uses the container's state dir ($STATE_EXPR)"
else
  fail "relocated -d container: wrong local placement: $bl"; echo "$out"
fi
if servercmd_names "$bl" vera-state && ! servercmd_names "$bl" "'box" && ! state_probed; then
  pass "plain peer: dictated its own vault, never the container's dir, not state-probed"
else
  fail "plain peer was dictated the container's dir or state-probed: $bl"
fi
if grep -qF "relocated into the container" <<< "$out" \
   && summary_line "$out" box | grep -qE "^  dry-run  +box$"; then
  pass "relocated -d container: reported relocated, outcome unannotated"
else
  fail "relocated -d container: report/summary wrong: $(summary_line "$out" box)"
fi
# The same plain peer with no vault is refused, naming the host.
out=$(MOCK_PEER_VAULT=0 run_sync --dry-run -r user@peer -d box)
if refused "$out" box "no state vault on user@peer" && grep -qF "vera create --vault" <<< "$out"; then
  pass "plain peer with no vault: refused, naming the host and 'vera create --vault'"
else
  fail "plain peer with no vault not refused: $(summary_line "$out" box)"; echo "$out"
fi

#############################################################################
# 2. -d box, relocated here, peer's box a mounted container: both sides in
#    their containers (the C-C pair started with -d).
#############################################################################
out=$(MOCK_PEER_MOUNTED=1 MOCK_KIND=link MOCK_SSH_REPLY="1 1 0 0 0" run_sync --dry-run -r user@peer -d box)
bl=$(unison_lines "$out" box)
if [ "$(unison_dir_of "$bl")" = "$STATE_EXPR" ] && grep -qF -- "-servercmd env\\ UNISON=" <<< "$bl" \
   && grep -qF "box/../.unison" <<< "${bl#*-servercmd}" && kind_probed && state_probed; then
  pass "C-C with -d: this side in its container, the relocated peer probed and dictated"
else
  fail "C-C with -d: wrong invocation: $bl"; cat "$SSH_LOG"
fi
# Peer not migrated: only the peer lags, and the pair is refused.
out=$(MOCK_PEER_MOUNTED=1 MOCK_KIND=link MOCK_SSH_REPLY="1 0 3 0 1" run_sync --dry-run -r user@peer -d box)
if refused "$out" box "needs migration (user@peer)" && grep -qF "vera migrate-state" <<< "$out"; then
  pass "C-C with -d, peer un-migrated: refused, naming the peer and 'vera migrate-state'"
else
  fail "C-C with -d, peer un-migrated: $(summary_line "$out" box)"; echo "$out"
fi
# The peer half for a -d name follows the PEER's kind even when this side is
# a container: a mounted peer name that is not the mount symlink is a plain
# peer and never gets the container's dir (dictating
# $HOME/box/../.unison to a plain peer would move it off its archive). The
# peer's plain side goes to its vault.
out=$(MOCK_PEER_MOUNTED=1 MOCK_KIND=dir MOCK_SSH_REPLY="1 1 0 0 0" run_sync --dry-run -r user@peer -d box --plain-peer box)
bl=$(unison_lines "$out" box)
if [ "$(unison_dir_of "$bl")" = "$STATE_EXPR" ] && servercmd_names "$bl" vera-state \
   && ! servercmd_names "$bl" "'box" && ! state_probed; then
  pass "peer \$HOME/box is a plain dir: dictated its vault, never the container's dir"
else
  fail "peer kind=dir with a local container: $bl"
fi

#############################################################################
# 3. -d box, NOT relocated here (empty state dir and a legacy archive naming
#    box's root): refused, naming this side and `vera migrate-state` (since v3.0.0;
#    before the lock close this synced against the default dir with a
#    warning). Still placed as a container (Q6, since v2.4.0): a plain side would
#    have gone to the vault instead.
#############################################################################
setup
make_ar "$H/.unison/ar2222box" "$HOSTN" "$BOXROOT" "$HOSTN" "$BOXROOT" "peer" "/Users/test/box"
out=$(run_sync --dry-run -r user@peer -d box --plain-peer box)
if refused "$out" box "needs migration (local)" && grep -qF "vera migrate-state" <<< "$out"; then
  pass "un-migrated -d container: refused as a lagging container side (local), naming 'vera migrate-state'"
else
  fail "un-migrated -d container: $(summary_line "$out" box)"; echo "$out"
fi

#############################################################################
# 4. An interrupted migrate-state on box: the -d run is skipped too.
#############################################################################
setup
: > "$STATE/ar1111box"
mkdir -p "$STATE/.migrate-staging"
out=$(run_sync --dry-run -r user@peer -d box)
if summary_line "$out" box | grep -qF "skipped: migration in progress" \
   && [ -z "$(unison_lines "$out" box)" ]; then
  pass "-d container mid-migration: skipped, not synced"
else
  fail "-d container mid-migration not skipped: $out"
fi

#############################################################################
# 5. --plain-peer box: this side still follows its root; the
#    peer's root is probed once for kind (it must not be a symlink), never
#    for container state; its plain side goes to its vault, never the
#    container's state dir.
#############################################################################
setup
: > "$STATE/ar1111box"
out=$(MOCK_SSH_REPLY="1 1 0 0 0" run_sync --dry-run -r user@peer -d box --plain-peer box)
bl=$(unison_lines "$out" box)
if [ "$(unison_dir_of "$bl")" = "$STATE_EXPR" ] && grep -qF "vera-state/../.unison" <<< "${bl#*-servercmd}" \
   && ! grep -qF "box/../.unison" <<< "${bl#*-servercmd}" && kind_probed && ! state_probed; then
  pass "--plain-peer: this side in its container, peer kind-probed, its vault dictated"
else
  fail "--plain-peer with a -d container: $bl"; cat "$SSH_LOG"
fi

#############################################################################
# 6. A -d symlink into a plain tree is not a container (no migration
#    refusal, never its neighbour's .unison); it and a plain -d dir are plain
#    sides, placed in this node's vault -- and refused without one.
#############################################################################
setup
out=$(run_sync --dry-run -r user@peer -d cloud -d home)
cl=$(unison_lines "$out" cloud); hl=$(unison_lines "$out" home)
if [ "$(unison_dir_of "$cl")" = "$VAULT_EXPR" ] && ! grep -qF "needs migration" <<< "$out" \
   && summary_line "$out" cloud | grep -qE "^  dry-run  +cloud$"; then
  pass "-d symlink into a plain tree: placed in the vault, not as a container"
else
  fail "-d plain symlink treated as a container: $cl / $(summary_line "$out" cloud)"; echo "$out"
fi
if [ "$(unison_dir_of "$hl")" = "$VAULT_EXPR" ] && ! servercmd_names "$hl" "'home"; then
  pass "-d plain directory: placed in the vault, never a container's dir"
else
  fail "-d plain directory changed: $hl"
fi
# No vault at all: unmounted AND no $HOME/vera-state symlink (a dangling
# one means "vault exists, not mounted", which is a skip, not this refusal).
rm "$H/vera-state"
out=$(MOCK_LOCAL_VAULT=0 run_sync --dry-run -r user@peer -d cloud -d home)
if refused "$out" cloud "no state vault" && refused "$out" home "no state vault" \
   && grep -qF "vera create --vault" <<< "$out"; then
  pass "-d plain sides on a node with no vault: refused, naming 'vera create --vault'"
else
  fail "-d plain sides with no local vault not refused: $(summary_line "$out" cloud) / $(summary_line "$out" home)"; echo "$out"
fi

#############################################################################
# 7. migrate-state, then sync, stays consistent on the initiator side:
#    before the move the sync is refused (the archive is still in the
#    plaintext default dir), naming `vera migrate-state`; after it, the dir
#    sync points unison at holds the pair's archive. Table 3 rows "C(here)-P(peer), this node starts with
#    -d" (the regression the peer-side fix alone leaves) and "C-C, initiator used -d".
#############################################################################
# consistent_round <label> <archive> <sync args...>
consistent_round() {
  local label="$1" ar="$2"; shift 2
  local o d
  o=$(run_sync --dry-run "$@")
  if refused "$o" box "needs migration (local)" && grep -qF "vera migrate-state" <<< "$o"; then
    pass "$label: before migrate-state, sync is refused naming 'vera migrate-state'"
  else
    fail "$label: before migrate-state not refused: $(summary_line "$o" box)"; echo "$o"
  fi
  o=$(run_migrate -c box --yes)
  if [ -f "$STATE/$ar" ] && [ ! -e "$H/.unison/$ar" ]; then
    pass "$label: migrate-state moved $ar into the container"
  else
    fail "$label: migrate-state did not move $ar: $o"
  fi
  o=$(run_sync --dry-run "$@"); d=$(unison_dir_of "$(unison_lines "$o" box)")
  if [ "$d" = "$STATE_EXPR" ] && [ -f "$d/$ar" ]; then
    pass "$label: after migrate-state, sync uses the dir holding $ar"
  else
    fail "$label: after migrate-state sync uses '$d' (has $ar: $([ -f "$d/$ar" ] && echo yes || echo no))"
  fi
}

setup
make_ar "$H/.unison/ar3333cp" "$HOSTN" "$BOXROOT" "$HOSTN" "$BOXROOT" "peer" "/Users/test/box"
consistent_round "C(here)-P(peer), -d from here" ar3333cp -r user@peer -d box --plain-peer box

setup
make_ar "$H/.unison/ar4444cc" "$HOSTN" "$BOXROOT" "$HOSTN" "$BOXROOT" "peer" "/Users/test/mount/box/box"
MOCK_PEER_MOUNTED=1 MOCK_KIND=link MOCK_SSH_REPLY="1 1 0 0 0" \
  consistent_round "C-C, -d from here" ar4444cc -r user@peer -d box

#############################################################################
# 8. SSD mode (same host): `vera sync -d box SSD` with box a local container
#    and the SSD side a plain directory. Both of the pair's archives are on
#    this node. The container also has a remote pair, so after migrate-state
#    its state dir is non-empty (relocated) -- the case where leaving the SSD
#    pair behind would send the sync to an empty archive set.
#    Table 3 row "C-P on the same host (SSD mode, -d)".
#############################################################################
setup
mkdir -p "$VOLS/SSD"
SSDR="$VOLS/SSD/box"
make_ar "$H/.unison/ar5555ss" "$HOSTN" "$BOXROOT" "$HOSTN" "$BOXROOT" "$HOSTN" "$SSDR"
make_ar "$H/.unison/ar6666ss" "$HOSTN" "$SSDR"    "$HOSTN" "$BOXROOT" "$HOSTN" "$SSDR"
make_ar "$H/.unison/ar7777rm" "$HOSTN" "$BOXROOT" "$HOSTN" "$BOXROOT" "mini" "/Users/test/mount/box/box"
o=$(run_sync --dry-run -d box --plain-peer box SSD)
if refused "$o" box "needs migration (local)" && grep -qF "vera migrate-state" <<< "$o"; then
  pass "SSD -d box: before migrate-state, sync is refused naming 'vera migrate-state'"
else
  fail "SSD -d box before migrate-state not refused: $o"
fi
o=$(run_migrate -c box --yes)
if [ -f "$STATE/ar5555ss" ] && [ -f "$STATE/ar6666ss" ] && [ -f "$STATE/ar7777rm" ] \
   && ! grep -q "left in place  ar[56]" <<< "$o"; then
  pass "SSD -d box: migrate-state moves the same-host pair with the container's other pairs"
else
  fail "SSD -d box: migrate-state left the same-host pair behind: $o"
fi
o=$(run_sync --dry-run -d box --plain-peer box SSD); d=$(unison_dir_of "$(unison_lines "$o" box)")
if [ "$d" = "$STATE_EXPR" ] && [ -f "$d/ar5555ss" ] && [ -f "$d/ar6666ss" ]; then
  pass "SSD -d box: after migrate-state, sync uses the dir holding both SSD archives"
else
  fail "SSD -d box after migrate-state: '$d' (ar5555ss: $([ -f "$d/ar5555ss" ] && echo yes || echo no))"
fi

#############################################################################
# 9. Odd layout: box is mounted, but $HOME/box is a symlink somewhere else
#    (not <mount>/box/box). Not a container side for sync, and migrate-state
#    must refuse it rather than move archives into a plaintext .unison
#    beside the symlink's target (before v2.4.0 any symlink was accepted).
#############################################################################
setup
ELSE="$TEST_DIR/elsewhere"
rm -rf "$ELSE"; mkdir -p "$ELSE/box"
rm "$H/box"; ln -s "$ELSE/box" "$H/box"
make_ar "$H/.unison/ar8888od" "$HOSTN" "$ELSE/box" "$HOSTN" "$ELSE/box" "peer" "/Users/test/box"
o=$(run_migrate -c box --yes)
if [ -f "$H/.unison/ar8888od" ] && [ ! -e "$ELSE/.unison" ] \
   && grep -qF "is not the mount symlink" <<< "$o"; then
  pass "odd layout: migrate-state refuses a symlink that does not resolve into the mount"
else
  fail "odd layout: migrate-state acted on a foreign symlink: $o"
fi
o=$(run_sync --dry-run -r user@peer -d box); d=$(unison_dir_of "$(unison_lines "$o" box)")
if [ "$d" != "$STATE_EXPR" ] && { [ -z "$d" ] || [ "$d" = "$VAULT_EXPR" ]; }; then
  pass "odd layout: sync -d box places this side as plain (the vault), never beside the target"
else
  fail "odd layout: sync -d box placed state at '$d'"
fi
rm -rf "$ELSE"

#############################################################################
# 10. A name given twice is synced once: discovered (-a) and -d, and -d twice.
#############################################################################
setup
for args in "-a -r user@peer -d box" "-r user@peer -d box -d box"; do
  # shellcheck disable=SC2086
  o=$(MOCK_PEER_MOUNTED=1 MOCK_KIND=link MOCK_SSH_REPLY="1 1 0 0 0" run_sync --dry-run $args)
  n=$(unison_lines "$o" box | wc -l | tr -d ' ')
  if [ "$n" -eq 1 ] && grep -qF "'-d box': already in this run's list; syncing it once." <<< "$o"; then
    pass "duplicate name ($args): one unison run, with a note"
  else
    fail "duplicate name ($args): $n unison runs"; echo "$o"
  fi
done

if [ "$FAILED" -eq 0 ]; then
  echo "Test passed: -d on a local container places this side as a container."
  exit 0
fi
echo "Test FAILED"
exit 1
