#!/bin/bash
# Test script: run the default `vera selftest` tier from the source tree.
#
# COVERS: verify.self-test
#
# The selftest is the post-install check the README tells users to run, and
# it drives a real `vera sync` (live unison) against a throwaway disk image.
# A change that tightens vera sync can break its synthetic scenario without
# touching any other test (in v3.0.0 the lock close refused its
# vault-less `-d` sync), so `make test` runs it too.
#
# Needs macOS hdiutil and unison; skips (exit 0) with a message when either
# is absent, so `make test` still runs elsewhere. No sudo, no network; the
# selftest isolates itself from the real home and unison state.

set -u
cd "$(dirname "$0")/.." || exit 1

for tool in hdiutil unison; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "SKIP: vera selftest needs $tool (not on PATH)."
    exit 0
  fi
done

out=$(./bin/vera selftest 2>&1)
rc=$?
if [ "$rc" -ne 0 ]; then
  echo "$out"
  echo "FAIL: vera selftest exited $rc (want 0)"
  exit 1
fi
echo "Test passed: vera selftest (default tier) passes from the source tree."
