#!/usr/bin/env bash
# Test script for the ssh private-stderr fix: vera sync -r routes unison's ssh through a wrapper
# that gives ssh a private stderr pipe.
#
# COVERS: sync.remote-mode
#
# Mechanism (measured 2026-11-27 against a real peer): OpenSSH puts any non-tty
# stdio descriptor into O_NONBLOCK. unison hands ssh its own stderr, and vera
# sync merges unison's stderr into the stdout pipe, so plain ssh turns unison's
# stdout non-blocking and a reconciliation burst that outruns the reader dies
# with `Fatal error: exception Sys_blocked_io`.
#
# What this asserts, with no network and no real ssh:
#   1-4. Wiring: -sshcmd is passed in remote mode only, resolves to the wrapper
#        in both the dev tree and the installed (inlined libexec) layout, and a
#        missing wrapper degrades to plain ssh with a warning instead of failing.
#   5-6. The mechanism the wrapper exists for, with a fake ssh that does what
#        OpenSSH does (set O_NONBLOCK on its stderr): called directly it flips
#        the caller's pipe; called through the wrapper it does not, and its
#        stderr output still arrives.
# The end-to-end crash/no-crash comparison against a live sshd is pre-merge
# independent verification (tests/verification/vu_075_blocked_io.sh).

set -u

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1

FAILED=0
fail() { echo "Test failed: $*"; FAILED=1; }
pass() { echo "  ok: $*"; }

TEST_DIR=$(mktemp -d /tmp/vu075_test.XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
BIN="$TEST_DIR/bin"
mkdir -p "$H/.unison" "$H/.vera-sync" "$BIN" "$TEST_DIR/ssd"
# beta's state directory exists, as `vera mount` leaves it; empty with no
# legacy archive is a first sync, so it is synced rather than refused.
mkdir -p "$H/.mounts/beta/beta" "$H/.mounts/beta/.unison"
ln -s "$H/.mounts/beta/beta" "$H/beta"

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
  *"--text --list"*) echo "1 /Users/test/beta 1G $H/.mounts/beta" ;;
  *) exit 0 ;;
esac
MOCK
cat > "$BIN/unison" <<'MOCK'
#!/usr/bin/env bash
case "${1:-}" in
  -version) echo "unison version 2.54.0 (ocaml 5.4.1)" ;;
  *) exit 0 ;;
esac
MOCK
cat > "$BIN/ssh" <<'MOCK'
#!/usr/bin/env bash
if [ "${1:-}" = "-G" ]; then
  shift; target="$1"; user="$(id -un)"
  if [[ "$target" == *@* ]]; then user="${target%@*}"; target="${target##*@}"; fi
  echo "user $user"; echo "hostname $target"; echo "port 22"; exit 0
fi
cmd=""; for cmd; do :; done
case "$cmd" in
  *"unison -version"*) echo "unison version 2.54.0 (ocaml 5.4.1)" ;;
  # --plain-peer probe: a plain directory, no state vault.
  *"vk=other"*) echo "dir none 0 0 0" ;;
  # The peer does not run veracrypt and has no vault: the runs pass
  # --allow-unvaulted-peer, the lock close's one remote bypass.
  *"command -v veracrypt"*) exit 1 ;;
esac
exit 0
MOCK
chmod +x "$BIN"/dscl "$BIN"/veracrypt "$BIN"/unison "$BIN"/ssh

# Run a sync script ($1) with --dry-run so the unison argv is printed, not executed.
run_sync() {
  local script="$1"; shift
  PATH="$BIN:$PATH" HOME="$H" "$script" "$@" 2>&1
}
# The printed unison command line(s).
unison_lines() { grep -E '^\[DEBUG\] Would run: .*unison vera-sync'; }

# 1. Dev tree, remote mode: -sshcmd names bin/ssh_private_stderr.sh.
out=$(run_sync "$PROJECT_ROOT/bin/sync_volumes.sh" --dry-run --plain-peer beta --allow-unvaulted-peer -r user@peer)
line=$(printf '%s\n' "$out" | unison_lines)
if [ -z "$line" ]; then
  fail "1: no unison command printed in remote mode"; printf '%s\n' "$out"
elif printf '%s\n' "$line" | grep -qF -- "-sshcmd $PROJECT_ROOT/bin/ssh_private_stderr.sh"; then
  pass "dev tree: -sshcmd routes ssh through bin/ssh_private_stderr.sh"
else
  fail "1: -sshcmd missing or wrong in dev tree: $line"
fi

# 2. Installed layout: inlined libexec/sync beside libexec/ssh-private-stderr.
LX="$TEST_DIR/prefix/libexec"
mkdir -p "$LX"
scripts/inline-lib bin/sync_volumes.sh lib/common.sh > "$LX/sync"
cp bin/ssh_private_stderr.sh "$LX/ssh-private-stderr"
chmod +x "$LX/sync" "$LX/ssh-private-stderr"
out=$(run_sync "$LX/sync" --dry-run --plain-peer beta --allow-unvaulted-peer -r user@peer)
line=$(printf '%s\n' "$out" | unison_lines)
if printf '%s\n' "$line" | grep -qF -- "-sshcmd $LX/ssh-private-stderr"; then
  pass "installed layout: -sshcmd routes ssh through libexec/ssh-private-stderr"
else
  fail "2: -sshcmd missing or wrong in installed layout: $line"
fi

# 3. Wrapper missing: warn, fall back to plain ssh, still sync.
rm "$LX/ssh-private-stderr"
out=$(run_sync "$LX/sync" --dry-run --plain-peer beta --allow-unvaulted-peer -r user@peer)
line=$(printf '%s\n' "$out" | unison_lines)
if [ -n "$line" ] && ! printf '%s\n' "$line" | grep -qF -- "-sshcmd" \
   && printf '%s\n' "$out" | grep -qF "ssh wrapper not found"; then
  pass "missing wrapper: warns and falls back to plain ssh"
else
  fail "3: missing-wrapper fallback wrong"; printf '%s\n' "$out" | tail -5
fi

# 4. SSD mode involves no ssh, so no -sshcmd. SSD mode hardcodes /Volumes, so
# this is structural: exactly one -sshcmd site, and the SSD-mode unison call
# (the last run_unison_for_repo) carries no server flags at all.
sites=$(grep -c -- '"-sshcmd"' bin/sync_volumes.sh)
last_call=$(awk '/run_unison_for_repo env UNISON=/{buf=""; f=1} f{buf=buf $0 "\n"} f&&/"\$dest_dir"$/{f=0; last=buf} END{printf "%s", last}' bin/sync_volumes.sh)
if [ "$sites" -eq 1 ] && [ -n "$last_call" ] \
   && ! printf '%s' "$last_call" | grep -q 'SERVER_FLAGS'; then
  pass "SSD/local mode: its unison call carries no -sshcmd (one site, remote only)"
else
  fail "4: -sshcmd sites=$sites, or the SSD-mode call references SERVER_FLAGS"
fi

# 5-6. The mechanism. fakessh does what OpenSSH does to a non-tty stderr, then
# writes a diagnostic to it. A sibling sharing the caller's pipe reports the
# flag after fakessh has run. /usr/bin/python3 is macOS's own.
FAKE="$TEST_DIR/fakessh_bin"
mkdir -p "$FAKE"
cat > "$FAKE/ssh" <<'MOCK'
#!/usr/bin/env bash
/usr/bin/python3 -I -c 'import fcntl, os; fcntl.fcntl(2, fcntl.F_SETFL, fcntl.fcntl(2, fcntl.F_GETFL) | os.O_NONBLOCK)'
echo "fakessh-diagnostic" >&2
exit 0
MOCK
chmod +x "$FAKE/ssh"
flag() { /usr/bin/python3 -I -c 'import fcntl, os; print(bool(fcntl.fcntl(1, fcntl.F_GETFL) & os.O_NONBLOCK))'; }

direct=$( { PATH="$FAKE:$PATH" ssh host 2>&1; flag; } | cat )
case "$direct" in
  *True*) pass "control: ssh sharing the caller's pipe leaves it O_NONBLOCK" ;;
  *) fail "5: control did not reproduce the flag flip (got: $direct)" ;;
esac

wrapped=$( { PATH="$FAKE:$PATH" bin/ssh_private_stderr.sh host 2>&1; sleep 0.2; flag; } | cat )
if printf '%s\n' "$wrapped" | grep -qx False \
   && printf '%s\n' "$wrapped" | grep -qx fakessh-diagnostic; then
  pass "wrapper: caller's pipe stays blocking, and ssh's stderr still arrives"
else
  fail "6: wrapper did not isolate the flag or lost stderr (got: $wrapped)"
fi

if [ "$FAILED" -ne 0 ]; then exit 1; fi
echo "Test passed: vera sync -r gives ssh a private stderr, so unison's stdout stays blocking."
