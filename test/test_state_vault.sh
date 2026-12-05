#!/usr/bin/env bash
# Test script: the per-node state vault.
#
# COVERS: create.container
# COVERS: mount.containers
# COVERS: unmount.containers
# COVERS: sync.state-relocation
# COVERS: sync.supported-pairings
# COVERS: sync.additional-dirs
# COVERS: sync.state-migration
# COVERS: diag.sync-subcommand
# COVERS: safety.no-plaintext-state-fallback
#
# The vault is a small container named `vera-state` whose state directory
# holds the unison state of every side with no container of its own: pure
# `-d` pairs and the plain side of a hybrid pair. Design D1-D9 and R1-R6 in
# the design record. Covered here:
#   - lifecycle: `vera create --vault`, the reserved name, mounted first,
#     dismounted last, never on an SSD, never a repo or a -c target
#   - placement on this node (D5, R4) and on the peer (D6, R2), with the
#     hybrid pairs in both directions
#   - `vera migrate-state` into the vault (D7), resumable after interruption
#   - `vera diag sync` reports `vault`
#
# Synthetic $HOME (canonical, pwd -P) with PATH-injected dscl / veracrypt /
# sudo / ssh / unison mocks, --dry-run (print, do not execute) for sync, synthetic
# archive headers for migrate-state. No real containers, network or sudo.
# The ssh mock matches command strings and never evaluates them: it proves
# what is asked and what -servercmd is sent, not that a live responder honors
# it (the phase's three-node check does that).

set -u

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1

FAILED=0
fail() { echo "Test failed: $*"; FAILED=1; }
pass() { echo "  ok: $*"; }

TEST_DIR=$(mktemp -d /tmp/vu101_test.XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
BIN="$TEST_DIR/bin"
SSH_LOG="$TEST_DIR/ssh.log"
VC_LOG="$TEST_DIR/vc.log"
VC_LIST="$TEST_DIR/vclist"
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

# veracrypt: --list prints $VC_LIST; --create touches the file; --mount
# creates the internal directory (as a real filesystem would show it after
# `vera create`); every call is logged.
cat > "$BIN/veracrypt" <<MOCK
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$VC_LOG"
mode=""; path=""; mp=""
for a in "\$@"; do
  case "\$a" in --list|--create|--mount|--dismount) mode="\$a" ;; esac
done
case "\$mode" in
  --list) cat "$VC_LIST" 2>/dev/null ;;
  --create)
    seen=0
    for a in "\$@"; do
      if [ "\$seen" = 1 ] && [ "\${a#-}" = "\$a" ]; then : > "\$a"; break; fi
      [ "\$a" = --create ] && seen=1
    done ;;
  --mount)
    seen=0; n=0
    for a in "\$@"; do
      if [ "\$seen" = 1 ] && [ "\${a#-}" = "\$a" ]; then
        n=\$((n+1)); [ "\$n" = 1 ] && path="\$a"; [ "\$n" = 2 ] && mp="\$a"
      fi
      [ "\$a" = --mount ] && seen=1
    done
    b=\$(basename "\$path"); mkdir -p "\$mp/\${b%.*}" ;;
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
#   MOCK_VEX MOCK_VMP MOCK_VLM   vault state exists / staging / legacy archive (1 0 0)
#   MOCK_VAULT_UNLISTED  1 = vera-state is a resolving link but not in the peer's veracrypt list
#   MOCK_PEER_MOUNTED    space-separated container names mounted on the peer
#   MOCK_SSH_REPLY       reply to remote_state_probe (a container peer)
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
    echo "\${MOCK_KIND:-dir} \${MOCK_VAULT:-none} \${MOCK_VEX:-1} \${MOCK_VMP:-0} \${MOCK_VLM:-0}"; exit 0 ;;
  *"command -v veracrypt"*) [ "\${MOCK_NO_VC:-0}" = 1 ] && exit 1; exit 0 ;;
  *"veracrypt --text --list"*)
    for n in \${MOCK_PEER_MOUNTED:-}; do echo "1 /home/peer/volume/\$n 1G /home/peer/mount/\$n"; done
    if [ "\${MOCK_VAULT:-none}" = link ] && [ "\${MOCK_VAULT_UNLISTED:-0}" != 1 ]; then
      echo "2 /home/peer/volume/vera-state 256M /home/peer/mount/vera-state"
    fi
    exit 0 ;;
  *"unison -version"*) echo "unison version 2.54.0 (ocaml 5.4.1)"; exit 0 ;;
  *"test -L "*) exit 1 ;;
  *) printf '%s\n' "\${MOCK_SSH_REPLY:-}"; exit 0 ;;
esac
MOCK
chmod +x "$BIN"/dscl "$BIN"/veracrypt "$BIN"/sudo "$BIN"/unison "$BIN"/ssh

make_ar() {  # <file> <root_host> <root_path> <h1> <p1> <h2> <p2>
  printf 'Unison archive format 23\nArchive for root //%s/%s synchronizing roots //%s/%s, //%s/%s\n' \
    "$2" "$3" "$4" "$5" "$6" "$7" > "$1"
  printf '\000\001\002body-%s\n' "$(basename "$1")" >> "$1"
}

VSTATE="$H/mount/vera-state/.unison"          # the vault's state dir on disk
VSTATE_EXPR="$H/vera-state/../.unison"         # how vera sync names it
BOXROOT="$H/mount/box/box"
BOXSTATE="$H/mount/box/.unison"
BOX_EXPR="$H/box/../.unison"

list_vault() { echo "1: $H/volume/vera-state /dev/disk8 $H/mount/vera-state"; }
list_box()   { echo "2: $H/volume/box.hc /dev/disk9 $H/mount/box"; }

# Fresh fixture: vault and box mounted (the `vera mount` layout), box
# relocated; home is a plain directory; one unrelated legacy archive.
setup() {
  rm -rf "$H" "$VOLS"
  : > "$VC_LOG"
  mkdir -p "$H/.unison" "$H/volume" "$H/home" \
           "$H/mount/vera-state/vera-state" "$VSTATE" "$BOXROOT" "$BOXSTATE"
  : > "$H/volume/vera-state"
  : > "$H/volume/box.hc"
  ln -s "$H/mount/vera-state/vera-state" "$H/vera-state"
  ln -s "$BOXROOT" "$H/box"
  : > "$BOXSTATE/ar1111box"
  : > "$H/.unison/ar0000other"
  { list_vault; list_box; } > "$VC_LIST"
}
vault_unmounted() { list_box > "$VC_LIST"; }          # symlink stays (unmount removes none)
no_vault() { rm -f "$H/vera-state" "$H/volume/vera-state"; list_box > "$VC_LIST"; }

run_bin() {  # <script> args...
  local s="$1"; shift
  PATH="$BIN:$PATH" HOME="$H" VERA_SYNC_VOLUMES_DIR="$VOLS" env -u UNISON \
    "$PROJECT_ROOT/bin/$s" "$@" 2>&1 </dev/null
}
run_sync() { : > "$SSH_LOG"; run_bin sync_volumes.sh "$@"; }
run_migrate() { run_bin migrate_state.sh "$@"; }
unison_lines() { grep -F "Would run" <<< "$1" | grep -F "unison vera-sync" | grep -F "$H/$2 " || true; }
unison_dir_of() { sed -n 's/.*env UNISON=\([^ ]*\) unison vera-sync.*/\1/p' <<< "$1"; }
summary_line() { sed -n '/^Per-repository outcomes:/,$p' <<< "$1" | grep -E "  $2\$" || true; }
dictated_vault() { grep -qF -- "-servercmd" <<< "$1" && grep -qF "vera-state/../.unison" <<< "${1#*-servercmd}"; }

#############################################################################
# 1. vera create --vault
#############################################################################
setup
rm -rf "$H/volume" "$H/mount" "$H/vera-state"
o=$(VERA_PASSWORD=pw run_bin create_veracrypt.sh --vault)
if [ -f "$H/volume/vera-state" ] && grep -qF -- "--size 256M" "$VC_LOG" \
   && [ -d "$H/mount/vera-state/.unison" ]; then
  pass "create --vault: 'vera-state' at the default size 256M, state dir created"
else
  fail "create --vault: $o"; cat "$VC_LOG"
fi
o=$(VERA_PASSWORD=pw run_bin create_veracrypt.sh --vault); rc=$?
if [ "$rc" -ne 0 ] && grep -qF "already has a state vault" <<< "$o"; then
  pass "create --vault refuses a second vault"
else
  fail "second vault not refused (rc=$rc): $o"
fi
o=$(VERA_PASSWORD=pw run_bin create_veracrypt.sh -s 1G vera-state); rc=$?
if [ "$rc" -ne 0 ] && grep -qF "reserved for the state vault" <<< "$o"; then
  pass "the reserved name is refused without --vault"
else
  fail "create vera-state without --vault (rc=$rc): $o"
fi
o=$(VERA_PASSWORD=pw run_bin create_veracrypt.sh --vault other); rc=$?
if [ "$rc" -ne 0 ] && grep -qF "takes no container name" <<< "$o"; then
  pass "--vault with a name is refused"
else
  fail "--vault with a name (rc=$rc): $o"
fi
rm -rf "$H/volume"; : > "$VC_LOG"
(VERA_PASSWORD=pw run_bin create_veracrypt.sh --vault -s 64M -v vaults >/dev/null)
if [ -f "$H/vaults/vera-state" ] && grep -qF -- "--size 64M" "$VC_LOG"; then
  pass "create --vault honors -s and -v (R6)"
else
  fail "create --vault -s/-v: $(cat "$VC_LOG")"
fi
if run_bin create_veracrypt.sh --help | grep -qF -- "--vault"; then
  pass "create --help documents --vault"
else
  fail "create --help lacks --vault"
fi

#############################################################################
# 2. vera mount: vault first; never from an SSD. vera unmount: vault last.
#############################################################################
setup
rm -rf "$H/mount" "$H/vera-state" "$H/box"
: > "$VC_LIST"; : > "$H/volume/aaa.hc"; : > "$VC_LOG"
(VERA_PASSWORD=pw run_bin mount_veracrypt.sh >/dev/null)
first=$(grep -F -- "--mount" "$VC_LOG" | head -1)
if grep -qF "$H/volume/vera-state " <<< "$first" && [ -L "$H/vera-state" ] \
   && [ -d "$H/mount/vera-state/.unison" ]; then
  pass "mount: the vault is mounted first, with its symlink and state dir"
else
  fail "mount order: $(grep -F -- --mount "$VC_LOG")"
fi
mkdir -p "$VOLS/SSD/volume"; : > "$VOLS/SSD/volume/vera-state"; : > "$VOLS/SSD/volume/c1"; : > "$VC_LOG"
o=$(VERA_PASSWORD=pw run_bin mount_veracrypt.sh SSD)
if ! grep -qF "SSD/volume/vera-state" "$VC_LOG" && grep -qF "SSD/volume/c1" "$VC_LOG" \
   && grep -qF "never on an SSD" <<< "$o"; then
  pass "mount SSD: a vault file there is skipped with a warning"
else
  fail "mount SSD vault: $o"
fi
{ list_vault; list_box; } > "$VC_LIST"; : > "$VC_LOG"
run_bin unmount_veracrypt.sh >/dev/null
last=$(grep -F -- "--dismount" "$VC_LOG" | tail -1)
if grep -qF "vera-state" <<< "$last" && [ "$(grep -cF -- --dismount "$VC_LOG")" -eq 2 ]; then
  pass "unmount: the vault is dismounted last"
else
  fail "unmount order: $(cat "$VC_LOG")"
fi

#############################################################################
# 3. Never a repo: not discovered, -d refused, -c refused.
#############################################################################
setup
o=$(run_sync --dry-run -r user@peer -a)
if ! grep -qF "Discovered VeraCrypt container(s): vera-state" <<< "$o" \
   && [ -z "$(unison_lines "$o" vera-state)" ]; then
  pass "sync: the mounted vault is not discovered as a container"
else
  fail "vault discovered as a repo: $o"
fi
o=$(run_sync --dry-run -r user@peer -d vera-state); rc=$?
if [ "$rc" -ne 0 ] && grep -qF "is the state vault" <<< "$o"; then
  pass "sync -d vera-state is refused"
else
  fail "-d vera-state (rc=$rc): $o"
fi
o=$(run_migrate -c vera-state --yes); rc=$?
if [ "$rc" -ne 0 ] && grep -qF "is the state vault, not a container" <<< "$o"; then
  pass "migrate-state -c vera-state is refused"
else
  fail "-c vera-state (rc=$rc): $o"
fi

#############################################################################
# 4. Placement, remote mode. Pure -d pair, both sides with a vault.
#############################################################################
setup
o=$(MOCK_KIND=dir MOCK_VAULT=link run_sync --dry-run -r user@peer -d home)
hl=$(unison_lines "$o" home)
if [ "$(unison_dir_of "$hl")" = "$VSTATE_EXPR" ] && dictated_vault "$hl" \
   && summary_line "$o" home | grep -qE "^  dry-run  +home$" \
   && [ "$(grep -cF "vk=other" "$SSH_LOG")" -eq 1 ]; then
  pass "pure -d pair, both vaults: this side and the peer both in their vaults, one probe"
else
  fail "pure -d pair with vaults: $hl / $(summary_line "$o" home)"; echo "$o"
fi
expected=$(PATH="$BIN:$PATH" HOME="$H" bash -c 'source lib/common.sh; remote_servercmd_for_container vera-state')
if [ "$expected" = "env UNISON=\"\$HOME\"/'vera-state/../.unison' unison" ]; then
  pass "the vault's -servercmd is remote_servercmd_for_container's (\$HOME left for the peer)"
else
  fail "unexpected vault servercmd: $expected"
fi

# Peer without a vault: REFUSED, naming the host and the verb.
o=$(MOCK_KIND=dir MOCK_VAULT=none run_sync --dry-run -r user@peer -d home); rc=$?
if [ -z "$(unison_lines "$o" home)" ] && [ "$rc" -ne 0 ] \
   && summary_line "$o" home | grep -qF "refused: no state vault on user@peer" \
   && grep -qF "user@peer has no state vault" <<< "$o" \
   && grep -qF "vera create --vault" <<< "$o"; then
  pass "peer with no vault: refused, naming the host and 'vera create --vault'"
else
  fail "peer with no vault (rc=$rc): $(summary_line "$o" home)"; echo "$o"
fi
# Peer vault mounted but without a state directory: refused, naming the host.
o=$(MOCK_KIND=dir MOCK_VAULT=link MOCK_VEX=0 run_sync --dry-run -r user@peer -d home)
if [ -z "$(unison_lines "$o" home)" ] \
   && summary_line "$o" home | grep -qF "refused: no state directory on user@peer" \
   && grep -qF "On user@peer, run 'vera migrate-state'" <<< "$o"; then
  pass "peer vault with no state dir: refused, naming the host and 'vera migrate-state'"
else
  fail "peer vault no state dir: $(summary_line "$o" home)"; echo "$o"
fi
# Peer vault, but its legacy dir still names its root: the peer lags, refused.
o=$(MOCK_KIND=dir MOCK_VAULT=link MOCK_VLM=1 run_sync --dry-run -r user@peer -d home); rc=$?
if [ -z "$(unison_lines "$o" home)" ] && [ "$rc" -ne 0 ] \
   && summary_line "$o" home | grep -qF "refused: needs migration (user@peer)" \
   && grep -qF "vera migrate-state" <<< "$o"; then
  pass "peer vault with a legacy archive of the root: peer lags, refused naming 'vera migrate-state'"
else
  fail "peer lagging: $(summary_line "$o" home)"
fi
# Skips: peer vault dangling, unlisted, mid-migration; failed probe.
for c in "MOCK_VAULT=dangling|skipped: remote state vault not mounted" \
         "MOCK_VAULT=link MOCK_VAULT_UNLISTED=1|skipped: remote state vault not mounted" \
         "MOCK_VAULT=link MOCK_VMP=1|skipped: remote migration in progress" \
         "MOCK_KIND=bogus|skipped: remote state probe failed"; do
  envs="${c%%|*}"; want="${c#*|}"
  # shellcheck disable=SC2086
  o=$(env MOCK_KIND=dir $envs bash -c "$(declare -f run_sync run_bin); SSH_LOG='$SSH_LOG' BIN='$BIN' H='$H' VOLS='$VOLS' PROJECT_ROOT='$PROJECT_ROOT' run_sync --dry-run -r user@peer -d home")
  if summary_line "$o" home | grep -qF "$want" && [ -z "$(unison_lines "$o" home)" ]; then
    pass "peer ($envs): $want"
  else
    fail "peer ($envs): expected '$want': $(summary_line "$o" home)"
  fi
done

#############################################################################
# 5. Hybrid pairs, both directions.
#############################################################################
# Plain here (vault), container there (relocated).
o=$(MOCK_PEER_MOUNTED=home MOCK_KIND=link MOCK_VAULT=link MOCK_SSH_REPLY="1 1 0 0 0" \
    run_sync --dry-run -r user@peer -d home)
hl=$(unison_lines "$o" home)
if [ "$(unison_dir_of "$hl")" = "$VSTATE_EXPR" ] && grep -qF "home/../.unison" <<< "${hl#*-servercmd}" \
   && ! grep -qF "vera-state" <<< "${hl#*-servercmd}"; then
  pass "hybrid P(here)-C(peer): this side in the vault, the peer in its container"
else
  fail "hybrid P-C: $hl"
fi
# Container here (-d box, relocated), plain there (vault). Container to plain
# needs --plain-peer box since v3.0.0.
o=$(MOCK_KIND=dir MOCK_VAULT=link run_sync --dry-run -r user@peer -d box --plain-peer box)
bl=$(unison_lines "$o" box)
if [ "$(unison_dir_of "$bl")" = "$BOX_EXPR" ] && dictated_vault "$bl"; then
  pass "hybrid C(here)-P(peer) (R3): this side in the container, the peer in its vault"
else
  fail "hybrid C-P: $bl"; echo "$o"
fi

#############################################################################
# 6. This node's vault: absent, dangling, lagging, mid-migration.
#############################################################################
setup; no_vault
mkdir -p "$H/home2"
o=$(MOCK_KIND=dir MOCK_VAULT=link run_sync --dry-run -r user@peer -d home -d home2); rc=$?
if [ -z "$(unison_lines "$o" home)" ] && [ -z "$(unison_lines "$o" home2)" ] && [ "$rc" -ne 0 ] \
   && summary_line "$o" home | grep -qF "refused: no state vault" \
   && summary_line "$o" home2 | grep -qF "refused: no state vault" \
   && grep -qF "vera create --vault" <<< "$o"; then
  pass "no vault here: every plain side refused, naming 'vera create --vault'"
else
  fail "no local vault (rc=$rc): $(summary_line "$o" home)"; echo "$o"
fi
# No local bypass: --allow-unvaulted-peer covers the remote half only.
o=$(run_sync --dry-run -r user@peer -d home --allow-unvaulted-peer)
if [ -z "$(unison_lines "$o" home)" ] && summary_line "$o" home | grep -qF "refused: no state vault"; then
  pass "no vault here, --allow-unvaulted-peer: still refused (no local bypass)"
else
  fail "no local vault under --allow-unvaulted-peer: $(summary_line "$o" home)"
fi
# Vault mounted, no state directory: refused, naming migrate-state.
setup; rm -rf "$VSTATE"
o=$(MOCK_KIND=dir MOCK_VAULT=link run_sync --dry-run -r user@peer -d home)
if [ -z "$(unison_lines "$o" home)" ] \
   && summary_line "$o" home | grep -qF "refused: no state directory" \
   && grep -qF "vera migrate-state" <<< "$o"; then
  pass "vault with no state dir here: refused, naming 'vera migrate-state'"
else
  fail "local vault no state dir: $(summary_line "$o" home)"; echo "$o"
fi
setup; vault_unmounted
o=$(MOCK_KIND=dir run_sync --dry-run -r user@peer -d home)
if summary_line "$o" home | grep -qF "skipped: state vault not mounted" \
   && [ -z "$(unison_lines "$o" home)" ]; then
  pass "vault exists but is not mounted: skipped, never an empty archive set"
else
  fail "dangling vault not skipped: $o"
fi
setup
make_ar "$H/.unison/ar2222home" "$HOSTN" "$H/home" "$HOSTN" "$H/home" "peer" "/Users/test/x/home"
o=$(MOCK_KIND=dir MOCK_VAULT=link run_sync --dry-run -r user@peer -d home); rc=$?
if [ -z "$(unison_lines "$o" home)" ] && [ "$rc" -ne 0 ] \
   && summary_line "$o" home | grep -qF "refused: needs migration (local)" \
   && grep -qF "vera migrate-state" <<< "$o"; then
  pass "legacy archive names this root: refused, naming 'vera migrate-state'"
else
  fail "local lagging: $(summary_line "$o" home)"
fi
setup
mkdir -p "$VSTATE/.migrate-staging"
o=$(MOCK_KIND=dir MOCK_VAULT=link run_sync --dry-run -r user@peer -d home)
if summary_line "$o" home | grep -qF "skipped: migration in progress"; then
  pass "interrupted migration into the vault: plain repos skipped"
else
  fail "vault staging not skipped: $o"
fi
# --plain-peer home. This side still follows its own rule;
# the peer is probed as a plain peer. A peer with no vault keeps plaintext
# state only under the explicit --allow-unvaulted-peer: nothing
# dictated. Without it a peer with no vault is refused, veracrypt or not
# (test_peer_plain.sh 5).
setup
o=$(MOCK_NO_VC=1 run_sync --dry-run -r user@peer -d home --plain-peer home --allow-unvaulted-peer)
hl=$(unison_lines "$o" home)
if [ "$(unison_dir_of "$hl")" = "$VSTATE_EXPR" ] && ! grep -qF -- "-servercmd" <<< "$hl" \
   && grep -qF "vk=other" "$SSH_LOG"; then
  pass "--plain-peer, peer without veracrypt: this side in its vault, peer probed, nothing dictated"
else
  fail "--plain-peer, no peer veracrypt: $hl"; echo "$o"
fi
o=$(run_sync --dry-run -r user@peer -d home --plain-peer home)
if [ -z "$(unison_lines "$o" home)" ] \
   && summary_line "$o" home | grep -qF "refused: no state vault on user@peer"; then
  pass "--plain-peer, peer runs veracrypt but has no vault: refused (lock close)"
else
  fail "--plain-peer, veracrypt peer with no vault: $(summary_line "$o" home)"; echo "$o"
fi
# --plain-peer against a peer that runs veracrypt with its vault mounted
# dictates the peer's vault, so a peer that ran migrate-state keeps its pair.
o=$(MOCK_VAULT=link run_sync --dry-run -r user@peer -d home --plain-peer home)
hl=$(unison_lines "$o" home)
if [ "$(unison_dir_of "$hl")" = "$VSTATE_EXPR" ] && dictated_vault "$hl"; then
  pass "--plain-peer, peer vault mounted: the peer is dictated its vault (R5 closed)"
else
  fail "--plain-peer, peer vault mounted: $hl"; echo "$o"
fi

#############################################################################
# 7. SSD mode (R4): both roots on this node; both archives land together.
#############################################################################
setup
mkdir -p "$VOLS/SSD/home"
o=$(run_sync --dry-run -d home SSD); hl=$(unison_lines "$o" home)
if [ "$(unison_dir_of "$hl")" = "$VSTATE_EXPR" ]; then
  pass "SSD plain pair, no legacy archive: in the vault"
else
  fail "SSD plain pair: $hl"; echo "$o"
fi
make_ar "$H/.unison/ar3333ssd" "$HOSTN" "$VOLS/SSD/home" "$HOSTN" "$H/home" "$HOSTN" "$VOLS/SSD/home"
o=$(run_sync --dry-run -d home SSD); hl=$(unison_lines "$o" home)
if [ -z "$hl" ] && summary_line "$o" home | grep -qF "refused: needs migration (local)"; then
  pass "SSD plain pair, legacy archive names the SSD root: refused (halves stay together)"
else
  fail "SSD legacy by the second root: $hl / $(summary_line "$o" home)"
fi

#############################################################################
# 8. vera migrate-state into the vault (D7).
#############################################################################
mig_setup() {
  setup
  mkdir -p "$VOLS/SSD/home"
  : > "$H/volume/gone.hc"                                     # an unmounted container
  make_ar "$H/.unison/arAAAAhome" "$HOSTN" "$H/home" "$HOSTN" "$H/home" "peer" "/Users/test/x/home"
  echo fp > "$H/.unison/fpAAAAhome"
  make_ar "$H/.unison/arBBBBssd1" "$HOSTN" "$H/home" "$HOSTN" "$H/home" "$HOSTN" "$VOLS/SSD/home"
  make_ar "$H/.unison/arCCCCssd2" "$HOSTN" "$VOLS/SSD/home" "$HOSTN" "$H/home" "$HOSTN" "$VOLS/SSD/home"
  make_ar "$H/.unison/arDDDDbox" "$HOSTN" "$BOXROOT" "$HOSTN" "$BOXROOT" "peer" "/Users/test/x/mount/box/box"
  make_ar "$H/.unison/arEEEEdead" "$HOSTN" "$TEST_DIR/no/such/plain" "$HOSTN" "$TEST_DIR/no/such/plain" "peer" "/Users/test/x/p"
  make_ar "$H/.unison/arFFFFgone" "$HOSTN" "$H/mount/gone/gone" "$HOSTN" "$H/mount/gone/gone" "peer" "/Users/test/x/gone"
}
mig_setup
before=$(ls "$H/.unison")
o=$(run_migrate --dry-run)
if [ "$(ls "$H/.unison")" = "$before" ] && grep -qF "vera-state: move" <<< "$o"; then
  pass "migrate --dry-run: plans the vault move, changes nothing"
else
  fail "dry-run: $o"
fi
o=$(run_migrate --yes); rc=$?
if [ "$rc" -eq 0 ] && [ -f "$VSTATE/arAAAAhome" ] && [ -f "$VSTATE/fpAAAAhome" ] \
   && [ -f "$VSTATE/arBBBBssd1" ] && [ -f "$VSTATE/arCCCCssd2" ] \
   && [ ! -e "$H/.unison/arAAAAhome" ] && [ ! -e "$H/.unison/fpAAAAhome" ]; then
  pass "migrate: plain-side archives (remote and both SSD halves) move into the vault with their fp*"
else
  fail "migrate into vault (rc=$rc): $o"; ls "$VSTATE" "$H/.unison"
fi
if [ -f "$H/mount/box/.unison/arDDDDbox" ] && [ ! -e "$VSTATE/arDDDDbox" ]; then
  pass "migrate: a container's archive goes to the container, not the vault"
else
  fail "box archive misplaced"
fi
if [ -f "$H/.unison/arEEEEdead" ] && grep -qF "arEEEEdead: root" <<< "$o" && grep -qF "vera clean" <<< "$o" \
   && [ -f "$H/.unison/arFFFFgone" ] && ! grep -qF "arFFFFgone" <<< "$o"; then
  pass "migrate: a gone plain root is left for vera clean; an unmounted container's archive is not reported"
else
  fail "dead/unmounted handling: $o"
fi
if grep -qF "peer syncs a plain pair with this node" <<< "$o" && grep -qF "v2.4.0 or later" <<< "$o"; then
  pass "migrate: names the plain-pair peer that must run v2.4.0+ (D8)"
else
  fail "peer note missing: $o"
fi
o=$(MOCK_KIND=dir MOCK_VAULT=link run_sync --dry-run -r user@peer -d home)
d=$(unison_dir_of "$(unison_lines "$o" home)")
if [ "$d" = "$VSTATE_EXPR" ] && [ -f "$VSTATE/arAAAAhome" ]; then
  pass "after migrate, sync uses the vault, which holds the pair's archive"
else
  fail "post-migrate sync uses '$d'"
fi
o=$(run_migrate --yes)
if grep -qE "already migrated +vera-state" <<< "$o"; then
  pass "migrate: a second run reports the vault already migrated"
else
  fail "second run: $o"
fi

# SSD detached: both halves stay together, untouched.
mig_setup; rm -rf "$VOLS"
o=$(run_migrate --yes)
if [ -f "$H/.unison/arBBBBssd1" ] && [ -f "$H/.unison/arCCCCssd2" ] && [ -f "$VSTATE/arAAAAhome" ]; then
  pass "migrate: an SSD pair whose SSD is detached stays (both halves); others still move"
else
  fail "detached SSD pair: $(ls "$H/.unison" "$VSTATE")"
fi

# No vault: reported, nothing moved, not a failure.
mig_setup; no_vault
o=$(run_migrate --yes); rc=$?
if [ "$rc" -eq 0 ] && [ -f "$H/.unison/arAAAAhome" ] && grep -qF "no state vault ('vera create --vault'" <<< "$o"; then
  pass "migrate with no vault: plain archives reported and left in place"
else
  fail "no vault migrate (rc=$rc): $o"
fi

# -c skips the vault pass.
mig_setup
run_migrate -c box --yes >/dev/null
if [ -f "$H/.unison/arAAAAhome" ] && [ ! -e "$VSTATE/arAAAAhome" ]; then
  pass "migrate -c box: the vault pass does not run"
else
  fail "-c ran the vault pass"
fi

# Interrupted after the first rename: sync holds off, a re-run finishes.
# box's archive is removed so the first rename is the vault's (the abort
# counter is per run, not per container). A subshell, because under `sh`
# (bash's POSIX mode) a prefix assignment on a function call outlives it.
mig_setup
rm -f "$H/.unison/arDDDDbox"
(VERA_MIGRATE_TEST_ABORT=rename:1 run_migrate --yes >/dev/null 2>&1)
if [ -d "$VSTATE/.migrate-staging" ]; then
  pass "interrupted vault migration leaves its staging dir"
else
  fail "no staging dir after an interrupted vault migration"
fi
o=$(MOCK_KIND=dir MOCK_VAULT=link run_sync --dry-run -r user@peer -d home)
if summary_line "$o" home | grep -qF "skipped: migration in progress"; then
  pass "sync skips plain repos while the vault migration is interrupted"
else
  fail "sync during interrupted vault migration: $(summary_line "$o" home)"
fi
o=$(run_migrate --yes); rc=$?
if [ "$rc" -eq 0 ] && [ ! -d "$VSTATE/.migrate-staging" ] && [ -f "$VSTATE/arAAAAhome" ] \
   && [ -f "$VSTATE/arCCCCssd2" ] && [ ! -e "$H/.unison/arAAAAhome" ]; then
  pass "re-run resumes and completes the vault migration"
else
  fail "resume (rc=$rc): $o"
fi

#############################################################################
# 9. vera diag sync reports the vault placement for a plain side.
#############################################################################
mig_setup
run_migrate --yes >/dev/null
o=$(run_bin vera_diag.sh sync home)
if grep -qF "vault (plain directory; state in this node's state vault)" <<< "$o" \
   && grep -qF "arAAAAhome" <<< "$o"; then
  pass "diag sync: a plain side in the vault is reported as vault, listing its archives"
else
  fail "diag vault placement: $o"
fi
o=$(run_bin vera_diag.sh sync)
if ! grep -qF "== vera-state ==" <<< "$o"; then
  pass "diag sync: the vault itself is not reported as a container"
else
  fail "diag reported the vault as a container"
fi

#############################################################################
# 10. vera clean: live plain-side archives into the vault,
#     --keep moves dead residue into it.
#############################################################################
cat > "$BIN/pgrep" <<'MOCK'
#!/usr/bin/env bash
exit 1
MOCK
chmod +x "$BIN/pgrep"
run_clean() { run_bin clean_state.sh "$@"; }
in_vault() { [ -f "$VSTATE/$1" ] && [ ! -e "$H/.unison/$1" ]; }

# Before clean: home's archive is in the default dir, so sync refuses it as
# lagging -- clean is what moves it.
mig_setup
o=$(MOCK_KIND=dir MOCK_VAULT=link run_sync --dry-run -r user@peer -d home)
summary_line "$o" home | grep -qF "refused: needs migration (local)" \
  || fail "clean precondition: home not lagging: $(summary_line "$o" home)"

before=$(ls "$H/.unison")
o=$(run_clean --dry-run); rc=$?
if [ "$rc" -eq 0 ] && [ "$(ls "$H/.unison")" = "$before" ] \
   && grep -qF "3 plain-side archive(s) move from $H/.unison into $VSTATE" <<< "$o" \
   && grep -qF "$H/.unison/arAAAAhome  root $H/home" <<< "$o" \
   && grep -q "1 item(s) would be deleted, 3 archive(s) would move into the state vault" <<< "$o"; then
  pass "clean --dry-run: lists the plain-side archives headed for the vault, changes nothing"
else
  fail "clean --dry-run with a vault (rc=$rc): $o"
fi

o=$(run_clean --yes); rc=$?
if [ "$rc" -eq 0 ] && in_vault arAAAAhome && in_vault fpAAAAhome \
   && in_vault arBBBBssd1 && in_vault arCCCCssd2 \
   && [ ! -d "$VSTATE/.migrate-staging" ]; then
  pass "clean --yes: live plain-side archives (fp* with them, SSD halves together) moved into the vault"
else
  fail "clean --yes into the vault (rc=$rc): $o"; ls -la "$H/.unison" "$VSTATE"
fi
if [ -f "$H/.unison/arDDDDbox" ] && [ ! -e "$VSTATE/arDDDDbox" ] \
   && [ -f "$H/.unison/arFFFFgone" ] && [ ! -e "$H/.unison/arEEEEdead" ] \
   && [ -f "$H/.unison/ar0000other" ]; then
  pass "clean --yes: container archives stay for migrate-state, dead residue deleted, the unmounted container's kept"
else
  fail "clean --yes touched the wrong archives: $(ls "$H/.unison")"
fi
o=$(MOCK_KIND=dir MOCK_VAULT=link run_sync --dry-run -r user@peer -d home); hl=$(unison_lines "$o" home)
if [ "$(unison_dir_of "$hl")" = "$VSTATE_EXPR" ]; then
  pass "after clean, vera sync places home in the vault, where its archive now is"
else
  fail "after clean, home placed in $(unison_dir_of "$hl"): $hl"
fi
o=$(run_clean --yes); rc=$?
[ "$rc" -eq 0 ] && grep -q "Nothing to delete" <<< "$o" \
  && pass "second clean: nothing left to delete or move" || fail "second clean: rc=$rc $o"

# No vault, or vault not mounted: live archives untouched, the command named.
mig_setup; no_vault
before=$(cd "$H/.unison" && cksum ar* fp*)
o=$(run_clean --yes); rc=$?
if [ "$rc" -eq 0 ] && [ -f "$H/.unison/arAAAAhome" ] && [ -f "$H/.unison/fpAAAAhome" ] \
   && grep -qF "stays in plaintext -- no state vault on this node: 'vera create --vault'" <<< "$o"; then
  pass "no vault: live plain-side archive untouched, 'vera create --vault' named"
else
  fail "clean without a vault (rc=$rc): $o"
fi
mig_setup; vault_unmounted
o=$(run_clean --yes); rc=$?
if [ "$rc" -eq 0 ] && [ -f "$H/.unison/arAAAAhome" ] \
   && grep -qF "the state vault is not mounted: 'vera mount'" <<< "$o"; then
  pass "vault unmounted: live plain-side archive untouched, 'vera mount' named"
else
  fail "clean with the vault unmounted (rc=$rc): $o"
fi
mig_setup; vault_unmounted
o=$(run_clean --keep --yes); rc=$?
if [ "$rc" -eq 1 ] && grep -q "not mounted here (dangling)" <<< "$o" && [ -f "$H/.unison/arEEEEdead" ]; then
  pass "--keep with the vault unmounted: refused, nothing changed"
else
  fail "--keep without a mounted vault (rc=$rc): $o"
fi

# --keep: dead residue copied into <vault>/kept/<ts>/<path>, then removed.
mig_setup
cp "$H/.unison/arEEEEdead" "$TEST_DIR/arEEEEdead.orig"
o=$(run_clean --keep --yes); rc=$?
kept=$(find "$H/mount/vera-state/kept" -name arEEEEdead -type f 2>/dev/null | head -1)
if [ "$rc" -eq 0 ] && [ ! -e "$H/.unison/arEEEEdead" ] && [ -n "$kept" ] \
   && [[ "$kept" == "$H/mount/vera-state/kept/"[0-9]*-[0-9]*"$H/.unison/arEEEEdead" ]] \
   && cmp -s "$kept" "$TEST_DIR/arEEEEdead.orig" && in_vault arAAAAhome; then
  pass "--keep: dead archive moved byte-identical into <vault>/kept/<ts>/<original path>; live ones still moved"
else
  fail "--keep (rc=$rc, kept=$kept): $o"
fi

# Real unison, when installed: an archive moved by vera clean is reused --
# no first-sync warning, no new archive -- when unison is pointed at the
# vault, as vera sync now does.
REAL_UNISON=""
for u in /opt/homebrew/bin/unison /usr/local/bin/unison; do
  [ -x "$u" ] && { REAL_UNISON="$u"; break; }
done
if [ -z "$REAL_UNISON" ]; then
  echo "  skip: no real unison installed; archive reuse not exercised"
else
  setup
  A="$TEST_DIR/realA"; B="$TEST_DIR/realB"
  rm -rf "$A" "$B"; mkdir -p "$A" "$B"; echo one > "$A/f1"
  real_sync() {  # <unison dir>
    UNISON="$1" HOME="$H" "$REAL_UNISON" "$A" "$B" -batch -auto -terse 2>&1 </dev/null
  }
  o1=$(real_sync "$H/.unison")
  ars_before=$(cd "$H/.unison" && ls ar* | grep -v ar0000other)
  o=$(run_clean --yes); rc=$?
  echo two > "$A/f2"
  o2=$(real_sync "$VSTATE")
  ars_after=$(cd "$VSTATE" && ls ar*)
  if grep -q "No archive files were found" <<< "$o1" \
     && [ "$rc" -eq 0 ] && [ "$ars_after" = "$ars_before" ] \
     && ! grep -q "No archive files were found" <<< "$o2" \
     && [ -f "$B/f2" ]; then
    pass "real unison: after vera clean moves the pair's archives, the next sync from the vault reuses them (no first sync)"
  else
    fail "real unison reuse (clean rc=$rc; before=[$ars_before] after=[$ars_after]): $o $o2"
  fi
fi

if [ "$FAILED" -eq 0 ]; then
  echo "Test passed: state vault lifecycle, placement and migration."
  exit 0
fi
echo "Test FAILED"
exit 1
