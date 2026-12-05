#!/bin/bash
# Test script for the vera subcommand dispatcher.
#
# Exercises the dispatcher's own surface (help/version/unknown-subcommand
# routing) and the absence of the vera-* shims removed in v3.0.0.
# No mocks and no test_env.sh needed: every invocation short-circuits on
# --help/--version or an argument error before any tool touches
# veracrypt/unison.

set -u

VERA=./bin/vera
FAILED=0

fail() {
  echo "Test failed: $*"
  FAILED=1
}

# 1. vera --help / -h / bare vera: identical output, exit 0, all six
#    subcommands listed.
h1=$("$VERA" --help); r1=$?
h2=$("$VERA" -h); r2=$?
h3=$("$VERA"); r3=$?
[ "$r1" -eq 0 ] && [ "$r2" -eq 0 ] && [ "$r3" -eq 0 ] \
  || fail "help variants exited $r1/$r2/$r3 (want 0/0/0)"
[ "$h1" = "$h2" ] && [ "$h1" = "$h3" ] \
  || fail "--help, -h, and bare vera printed different text"
echo "$h1" | grep -q "Usage: vera <subcommand>" \
  || fail "top-level usage line missing from vera --help"
for sub in create mount unmount sync diag selftest migrate-state clean; do
  echo "$h1" | grep -q "^  $sub " \
    || fail "subcommand '$sub' missing from vera --help"
done

# 2. Unknown subcommand: exit 2, error + usage on stderr, nothing on stdout.
out=$("$VERA" nosuch 2>/dev/null); rc=$?
err=$("$VERA" nosuch 2>&1 >/dev/null)
[ "$rc" -eq 2 ] || fail "vera nosuch exited $rc (want 2)"
[ -z "$out" ] || fail "vera nosuch wrote to stdout: $out"
echo "$err" | grep -q "unknown subcommand 'nosuch'" \
  || fail "vera nosuch stderr missing unknown-subcommand error"
echo "$err" | grep -q "Usage: vera <subcommand>" \
  || fail "vera nosuch stderr missing usage text"

# 3. --version agreement: dispatcher, routed subcommands, and the
#    underlying script all print the same stamped constant.
v0=$("$VERA" --version)
v1=$("$VERA" mount --version)
v2=$("$VERA" sync --version)
v3=$(./bin/sync_volumes.sh --version)
v4=$("$VERA" diag --version)
[ "$v0" = "$v1" ] && [ "$v0" = "$v2" ] && [ "$v0" = "$v3" ] && [ "$v0" = "$v4" ] \
  || fail "version skew: vera=$v0 'vera mount'=$v1 'vera sync'=$v2 sync_volumes.sh=$v3 'vera diag'=$v4"

# 4. The vera-* compatibility shims are gone (removed in v3.0.0):
#    `vera <sub>` is the only command surface.
for shim in vera-create vera-mount vera-unmount vera-sync vera-diag vera-selftest; do
  [ -e "./bin/$shim" ] && fail "bin/$shim still exists (shims removed in v3.0.0)"
done

# 5. vera <sub> --help reaches the underlying script's help, exit 0, and
#    shows the routed program name.
for sub in create mount unmount sync diag selftest migrate-state clean; do
  ho=$("$VERA" "$sub" --help 2>&1); hrc=$?
  [ "$hrc" -eq 0 ] || fail "vera $sub --help exited $hrc (want 0)"
  echo "$ho" | grep -q "vera $sub" \
    || fail "vera $sub --help does not show routed name 'vera $sub'"
done

# 6. Removed v1.x flags are rejected.
"$VERA" mount -l >/dev/null 2>&1 && fail "vera mount -l was accepted (removed in v2.0.0)"
[ $? -eq 1 ] || fail "vera mount -l did not exit 1"
"$VERA" sync -V >/dev/null 2>&1 && fail "vera sync -V was accepted (removed in v2.0.0)"
[ $? -eq 1 ] || fail "vera sync -V did not exit 1"
"$VERA" sync -A >/dev/null 2>&1 && fail "vera sync -A was accepted (unknown option since v3.0.0)"
[ $? -eq 1 ] || fail "vera sync -A did not exit 1"
"$VERA" unmount -l >/dev/null 2>&1 && fail "vera unmount -l was accepted (removed in v2.0.0)"
[ $? -eq 1 ] || fail "vera unmount -l did not exit 1"

if [ "$FAILED" -ne 0 ]; then
  exit 1
fi
echo "Test passed: vera dispatcher behaves as specified; no vera-* shims."
