#!/usr/bin/env bash
# Test script: `vera sync` warns when `-d <dir>` pairs a local
# container with a plain directory on the remote (an SSH peer or the SSD),
# because that writes the container's decrypted content to an unencrypted
# directory. The sync still runs. No warning for P-to-C, P-to-P or C-to-C.
#
# COVERS: sync.supported-pairings
# COVERS: sync.additional-dirs
#
# Harness shared with test_d_local_container.sh: synthetic $HOME, PATH-injected
# dscl / veracrypt / ssh / unison mocks, -E (print, do not execute), SSD mode
# against a scratch "Volumes" tree via VERA_SYNC_VOLUMES_DIR. No sudo, no
# network, no real containers.

set -u

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1

FAILED=0
fail() { echo "Test failed: $*"; FAILED=1; }
pass() { echo "  ok: $*"; }

TEST_DIR=$(mktemp -d /tmp/vu108_test.XXXX)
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
    [ "\${MOCK_SSD_BOX:-0}" = 1 ] && echo "2: $VOLS/SSD/volume/box /dev/disk10 $VOLS/SSD/mount/box"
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
#                      to remote_root_kind (default link). The peer has no
#                      state vault here; vault cases are in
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
  *"vk=other"*) echo "\${MOCK_KIND:-dir} none 0 0 0"; exit 0 ;;
  *"echo dangling"*) echo "\${MOCK_KIND:-link}"; exit 0 ;;
  *"command -v veracrypt"*) exit 0 ;;
  *"veracrypt --text --list"*)
    [ "\${MOCK_PEER_MOUNTED:-0}" = 1 ] && echo "1 /home/peer/volume/box 1G /home/peer/mount/box"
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

# Fresh fixture. box: mounted, `vera mount` layout, empty state dir.
# cloud: a user's symlink into a plain tree that happens to have a .unison
# with an archive beside it -- what a naive "is it a symlink" gate would use.
# home: a plain directory.
setup() {
  rm -rf "$H" "$TEST_DIR/cloudstore" "$VOLS"
  mkdir -p "$H/.unison" "$H/.vera-sync" "$H/volume" "$BOXROOT" "$STATE" "$H/home"
  : > "$H/volume/box.hc"
  ln -s "$BOXROOT" "$H/box"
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


WARN="writes the container's decrypted content"
warned() { grep -qF "$WARN" <<< "$1"; }
ran() { [ -n "$(unison_lines "$1" "$2")" ]; }

#############################################################################
# SSH host
#############################################################################
setup
: > "$STATE/ar1111box"

# C -> P: box is a container here, a plain directory on the peer.
out=$(MOCK_KIND=dir run_sync -E -r user@peer -d box)
if warned "$out" && grep -qF "user@peer:\$HOME/box" <<< "$out" && ran "$out" box; then
  pass "SSH C->P: warned, naming the remote directory; sync still runs"
else
  fail "SSH C->P: no warning or no sync"; echo "$out"
fi

# C -> C: the peer has box mounted with the mount symlink.
out=$(MOCK_PEER_MOUNTED=1 MOCK_KIND=link MOCK_SSH_REPLY="1 1 0 0 0" run_sync -E -r user@peer -d box)
if ! warned "$out" && ran "$out" box; then
  pass "SSH C->C with -d: no warning"
else
  fail "SSH C->C with -d: warned or did not run"; echo "$out"
fi

# P -> P: home is plain on both sides.
out=$(MOCK_KIND=dir run_sync -E -r user@peer -d home)
if ! warned "$out" && ran "$out" home; then
  pass "SSH P->P: no warning"
else
  fail "SSH P->P: warned or did not run"; echo "$out"
fi

# P -> C: home is plain here, a mounted container on the peer.
out=$(MOCK_PEER_MOUNTED=1 MOCK_KIND=link MOCK_SSH_REPLY="1 1 0 0 0" run_sync -E -r user@peer -d home)
if ! warned "$out"; then
  pass "SSH P->C: no warning"
else
  fail "SSH P->C: warned"; echo "$out"
fi

#############################################################################
# SSD
#############################################################################
# C -> P: the SSD has no box yet (it would be created as a plain directory).
setup; mkdir -p "$VOLS/SSD"
out=$(run_sync -E -d box SSD)
if warned "$out" && grep -qF "$VOLS/SSD/box' on the SSD" <<< "$out" && ran "$out" box; then
  pass "SSD C->P (absent): warned, naming the SSD path; sync still runs"
else
  fail "SSD C->P (absent): no warning or no sync"; echo "$out"
fi

# C -> P: the SSD has box as an ordinary directory.
setup; mkdir -p "$VOLS/SSD/box"
out=$(run_sync -E -d box SSD)
if warned "$out"; then
  pass "SSD C->P (plain dir): warned"
else
  fail "SSD C->P (plain dir): no warning"; echo "$out"
fi

# C -> C: the SSD's box is its own mounted container with the mount symlink.
setup; mkdir -p "$VOLS/SSD/mount/box/box"; ln -s "$VOLS/SSD/mount/box/box" "$VOLS/SSD/box"
out=$(MOCK_SSD_BOX=1 run_sync -E -d box SSD)
if ! warned "$out" && ran "$out" box; then
  pass "SSD C->C with -d: no warning"
else
  fail "SSD C->C with -d: warned or did not run"; echo "$out"
fi

# P -> P: home is plain here and on the SSD.
setup; mkdir -p "$VOLS/SSD"
out=$(run_sync -E -d home SSD)
if ! warned "$out" && ran "$out" home; then
  pass "SSD P->P: no warning"
else
  fail "SSD P->P: warned or did not run"; echo "$out"
fi

if [ "$FAILED" -ne 0 ]; then
  echo "test_c_to_p_warning: FAILED"
  exit 1
fi
echo "test_c_to_p_warning: all checks passed"
