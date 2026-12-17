#!/usr/bin/env bash
# Unit test for vera_orphans (lib/common.sh): the shared orphan
# detection routine `vera clean` and `vera delete` use.
#
# Sources lib/common.sh into a scratch, canonicalized $HOME with a
# PATH-injected veracrypt mock and synthetic archive headers on
# leak-allowed /home/... peer paths. Never touches real containers, the
# real unison dirs or any host.
#
# COVERS: clean.residue

set -u

usage() {
  cat <<EOF
Usage: $0 [-h|--help]
  Unit test for vera_orphans: dangling symlink, empty mount dir, gone
  container root, gone plain root, a root that may return (not reported as
  gone), a root still present (not reported), vault not mounted (reported
  as not inspected), the name filter, and that the sorting helpers live in
  lib/common.sh only.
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

TEST_DIR=$(cd "$(mktemp -d /tmp/vu139_test.XXXX)" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
BIN="$TEST_DIR/bin"
VC_LIST="$TEST_DIR/vc_list"
VS="$H/mount/vera-state/.unison"   # the vault's state dir when mounted
TAB=$(printf '\t')

write_ar() {  # <file> <own root> <other root>
  printf 'Unison archive format 23\nArchive for root //thishost/%s synchronizing roots //peer/%s, //thishost/%s\n\001\002\003' \
    "$2" "$3" "$2" > "$1"
}

build_fixture() {
  rm -rf "$H" "$BIN"
  mkdir -p "$H/volume" "$H/mount" "$BIN"
  : > "$VC_LIST"
  # live, mounted container: never reported
  : > "$H/volume/live.hc"
  mkdir -p "$H/mount/live/live"
  ln -s "$H/mount/live/live" "$H/live"
  echo "2: $H/volume/live.hc /dev/disk9 $H/mount/live" >> "$VC_LIST"
  # container unmounted, file present: never reported
  : > "$H/volume/idle.hc"
  mkdir -p "$H/mount/idle"
  ln -s "$H/mount/idle/idle" "$H/idle"
  # gone container: dangling symlink + empty mount dir
  mkdir -p "$H/mount/gone"
  ln -s "$H/mount/gone/gone" "$H/gone"
  # gone container whose mount dir is not empty: symlink only
  mkdir -p "$H/mount/messy/leftover"
  ln -s "$H/mount/messy/messy" "$H/messy"
  # a user symlink that is not a mount link: never reported
  mkdir -p "$H/elsewhere"
  ln -s "$H/elsewhere" "$H/mine"
  # plain -d directory still present
  mkdir -p "$H/plain"

  cat > "$BIN/veracrypt" <<MOCK
#!/usr/bin/env bash
cat "$VC_LIST" 2>/dev/null
exit 0
MOCK
  chmod +x "$BIN/veracrypt"
}

vault_mounted() {
  mkdir -p "$H/mount/vera-state/vera-state" "$VS"
  : > "$H/volume/vera-state"
  ln -s "$H/mount/vera-state/vera-state" "$H/vera-state"
  echo "1: $H/volume/vera-state /dev/disk8 $H/mount/vera-state" >> "$VC_LIST"
  # gone container root
  write_ar "$VS/arGONEC" "$H/mount/gone/gone" "/home/peer/gone"
  echo fp > "$VS/fpGONEC"
  # gone plain root ($HOME/<name> itself)
  write_ar "$VS/arGONEP" "$H/oldplain" "/home/peer/oldplain"
  # root that may return: a detached volume
  write_ar "$VS/arMAY" "/Volumes/NoSuchSSD-vu139/away" "/home/peer/away"
  # root still present
  write_ar "$VS/arLIVE" "$H/plain" "/home/peer/plain"
  # container unmounted, file present: not gone
  write_ar "$VS/arIDLE" "$H/mount/idle/idle" "/home/peer/idle"
  # not an archive
  echo "not an archive" > "$VS/arJUNK"
}

vault_unmounted() {
  mkdir -p "$H/mount/vera-state"
  : > "$H/volume/vera-state"
  ln -s "$H/mount/vera-state/vera-state" "$H/vera-state"
}

# Run vera_orphans in a subshell with lib/common.sh sourced under the
# fixture's HOME, as an installed script would see it.
orphans() {
  PATH="$BIN:$PATH" HOME="$H" /bin/bash -c '
    set -u
    source "$1/lib/common.sh"
    shift
    vera_orphans "$@"' _ "$PROJECT_ROOT" "$H" "$@" 2>&1
}
has() {  # <output> <class> <name> <path> [<root>]
  local want="$2$TAB$3$TAB$4"
  [ $# -ge 5 ] && want="$want$TAB$5"
  grep -qF -- "$want" <<< "$1"
}

#############################################################################
echo "1. the sorting helpers live in lib/common.sh only"
for fn in container_file_in root_is_container root_may_return managed_root_name; do
  grep -q "^$fn()" lib/common.sh || fail "$fn not defined in lib/common.sh"
  grep -q "^$fn()" bin/clean_state.sh && fail "$fn still defined in bin/clean_state.sh"
done
grep -q "^vera_orphans()" lib/common.sh && pass "helpers and vera_orphans in lib/common.sh" \
  || fail "vera_orphans not defined in lib/common.sh"

#############################################################################
echo "2. vault mounted: every class, nothing live reported"
build_fixture; vault_mounted
out=$(orphans); rc=$?
[ "$rc" -eq 0 ] || fail "vera_orphans exited $rc"
bad=$(awk -F'\t' 'NF != 6' <<< "$out")
[ -z "$bad" ] && pass "every line has six tab-separated fields" || fail "malformed lines: $bad"
has "$out" dangling-symlink gone "$H/gone" && pass "dangling symlink" \
  || fail "dangling symlink not reported: $out"
has "$out" dangling-symlink messy "$H/messy" || fail "messy symlink not reported: $out"
has "$out" empty-mount-dir gone "$H/mount/gone" && pass "empty mount dir" \
  || fail "empty mount dir not reported: $out"
grep -qF "$H/mount/messy$TAB" <<< "$out" && fail "non-empty mount dir reported: $out"
has "$out" vault-archive-gone-container gone "$VS/arGONEC" "$H/mount/gone/gone$TAB//peer//home/peer/gone" \
  && pass "gone container root" || fail "gone container root: $out"
has "$out" vault-archive-gone-plain oldplain "$VS/arGONEP" "$H/oldplain" \
  && pass "gone plain root" || fail "gone plain root: $out"
has "$out" root-may-return away "$VS/arMAY" "/Volumes/NoSuchSSD-vu139/away" \
  && grep -qF "volume /Volumes/NoSuchSSD-vu139 is not attached" <<< "$out" \
  && pass "root that may return reported as such" || fail "may-return: $out"
grep -F "$VS/arMAY" <<< "$out" | grep -q "gone" && fail "may-return root reported as gone"
for x in arLIVE arIDLE arJUNK fpGONEC; do
  grep -qF "$VS/$x" <<< "$out" && fail "reported $x: $out"
done
for x in "$H/live" "$H/idle" "$H/mine" "$H/mount/live" "$H/mount/idle" "$H/vera-state"; do
  grep -qF "$TAB$x$TAB" <<< "$out" && fail "reported $x: $out"
done
grep -q "^vault-not-mounted" <<< "$out" && fail "vault-not-mounted with the vault mounted"
pass "present root, idle container, junk header and live links not reported"
[ "$(orphans)" = "$out" ] && pass "output is stable across runs" || fail "output not stable"

#############################################################################
echo "3. name filter"
out=$(orphans gone)
has "$out" dangling-symlink gone "$H/gone" && has "$out" empty-mount-dir gone "$H/mount/gone" \
  && has "$out" vault-archive-gone-container gone "$VS/arGONEC" \
  && [ "$(wc -l <<< "$out" | tr -d ' ')" -eq 3 ] \
  && pass "filter 'gone' reports only gone's three findings" || fail "filter gone: $out"
out=$(orphans oldplain live)
[ "$out" = "$(printf 'vault-archive-gone-plain\toldplain\t%s\t%s\t//peer//home/peer/oldplain\tplain root no longer exists' "$VS/arGONEP" "$H/oldplain")" ] \
  && pass "filter 'oldplain live' reports only oldplain" || fail "filter oldplain live: $out"
out=$(orphans nosuch)
[ -z "$out" ] && pass "unknown name reports nothing" || fail "filter nosuch: $out"

#############################################################################
echo "4. vault not mounted: reported as not inspected"
build_fixture; vault_unmounted
out=$(orphans)
has "$out" vault-not-mounted vera-state "$H/vera-state" && pass "vault-not-mounted reported" \
  || fail "vault-not-mounted: $out"
grep -q "^vault-archive\|^root-may-return" <<< "$out" && fail "archives reported with the vault unmounted"
has "$out" dangling-symlink gone "$H/gone" || fail "symlinks not reported with the vault unmounted"
out=$(orphans gone)
has "$out" vault-not-mounted vera-state "$H/vera-state" \
  && pass "vault-not-mounted reported whatever the filter" || fail "filtered vault-not-mounted: $out"

#############################################################################
echo "5. no vault at all: nothing about a vault"
build_fixture
out=$(orphans)
grep -q "^vault-" <<< "$out" && fail "vault line with no vault: $out"
has "$out" dangling-symlink gone "$H/gone" && pass "no vault: links reported, no vault line" \
  || fail "no vault: $out"

#############################################################################
echo "6. read-only"
build_fixture; vault_mounted
before=$(cd "$H" && find . -print | LC_ALL=C sort)
orphans >/dev/null
[ "$(cd "$H" && find . -print | LC_ALL=C sort)" = "$before" ] && pass "nothing changed" \
  || fail "vera_orphans changed the tree"

#############################################################################
echo "9. a leftover link written relative or with a trailing slash is still a mount link"
build_fixture; vault_mounted
mkdir -p "$H/mount/relgone"
ln -s "mount/relgone/relgone/" "$H/relgone"
ln -s "mount/elsewhere-rel" "$H/relmine"
out=$(orphans)
has "$out" dangling-symlink relgone "$H/relgone" && pass "relative trailing-slash leftover link reported" \
  || fail "relative leftover link not reported: $out"
grep -qF "$H/relmine" <<< "$out" && fail "relative user link reported: $out" \
  || pass "relative link elsewhere not reported"

if [ "$FAILED" -ne 0 ]; then
  echo "test_orphans: FAILED"
  exit 1
fi
echo "test_orphans: all passed"
