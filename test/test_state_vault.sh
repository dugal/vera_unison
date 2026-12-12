#!/usr/bin/env bash
# Test script: the per-node state vault.
#
# COVERS: create.container
# COVERS: mount.containers
# COVERS: unmount.containers
# COVERS: sync.state-relocation
# COVERS: sync.supported-pairings
# COVERS: sync.additional-dirs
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
#   - a plain side whose archive is in the vault syncs from the vault (D7)
#   - `vera diag sync` reports `vault`
#
# Synthetic $HOME (canonical, pwd -P) with PATH-injected dscl / veracrypt /
# sudo / ssh / unison mocks, --dry-run (print, do not execute) for sync, synthetic
# archive headers. No real containers, network or sudo.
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
#   MOCK_VEX MOCK_VMP MOCK_VLM   vault state exists / reserved field 4 / legacy archive (1 0 0)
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
   && grep -qF "On user@peer, state vault not fully initialized. unmount and remount using vera mount" <<< "$o"; then
  pass "peer vault with no state dir: refused, naming the host and the remount"
else
  fail "peer vault no state dir: $(summary_line "$o" home)"; echo "$o"
fi
# Peer vault, but its legacy dir still names its root: the peer lags, refused.
o=$(MOCK_KIND=dir MOCK_VAULT=link MOCK_VLM=1 run_sync --dry-run -r user@peer -d home); rc=$?
if [ -z "$(unison_lines "$o" home)" ] && [ "$rc" -ne 0 ] \
   && summary_line "$o" home | grep -qF "refused: plaintext unison state (user@peer)" \
   && grep -qF "Run 'vera clean' on each listed node" <<< "$o"; then
  pass "peer vault with a legacy archive of the root: peer lags, refused naming 'vera clean'"
else
  fail "peer lagging: $(summary_line "$o" home)"
fi
# Skips: peer vault dangling, unlisted; failed probe.
for c in "MOCK_VAULT=dangling|skipped: remote state vault not mounted" \
         "MOCK_VAULT=link MOCK_VAULT_UNLISTED=1|skipped: remote state vault not mounted" \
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

# The probe's reserved field 4 (once the peer vault's staging flag) is
# ignored: set, the peer's vault is still dictated.
o=$(MOCK_KIND=dir MOCK_VAULT=link MOCK_VMP=1 run_sync --dry-run -r user@peer -d home)
if dictated_vault "$(unison_lines "$o" home)" && ! grep -qiF "migrat" <<< "$o"; then
  pass "peer probe field 4 set: ignored, the peer's vault dictated"
else
  fail "peer probe field 4 changed placement: $(summary_line "$o" home)"; echo "$o"
fi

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
# 6. This node's vault: absent, dangling, lagging, leftover staging dir.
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
# Vault mounted, no state directory: refused as not fully initialized.
setup; rm -rf "$VSTATE"
o=$(MOCK_KIND=dir MOCK_VAULT=link run_sync --dry-run -r user@peer -d home)
if [ -z "$(unison_lines "$o" home)" ] \
   && summary_line "$o" home | grep -qF "refused: no state directory" \
   && grep -qF "state vault not fully initialized. unmount and remount using vera mount" <<< "$o"; then
  pass "vault with no state dir here: refused, naming the remount"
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
   && summary_line "$o" home | grep -qF "refused: plaintext unison state (local)" \
   && grep -qF "Run 'vera clean' on each listed node" <<< "$o"; then
  pass "legacy archive names this root: refused, naming 'vera clean'"
else
  fail "local lagging: $(summary_line "$o" home)"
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
# dictates the peer's vault, so a peer whose state is in its vault keeps its pair.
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
if [ -z "$hl" ] && summary_line "$o" home | grep -qF "refused: plaintext unison state (local)"; then
  pass "SSD plain pair, legacy archive names the SSD root: refused (halves stay together)"
else
  fail "SSD legacy by the second root: $hl / $(summary_line "$o" home)"
fi

#############################################################################
# 8. A plain side whose archive is in the vault (D7).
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
mv "$H/.unison/arAAAAhome" "$H/.unison/fpAAAAhome" "$H/.unison/arBBBBssd1" "$H/.unison/arCCCCssd2" "$VSTATE/"
o=$(MOCK_KIND=dir MOCK_VAULT=link run_sync --dry-run -r user@peer -d home)
d=$(unison_dir_of "$(unison_lines "$o" home)")
if [ "$d" = "$VSTATE_EXPR" ] && [ -f "$VSTATE/arAAAAhome" ]; then
  pass "archive in the vault: sync uses the vault, which holds the pair's archive"
else
  fail "archive in the vault, sync uses '$d'"
fi

#############################################################################
# 9. vera diag sync reports the vault placement for a plain side.
#############################################################################
mig_setup
mv "$H/.unison/arAAAAhome" "$H/.unison/fpAAAAhome" "$H/.unison/arBBBBssd1" "$H/.unison/arCCCCssd2" "$VSTATE/"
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
# 10. vera clean (v3.1.0 classification): plaintext
#     archives are removed, never moved. With a vault (mounted or not) a
#     plain side's archive is dead; with none it is kept under its root
#     name and retired only by --retire <name>. --keep moves dead residue
#     into the vault.
#############################################################################
cat > "$BIN/pgrep" <<'MOCK'
#!/usr/bin/env bash
exit 1
MOCK
chmod +x "$BIN/pgrep"
run_clean() { run_bin clean_state.sh "$@"; }
# Plaintext archives of every kind in the default unison dir: a plain side
# (remote pair, both SSD halves), a mounted container's, a gone plain root,
# an unmounted container's, and an unrecognized file.
clean_setup() {
  setup
  mkdir -p "$VOLS/SSD/home"
  : > "$H/volume/gone.hc"
  make_ar "$H/.unison/arAAAAhome" "$HOSTN" "$H/home" "$HOSTN" "$H/home" "peer" "/Users/test/x/home"
  echo fp > "$H/.unison/fpAAAAhome"
  make_ar "$H/.unison/arBBBBssd1" "$HOSTN" "$H/home" "$HOSTN" "$H/home" "$HOSTN" "$VOLS/SSD/home"
  make_ar "$H/.unison/arCCCCssd2" "$HOSTN" "$VOLS/SSD/home" "$HOSTN" "$H/home" "$HOSTN" "$VOLS/SSD/home"
  make_ar "$H/.unison/arDDDDbox" "$HOSTN" "$BOXROOT" "$HOSTN" "$BOXROOT" "peer" "/Users/test/x/mount/box/box"
  make_ar "$H/.unison/arEEEEdead" "$HOSTN" "$TEST_DIR/no/such/plain" "$HOSTN" "$TEST_DIR/no/such/plain" "peer" "/Users/test/x/p"
  make_ar "$H/.unison/arFFFFgone" "$HOSTN" "$H/mount/gone/gone" "$HOSTN" "$H/mount/gone/gone" "peer" "/Users/test/x/gone"
}
ALL_AR="arAAAAhome fpAAAAhome arBBBBssd1 arCCCCssd2 arDDDDbox arEEEEdead arFFFFgone"
gone_all() { local f; for f in $ALL_AR; do [ -e "$H/.unison/$f" ] && return 1; done; return 0; }

# Before clean: home's archive is in the default dir, so sync refuses it.
clean_setup
o=$(MOCK_KIND=dir MOCK_VAULT=link run_sync --dry-run -r user@peer -d home)
summary_line "$o" home | grep -qF "refused: plaintext unison state (local)" \
  || fail "clean precondition: home not lagging: $(summary_line "$o" home)"

for vs in mounted unmounted; do
  clean_setup
  [ "$vs" = unmounted ] && vault_unmounted
  before=$(ls "$H/.unison")
  o=$(run_clean --dry-run); rc=$?
  if [ "$rc" -eq 0 ] && [ "$(ls "$H/.unison")" = "$before" ] \
     && grep -qF "file  $H/.unison/arAAAAhome" <<< "$o" \
     && grep -qF "plain directory 'home' on a node with a state vault" <<< "$o" \
     && grep -qF "file  $H/.unison/arCCCCssd2" <<< "$o" \
     && grep -qF "container root $BOXROOT" <<< "$o" \
     && grep -q "Dry run: 7 item(s) would be deleted" <<< "$o"; then
    pass "clean --dry-run, vault $vs: plain-side and container archives listed dead, nothing changed"
  else
    fail "clean --dry-run, vault $vs (rc=$rc): $o"
  fi
  o=$(run_clean --yes); rc=$?
  if [ "$rc" -eq 0 ] && gone_all && [ -f "$H/.unison/ar0000other" ] \
     && [ ! -e "$VSTATE/arAAAAhome" ] && [ -d "$H/home" ] && [ -d "$VOLS/SSD/home" ]; then
    pass "clean --yes, vault $vs: plaintext archives deleted, not moved; roots and the unrecognized file untouched"
  else
    fail "clean --yes, vault $vs (rc=$rc): $o"; ls -la "$H/.unison" "$VSTATE"
  fi
done

clean_setup
run_clean --yes >/dev/null
o=$(MOCK_KIND=dir MOCK_VAULT=link run_sync --dry-run -r user@peer -d home); hl=$(unison_lines "$o" home)
if [ "$(unison_dir_of "$hl")" = "$VSTATE_EXPR" ]; then
  pass "after clean, vera sync places home in the vault (a fresh pair)"
else
  fail "after clean, home placed in $(unison_dir_of "$hl"): $hl"
fi
o=$(run_clean --yes); rc=$?
[ "$rc" -eq 0 ] && grep -q "Nothing to delete" <<< "$o" \
  && pass "second clean: nothing left to delete" || fail "second clean: rc=$rc $o"

# No vault: the plain side's archives are kept under the root name (they may
# serve --allow-unvaulted-peer); --retire <name> deletes all of them.
clean_setup; no_vault
o=$(run_clean --yes); rc=$?
if [ "$rc" -eq 0 ] && [ -f "$H/.unison/arAAAAhome" ] && [ -f "$H/.unison/fpAAAAhome" ] \
   && [ -f "$H/.unison/arBBBBssd1" ] && [ -f "$H/.unison/arCCCCssd2" ] \
   && [ ! -e "$H/.unison/arDDDDbox" ] && [ ! -e "$H/.unison/arFFFFgone" ] && [ ! -e "$H/.unison/arEEEEdead" ] \
   && grep -qF "delete: vera clean --retire home " <<< "$o"; then
  pass "no vault: plain-side archives kept under 'home' with a --retire hint; container and gone ones deleted"
else
  fail "clean without a vault (rc=$rc): $o"
fi
o=$(run_clean --retire home --yes); rc=$?
if [ "$rc" -eq 0 ] && gone_all && [ -d "$H/home" ]; then
  pass "no vault: --retire home deletes every plaintext archive of the root (both SSD halves too)"
else
  fail "--retire home (rc=$rc): $o"; ls "$H/.unison"
fi

clean_setup; vault_unmounted
o=$(run_clean --keep --yes); rc=$?
if [ "$rc" -eq 1 ] && grep -q "not mounted here (dangling)" <<< "$o" && [ -f "$H/.unison/arEEEEdead" ]; then
  pass "--keep with the vault unmounted: refused, nothing changed"
else
  fail "--keep without a mounted vault (rc=$rc): $o"
fi

# --keep: dead residue copied into <vault>/kept/<ts>/<path>, then removed.
clean_setup
cp "$H/.unison/arAAAAhome" "$TEST_DIR/arAAAAhome.orig"
o=$(run_clean --keep --yes); rc=$?
kept=$(find "$H/mount/vera-state/kept" -name arAAAAhome -type f 2>/dev/null | head -1)
if [ "$rc" -eq 0 ] && gone_all && [ -n "$kept" ] \
   && [[ "$kept" == "$H/mount/vera-state/kept/"[0-9]*-[0-9]*"$H/.unison/arAAAAhome" ]] \
   && cmp -s "$kept" "$TEST_DIR/arAAAAhome.orig" && [ ! -e "$VSTATE/arAAAAhome" ]; then
  pass "--keep: dead archives moved byte-identical into <vault>/kept/<ts>/<original path>, never into the state dir"
else
  fail "--keep (rc=$rc, kept=$kept): $o"
fi

#############################################################################
# 11. A node that just lost its vault to `vera delete vera-state`:
#     sync refuses plain sides with the no-vault message, and clean applies
#     the no-vault rule (plain-side plaintext archives kept). The vault is
#     deleted unmounted here: this veracrypt mock's dismount does not empty
#     the mount point the way a real one does.
#############################################################################
clean_setup; vault_unmounted
rm -rf "$H/mount/vera-state/vera-state" "$VSTATE"
o=$(printf 'vera-state\n' | PATH="$BIN:$PATH" HOME="$H" "$PROJECT_ROOT/bin/delete_veracrypt.sh" vera-state 2>&1); rc=$?
if [ "$rc" -eq 0 ] && [ ! -e "$H/volume/vera-state" ] && [ ! -L "$H/vera-state" ] \
   && [ ! -e "$H/mount/vera-state" ] && [ -L "$H/box" ] && [ -f "$H/volume/box.hc" ]; then
  pass "vera delete vera-state: vault gone, the box container untouched"
else
  fail "vera delete vera-state (rc=$rc): $o"
fi
o=$(MOCK_KIND=dir MOCK_VAULT=link run_sync --dry-run -r user@peer -d home); rc=$?
if [ "$rc" -ne 0 ] && [ -z "$(unison_lines "$o" home)" ] \
   && summary_line "$o" home | grep -qF "refused: no state vault" \
   && grep -qF "this node has no state vault" <<< "$o" && grep -qF "vera create --vault" <<< "$o"; then
  pass "after vault delete: vera sync -d refuses with the no-vault message"
else
  fail "sync after vault delete (rc=$rc): $o"
fi
o=$(run_clean --dry-run); rc=$?
kept=$(sed -n '/^Kept/,/^$/p' <<< "$o")
if [ "$rc" -eq 0 ] && grep -q "^  home$" <<< "$kept" && grep -qF "$H/.unison/arAAAAhome" <<< "$kept" \
   && grep -qF "$H/.unison/arCCCCssd2" <<< "$kept" && ! grep -qF "arDDDDbox" <<< "$kept"; then
  pass "after vault delete: vera clean --dry-run keeps plain-side archives (no-vault rule)"
else
  fail "clean after vault delete (rc=$rc): $o"
fi

if [ "$FAILED" -eq 0 ]; then
  echo "Test passed: state vault lifecycle, placement and migration."
  exit 0
fi
echo "Test FAILED"
exit 1
