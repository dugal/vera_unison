#!/bin/bash
# Test script for `vera diag profile`.
#
# COVERS: diag.profile-subcommand
# COVERS: general.help-flag
#
# The reporter exists because ensure_unison_profile seeds a profile only when
# it is missing or empty and then preserves it byte-for-byte, so vera-sync can
# never update its own baseline on an install that already has a profile.
# EVERY baseline addition inherits that gap -- the baseline's .worktrees already did.
#
# Runs entirely against a synthetic $HOME with a PATH-injected veracrypt stub,
# so the operator's real ~/.unison and real mounts are never touched. No
# unison, no sudo, no network.
#
# The sharpest assertion here is check 3: on a fixture reproducing the
# reference deployment's real profile shape -- first lines space-padded to
# exactly 132 columns by some external rewrite, later lines natural length,
# .venv written as a single-element brace alternation -- the reporter must
# name exactly `node_modules` and `log = false` and nothing else.

set -u

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT" || exit 1

FAILED=0
fail() { echo "Test failed: $*"; FAILED=1; }
pass() { echo "  ok: $*"; }

TEST_DIR=$(mktemp -d /tmp/vu086_test.XXXX)
TEST_DIR=$(cd "$TEST_DIR" && pwd -P)
trap 'rm -rf "$TEST_DIR"' EXIT

H="$TEST_DIR/home"
BIN="$TEST_DIR/bin"
mkdir -p "$H/.unison" "$H/volume" "$BIN"

# veracrypt stub: report 'alpha' mounted, matching the layout built below.
# Field 4 of `--text --list` is the mount point; the tool takes its basename.
cat > "$BIN/veracrypt" <<MOCK
#!/usr/bin/env bash
case "\$*" in
  *"--text --list"*) echo "1 $H/volume/alpha 1G $H/.mounts/alpha" ;;
  *) exit 0 ;;
esac
MOCK
chmod +x "$BIN/veracrypt"

# alpha: a mounted container. $H/alpha is the project's mount symlink, so
# $H/alpha/.. is the mount point and .unison sits inside the container,
# above the replica root (internal-sibling placement).
mkdir -p "$H/.mounts/alpha/alpha" "$H/.mounts/alpha/.unison"
ln -s "$H/.mounts/alpha/alpha" "$H/alpha"
: > "$H/volume/alpha"

# beta: a container that exists but is not mounted. Unmounting leaves the
# symlink dangling, which is how the real layout behaves.
ln -s "$H/.mounts/beta/beta" "$H/beta"
: > "$H/volume/beta"

# plaindir: an additional directory (`-d plaindir`), so a plain directory
# directly under $HOME with no container file, known from its sync record in
# the state vault (records live beside the side's unison state).
mkdir -p "$H/plaindir" "$H/.mounts/vera-state/vera-state" "$H/.mounts/vera-state/.unison/vera-last-sync"
ln -s "$H/.mounts/vera-state/vera-state" "$H/vera-state"
: > "$H/.mounts/vera-state/.unison/vera-last-sync/plaindir.0123456789abcdef"

run_diag() {
  PATH="$BIN:$PATH" HOME="$H" UNISON="$H/.unison" \
    "$PROJECT_ROOT/bin/vera" diag profile "$@" 2>&1
}

# Write the full current baseline into a file.
seed_baseline() {
  bash -c "source '$PROJECT_ROOT/lib/common.sh'; write_baseline_profile '$1'"
}

###########################################################################
# 1. --help: usage summary, an example, exit 0 (project-wide convention).
###########################################################################
h=$(run_diag --help); rc=$?
[ "$rc" -eq 0 ] || fail "--help exited $rc (want 0)"
case "$h" in
  *"Usage:"*) ;;
  *) fail "--help printed no Usage line" ;;
esac
case "$h" in
  *"Examples:"*) ;;
  *) fail "--help printed no example invocation" ;;
esac
case "$h" in
  *"Read-only"*) ;;
  *) fail "--help does not state that the command is read-only" ;;
esac
pass "--help prints usage + example + the read-only contract, exit 0"

###########################################################################
# 2. A freshly seeded profile is clean, and the command still exits 0.
###########################################################################
seed_baseline "$H/.unison/vera-sync.prf"
out=$(run_diag); rc=$?
[ "$rc" -eq 0 ] || fail "clean run exited $rc (want 0)"
case "$out" in
  *"carries the full current baseline"*) ;;
  *) fail "a freshly seeded profile was not reported as carrying the baseline" ;;
esac
case "$out" in
  *"No baseline drift found"*) ;;
  *) fail "clean run did not print the no-drift summary" ;;
esac
pass "a freshly seeded profile reports clean, exit 0"

###########################################################################
# 3. The reference-deployment fixture: exactly node_modules and log = false.
#
# Lines 1-14 are padded to exactly 132 columns and lines 15-18 are natural
# length, reproducing the uniform external rewrite measured on the real
# profile. .venv is written as a single-element brace alternation, which is
# measured identical to the bare form and must therefore read as PRESENT.
###########################################################################
REF="$H/.unison/vera-sync.prf"
: > "$REF"
pad132() { printf '%-132s\n' "$1" >> "$REF"; }
pad132 '# vera-sync managed profile (seeded once on first run; not modified afterward).'
pad132 '# You may add, remove, or change unison directives below; vera-sync will'
pad132 '# preserve any non-empty contents byte-for-byte.'
pad132 ''
pad132 'ignore = Name .DS_Store'
pad132 'ignore = Name ._*'
pad132 'ignore = Name Thumbs.db'
pad132 'ignore = Name __MACOSX'
pad132 'ignore = Name .bash_history'
pad132 'ignore = Name .keychain'
pad132 'ignore = Name .unison'
pad132 'ignore = Name unison.log'
pad132 'ignore = Name .svn'
pad132 'ignore = Name .git'
printf 'ignore = Name .worktrees\n'   >> "$REF"
printf 'ignore = Name {.venv*}\n'     >> "$REF"
printf 'ignore = Name __pycache__\n'  >> "$REF"
printf 'ignore = Name *.pyc\n'        >> "$REF"

before_sha=$(shasum -a 256 "$REF" | awk '{print $1}')
before_mtime=$(stat -f '%m' "$REF")

out=$(run_diag); rc=$?
[ "$rc" -eq 0 ] || fail "drift run exited $rc (want 0 -- diagnostic, not a gate)"

# Collect every reported-absent line from the seed-template block only.
absent=$(printf '%s\n' "$out" \
  | sed -n '/^Seed template/,/^$/p' \
  | sed -n 's/^    \(.*\)$/\1/p' \
  | sort)
expected=$(printf 'ignore = Name node_modules\nlog = false\n' | sort)
if [ "$absent" = "$expected" ]; then
  pass "reference fixture reports exactly 'node_modules' and 'log = false'"
else
  fail "reference fixture reported the wrong absent set.
--- got ---
$absent
--- want ---
$expected"
fi

###########################################################################
# 4. Read-only: the inspected profile is byte- and mtime-identical, and the
#    command brought nothing into existence.
###########################################################################
after_sha=$(shasum -a 256 "$REF" | awk '{print $1}')
after_mtime=$(stat -f '%m' "$REF")
[ "$before_sha" = "$after_sha" ] || fail "the reporter modified the profile's bytes"
[ "$before_mtime" = "$after_mtime" ] || fail "the reporter changed the profile's mtime"
[ -d "$H/.mounts/beta" ] && fail "the reporter created the unmounted container's mount point"
[ -d "$H/plaindir/.unison" ] && fail "the reporter created a state dir under a plain directory"
pass "read-only: profile bytes and mtime unchanged, nothing created"

###########################################################################
# 5. An unmounted container is named as unreadable, never reported clean.
###########################################################################
case "$out" in
  *"Container 'beta'"*) ;;
  *) fail "the unmounted container 'beta' was omitted entirely" ;;
esac
beta_block=$(printf '%s\n' "$out" | sed -n "/^Container 'beta'/,/^\$/p")
case "$beta_block" in
  *UNREADABLE*) ;;
  *) fail "unmounted container 'beta' was not reported UNREADABLE: $beta_block" ;;
esac
case "$beta_block" in
  *"carries the full current baseline"*) fail "unmounted container 'beta' was reported as clean" ;;
esac
pass "an unmounted container is reported unreadable by name, not clean"

###########################################################################
# 6. A plain directory is not a container.
#
# This guards a real defect found on the reference deployment: the kernel
# resolves `..` after following a symlink, so $HOME/<name>/../.unison lands
# inside the container for a mount symlink but collapses to the PLAINTEXT
# ~/.unison for a plain directory. Before the symlink guard, the reporter
# attributed the global profile to a container named after the -d directory.
###########################################################################
plain_block=$(printf '%s\n' "$out" | sed -n "/plaindir/,/^\$/p")
case "$plain_block" in
  *"Additional directory 'plaindir'"*) ;;
  *) fail "'plaindir' was not identified as an additional directory: $plain_block" ;;
esac
case "$plain_block" in
  *"$H/.unison/vera-sync.prf"*)
    fail "the global profile path was attributed to the plain directory 'plaindir'" ;;
esac
pass "a plain directory is not given an in-container profile path"

###########################################################################
# 7. Comparison is literal-after-normalization, biased toward false
#    "missing". A hand-written pattern that a human would read as covering
#    the baseline must still be reported, because a false "present" would
#    hide a real leak while a false "missing" is a message the operator can
#    see and dismiss.
###########################################################################
seed_baseline "$REF"
# Replace the baseline's .venv* with an enumeration a reader would call
# equivalent-ish. It is not the same glob, so it must read as missing.
sed -i '' 's/^ignore = Name \.venv\*$/ignore = Name {.venv,.venv2}/' "$REF"
out7=$(run_diag); rc=$?
[ "$rc" -eq 0 ] || fail "check 7 exited $rc (want 0)"
case "$out7" in
  *"ignore = Name .venv*"*) ;;
  *) fail "a subsuming hand-written pattern was silently accepted as covering '.venv*' -- false 'present' is the one failure mode this must not have" ;;
esac
pass "literal-after-normalization: a subsuming pattern still reports as missing"

###########################################################################
# 8. Scalar prefs use the EFFECTIVE value, not set membership.
#
# unison resolves scalar preferences last-assignment-wins. A profile holding
# the baseline's `log = false` followed by `log = true` actually logs, so
# reporting the pref as present would be a false "present" of exactly the
# kind that hides a plaintext action log.
###########################################################################
seed_baseline "$REF"
echo 'log = true' >> "$REF"
out8=$(run_diag); rc=$?
[ "$rc" -eq 0 ] || fail "check 8 exited $rc (want 0)"
case "$out8" in
  *"log = false"*) ;;
  *) fail "'log = false' was reported present even though a later 'log = true' overrides it" ;;
esac
pass "scalar prefs compare the effective last-assignment value"

###########################################################################
# 9. -r suppresses clean profiles but still reports drift.
###########################################################################
out9=$(run_diag -r); rc=$?
[ "$rc" -eq 0 ] || fail "-r exited $rc (want 0)"
case "$out9" in
  *"carries the full current baseline"*) fail "-r printed a clean profile" ;;
esac
case "$out9" in
  *"log = false"*) ;;
  *) fail "-r suppressed the drift it exists to surface" ;;
esac
pass "-r reports only drift"

###########################################################################
if [ "$FAILED" -eq 0 ]; then
  echo "Test passed: vera diag profile reports baseline drift read-only, as specified."
  exit 0
fi
echo "Test FAILED: vera diag profile"
exit 1
