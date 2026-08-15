#!/bin/bash
# Test script for create_veracrypt.sh
#
# COVERS: create.container
#
# Runs the script under PATH-injected mocks for `veracrypt` and `sudo` so the
# test exercises the script's control flow non-interactively (no real container
# creation, no real privilege escalation). Asserts the container file is
# present at the expected path after the run.

set -u

# Source the test environment (defines MOCKS_DIR).
source ./test_env.sh

# Prepend mocks/ so create_veracrypt.sh resolves `veracrypt` and `sudo` to
# the stubs in $MOCKS_DIR rather than the real tools.
PATH="$PWD/$MOCKS_DIR:$PATH"
export PATH

# create_veracrypt.sh prefixes volume/mount paths with $HOME. Anchor HOME at
# a tmpdir so the test does not depend on or pollute the real $HOME.
TEST_HOME=$(mktemp -d -t vu_test_create.XXXXXX)
trap 'rm -rf "$TEST_HOME"' EXIT
HOME="$TEST_HOME"
export HOME

TEST_CONTAINER="test_container"
TEST_SIZE="10M"
VOLUME_SUBDIR="volume"
MOUNT_SUBDIR="mount"

./bin/create_veracrypt.sh -s "$TEST_SIZE" -v "$VOLUME_SUBDIR" -m "$MOUNT_SUBDIR" "$TEST_CONTAINER"
EXIT_CODE=$?

if [ "$EXIT_CODE" -ne 0 ]; then
  echo "Test failed: Script exited with code $EXIT_CODE"
  exit 1
fi

if [ ! -f "$TEST_HOME/$VOLUME_SUBDIR/$TEST_CONTAINER" ]; then
  echo "Test failed: Container file not created at $TEST_HOME/$VOLUME_SUBDIR/$TEST_CONTAINER"
  exit 1
fi

echo "Test passed: Container created successfully."
