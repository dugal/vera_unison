#!/usr/bin/env bash
# Test: every name vera sync refuses or skips at placement time is listed in
# the "Per-repository outcomes:" block, and the run exits non-zero.
#
# COVERS: sync.per-repo-summary
# COVERS: safety.no-plaintext-state-fallback
#
# The summary is the operator's one recap of a run; a name that drops out of
# it while the run still exits 1 leaves nothing to act on. One case per
# placement refusal, in both SSD mode and remote mode where the path exists:
#   this node:  no state vault, vault without a state directory, vault not
#               mounted, plaintext (legacy) state, container without a state
#               directory, container with plaintext state, container synced
#               into a plain SSD directory, a --plain-peer SSD side that is a
#               symlink
#   the peer:   container without a state directory, container with
#               plaintext state, unreadable state probe, failed -d probe,
#               plain side with no vault / vault without a state directory /
#               vault not mounted / plaintext state, --plain-peer side that
#               is a symlink, --plain-peer probe failure, container synced
#               into a plain peer directory
# plus a mixed run: a refused name is listed beside one that syncs.
#
# Synthetic canonical $HOME with PATH-injected dscl / veracrypt / sudo / ssh /
# unison mocks; sync runs --dry-run (print, do not execute) except where a
# case says otherwise. No real containers, network or sudo. The ssh mock
# matches command strings and never evaluates them.

set -u

# make test runs every test as `sh <file>`; re-run as plain bash.
case ":${SHELLOPTS:-}:" in
  *:posix:*) exec bash "$0" "$@" ;;
esac

case "${1:-}" in
  -h|--help)
    sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'
    echo
    echo "Usage: $0 [-h|--help]"
    echo "  Example: sh test/test_sync_refused_summary.sh"
    exit 0 ;;
esac

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1

FAILED=0
fail() { echo "Test failed: $*"; FAILED=1; }
pass() { echo "  ok: $*"; }

TEST_DIR=$(cd "$(mktemp -d /tmp/vera_refused_summary.XXXX)" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
BIN="$TEST_DIR/bin"
VC_LIST="$TEST_DIR/vclist"
VOLS="$TEST_DIR/Volumes"
SSD="$VOLS/SSD"
HOSTN="hostA"
mkdir -p "$BIN"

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
  *--list*) cat "$VC_LIST" 2>/dev/null ;;
esac
exit 0
MOCK

cat > "$BIN/sudo" <<'MOCK'
#!/usr/bin/env bash
exec "$@"
MOCK

cat > "$BIN/unison" <<'MOCK'
#!/usr/bin/env bash
case "${1:-}" in
  -version) echo "unison version 2.54.0 (ocaml 5.4.1)" ;;
  *) exit 0 ;;
esac
MOCK

# ssh mock. Knobs:
#   MOCK_KIND            the peer's $HOME/<name> (link|dangling|dir|none; default dir)
#   MOCK_VAULT           the peer's $HOME/vera-state (link|dangling|other|none; default none)
#   MOCK_VEX MOCK_VLM    peer vault state dir exists / a legacy archive names its root (1 0)
#   MOCK_VAULT_UNLISTED  1 = vera-state resolves but is not in the peer's veracrypt list
#   MOCK_PEER_MOUNTED    space-separated container names mounted on the peer
#   MOCK_SSH_REPLY       reply to the container state probe
#   MOCK_DPROBE_FAIL     1 = the plain/-d peer probe fails as a dropped ssh would
cat > "$BIN/ssh" <<'MOCK'
#!/usr/bin/env bash
if [ "${1:-}" = "-G" ]; then
  shift; target="$1"; user="$(id -un)"
  if [[ "$target" == *@* ]]; then user="${target%@*}"; target="${target##*@}"; fi
  echo "user $user"; echo "hostname $target"; echo "port 22"; exit 0
fi
cmd=""; for cmd; do :; done
case "$cmd" in
  *"vk=other"*)
    [ "${MOCK_DPROBE_FAIL:-0}" = 1 ] && exit 255
    echo "${MOCK_KIND:-dir} ${MOCK_VAULT:-none} ${MOCK_VEX:-1} 0 ${MOCK_VLM:-0}"; exit 0 ;;
  *"command -v veracrypt"*) exit 0 ;;
  *"veracrypt --text --list"*)
    for n in ${MOCK_PEER_MOUNTED:-}; do echo "1 /home/peer/volume/$n 1G /home/peer/mount/$n"; done
    if [ "${MOCK_VAULT:-none}" = link ] && [ "${MOCK_VAULT_UNLISTED:-0}" != 1 ]; then
      echo "2 /home/peer/volume/vera-state 256M /home/peer/mount/vera-state"
    fi
    exit 0 ;;
  *"unison -version"*) echo "unison version 2.54.0 (ocaml 5.4.1)"; exit 0 ;;
  *"test -L "*) exit 1 ;;
  *) printf '%s\n' "${MOCK_SSH_REPLY:-}"; exit 0 ;;
esac
MOCK
chmod +x "$BIN"/dscl "$BIN"/veracrypt "$BIN"/sudo "$BIN"/unison "$BIN"/ssh

make_ar() {  # <file> <root_host> <root_path> <h1> <p1> <h2> <p2>
  printf 'Unison archive format 23\nArchive for root //%s/%s synchronizing roots //%s/%s, //%s/%s\n' \
    "$2" "$3" "$4" "$5" "$6" "$7" > "$1"
  printf '\000\001\002body\n' >> "$1"
}

VSTATE="$H/mount/vera-state/.unison"
BOXROOT="$H/mount/box/box"
BOXSTATE="$H/mount/box/.unison"

list_vault() { echo "1: $H/volume/vera-state /dev/disk8 $H/mount/vera-state"; }
list_box()   { echo "2: $H/volume/box.hc /dev/disk9 $H/mount/box"; }

# Fresh fixture, the `vera mount` layout: the state vault and container `box`
# mounted, box relocated (its state dir holds an archive); `home` is a plain
# directory; an SSD volume exists.
setup() {
  rm -rf "$H" "$VOLS"
  mkdir -p "$H/.unison" "$H/volume" "$H/home" "$SSD" \
           "$H/mount/vera-state/vera-state" "$VSTATE" "$BOXROOT" "$BOXSTATE"
  : > "$H/volume/vera-state"
  : > "$H/volume/box.hc"
  ln -s "$H/mount/vera-state/vera-state" "$H/vera-state"
  ln -s "$BOXROOT" "$H/box"
  : > "$BOXSTATE/ar1111box"
  { list_vault; list_box; } > "$VC_LIST"
}
no_vault()        { rm -f "$H/vera-state" "$H/volume/vera-state"; list_box > "$VC_LIST"; }
vault_unmounted() { list_box > "$VC_LIST"; }
# The SSD's own container layout for box: a symlink, as `vera mount <SSD>` leaves it.
ssd_box_link()    { mkdir -p "$SSD/mount/box/box"; ln -s "$SSD/mount/box/box" "$SSD/box"; }

run_sync() {
  PATH="$BIN:$PATH" HOME="$H" VERA_SYNC_VOLUMES_DIR="$VOLS" env -u UNISON \
    "$PROJECT_ROOT/bin/sync_volumes.sh" "$@" 2>&1 </dev/null
}
summary_block() { sed -n '/^Per-repository outcomes:/,$p' <<< "$1"; }
summary_line()  { summary_block "$1" | grep -E "^  .*  $2\$" || true; }
unison_ran()    { grep -F "unison vera-sync" <<< "$1" | grep -qF "$H/$2 "; }

# expect <label> <name> <status> -- on $OUT / $RC from the last run: exit
# non-zero, exactly one summary line for <name>, carrying <status>, and no
# unison run for it.
expect() {
  local label="$1" name="$2" status="$3" line n
  line=$(summary_line "$OUT" "$name")
  n=$(printf '%s' "$line" | grep -c . || true)
  if [ "$RC" -ne 0 ] && [ "$n" -eq 1 ] && grep -qF "  $status  " <<< "$line" \
     && ! unison_ran "$OUT" "$name"; then
    pass "$label: '$status' listed, rc=$RC"
  else
    fail "$label: want rc!=0 and one '$status' line for '$name'; rc=$RC, summary:"
    summary_block "$OUT" | sed 's/^/    /'
    [ -n "$(summary_block "$OUT")" ] || printf '%s\n' "$OUT" | sed 's/^/    | /'
  fi
}

echo "== this node's placement, SSD mode =="

setup; no_vault
OUT=$(run_sync -d home SSD); RC=$?
expect "SSD, no state vault (the reported case, real run)" home "refused: no state vault"
OUT=$(run_sync --dry-run -d home SSD); RC=$?
expect "SSD, no state vault (--dry-run)" home "refused: no state vault"

setup; rm -rf "$VSTATE"
OUT=$(run_sync --dry-run -d home SSD); RC=$?
expect "SSD, vault without a state directory" home "refused: no state directory"

setup; vault_unmounted
OUT=$(run_sync --dry-run -d home SSD); RC=$?
expect "SSD, vault not mounted" home "skipped: state vault not mounted"

setup; mkdir -p "$SSD/home"
make_ar "$H/.unison/ar3333ssd" "$HOSTN" "$SSD/home" "$HOSTN" "$H/home" "$HOSTN" "$SSD/home"
OUT=$(run_sync --dry-run -d home SSD); RC=$?
expect "SSD, plain side with plaintext state" home "refused: plaintext unison state (local)"

setup; ssd_box_link; rm -rf "$BOXSTATE"
OUT=$(run_sync --dry-run -d box SSD); RC=$?
expect "SSD, container without a state directory" box "refused: no state directory"

setup; ssd_box_link; rm -f "$BOXSTATE/ar1111box"
make_ar "$H/.unison/ar4444box" "$HOSTN" "$BOXROOT" "$HOSTN" "$BOXROOT" "$HOSTN" "$SSD/box"
OUT=$(run_sync --dry-run -d box SSD); RC=$?
expect "SSD, container with plaintext state" box "refused: plaintext unison state (local)"

setup; mkdir -p "$SSD/box"
OUT=$(run_sync --dry-run -d box SSD); RC=$?
expect "SSD, container into a plain SSD directory" box "skipped: container to plain needs --plain-peer"

setup; ln -s "$SSD/mount/ssdlink/target" "$SSD/home"
OUT=$(run_sync --dry-run -d home --plain-peer home SSD); RC=$?
expect "SSD, --plain-peer side is a symlink" home "skipped: peer not plain"

echo "== this node's placement, remote mode =="

setup; no_vault
OUT=$(MOCK_VAULT=link run_sync --dry-run -r user@peer -d home); RC=$?
expect "remote, no state vault here" home "refused: no state vault"

setup; rm -rf "$VSTATE"
OUT=$(MOCK_VAULT=link run_sync --dry-run -r user@peer -d home); RC=$?
expect "remote, vault here without a state directory" home "refused: no state directory"

setup; vault_unmounted
OUT=$(MOCK_VAULT=link run_sync --dry-run -r user@peer -d home); RC=$?
expect "remote, vault here not mounted" home "skipped: state vault not mounted"

echo "== the peer's placement =="

setup
OUT=$(MOCK_PEER_MOUNTED=box MOCK_KIND=link MOCK_SSH_REPLY="0 0 4 0 0" run_sync --dry-run -r user@peer -d box); RC=$?
expect "peer container without a state directory" box "refused: no state directory on user@peer"

setup
OUT=$(MOCK_PEER_MOUNTED=box MOCK_KIND=link MOCK_SSH_REPLY="1 0 4 0 1" run_sync --dry-run -r user@peer -d box); RC=$?
expect "peer container with plaintext state" box "refused: plaintext unison state (user@peer)"

setup
OUT=$(MOCK_PEER_MOUNTED=box MOCK_KIND=link MOCK_SSH_REPLY="garbage" run_sync --dry-run -r user@peer -d box); RC=$?
expect "peer container state probe unreadable" box "skipped: remote state probe failed"

setup
OUT=$(MOCK_DPROBE_FAIL=1 run_sync --dry-run -r user@peer -d home); RC=$?
expect "-d peer probe failed" home "skipped: remote state probe failed"

setup
OUT=$(MOCK_VAULT=none run_sync --dry-run -r user@peer -d home); RC=$?
expect "plain peer with no state vault" home "refused: no state vault on user@peer"

setup
OUT=$(MOCK_VAULT=link MOCK_VEX=0 run_sync --dry-run -r user@peer -d home); RC=$?
expect "plain peer vault without a state directory" home "refused: no state directory on user@peer"

setup
OUT=$(MOCK_VAULT=link MOCK_VAULT_UNLISTED=1 run_sync --dry-run -r user@peer -d home); RC=$?
expect "plain peer vault not mounted" home "skipped: remote state vault not mounted"

setup
OUT=$(MOCK_VAULT=link MOCK_VLM=1 run_sync --dry-run -r user@peer -d home); RC=$?
expect "plain peer with plaintext state" home "refused: plaintext unison state (user@peer)"

setup
OUT=$(MOCK_KIND=link MOCK_VAULT=link run_sync --dry-run -r user@peer -d home --plain-peer home); RC=$?
expect "--plain-peer side on the peer is a symlink" home "skipped: peer not plain"

setup
OUT=$(MOCK_DPROBE_FAIL=1 run_sync --dry-run -r user@peer -d home --plain-peer home); RC=$?
expect "--plain-peer probe failed" home "skipped: remote state probe failed"

setup
OUT=$(MOCK_KIND=dir MOCK_VAULT=link run_sync --dry-run -r user@peer -d box); RC=$?
expect "container into a plain peer directory" box "skipped: container to plain needs --plain-peer"

echo "== a refused name beside one that syncs =="

setup; no_vault; ssd_box_link
OUT=$(run_sync --dry-run -d box -d home SSD); RC=$?
expect "mixed run, the refused name" home "refused: no state vault"
if summary_line "$OUT" box | grep -qF "  dry-run  " \
   && [ "$(summary_block "$OUT" | grep -c '^  ')" -eq 2 ]; then
  pass "mixed run: the syncing name is listed too (two lines)"
else
  fail "mixed run: want 'dry-run box' and two lines:"; summary_block "$OUT"
fi

if [ "$FAILED" -ne 0 ]; then
  echo "test_sync_refused_summary: FAILED"
  exit 1
fi
echo "test_sync_refused_summary: all checks passed"
