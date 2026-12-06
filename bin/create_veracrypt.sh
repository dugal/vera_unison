#!/usr/bin/env bash
#
# create_veracrypt.sh
#
# Purpose:
#   Creates a VeraCrypt container of specified size, mounts it,
#   initializes a directory, then unmounts.
#

usage() {
  echo "Usage: ${VERA_PROG:-$0} -s <size> [-v <volume_directory>] [-m <mount_directory>] [--stdin] [--debug|--dry-run] [-h] <container_name>"
  echo "       ${VERA_PROG:-$0} --vault [-s <size>] [-v <volume_directory>] [-m <mount_directory>] [--stdin] [--debug|--dry-run]"
  echo "  -s <size>          Container size (e.g., 10M, 1G); with --vault, default 256M"
  echo "  --vault            Create this node's state vault, the container named"
  echo "                     'vera-state' that holds the unison state of plain"
  echo "                     (-d) directories. Takes no container_name; the name"
  echo "                     is reserved and cannot be used without --vault."
  echo "  -v <dir>           Volume directory (default: volume)"
  echo "  -m <dir>           Mount directory (default: mount)"
  echo "  --stdin            Read the container password from stdin (one line)"
  echo "                     instead of prompting; forwarded to veracrypt via"
  echo "                     --stdin so it never appears in 'ps' or debug output."
  echo "                     \$VERA_PASSWORD is an env fallback. Default: prompt."
  echo "  --debug            Print each command, then run it"
  echo "  --dry-run          Print each command, do not run it (not with --debug)"
  echo "  -h                 Show this help and exit"
  echo "  container_name     filename of veracrypt container to create"
  echo "Examples:"
  echo "  ${VERA_PROG:-$0} -s 5G personal"
  echo "  ${VERA_PROG:-$0} --vault"
}

# Function to source a sibling library, resolved relative to this script.
source_library() {
    local libname="$1"
    local script_dir
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    local libpath="$script_dir/../lib/$libname"

    if [[ -f "$libpath" ]]; then
        source "$libpath"
    else
        echo "Error: Library '$libname' not found at $libpath" >&2
        return 1
    fi
}

# Source libaries here
source_library "common.sh" || exit 1

VERSION="v3.1.0"

# Default variables
VOLUME_DIR="volume"
MOUNT_DIR="mount"
SIZE=""
DEBUG_LEVEL=0
QUIET_MODE=false

# strip the long-form flags before getopts (which only handles
# short options); v3.0.0 adds --debug / --dry-run. USE_STDIN drives non-interactive password passthrough.
USE_STDIN=false
VAULT_MODE=false
_args=()
for _a in "$@"; do
  case "$_a" in
    --stdin) USE_STDIN=true ;;
    --vault) VAULT_MODE=true ;;
    --debug|--debug=*|--dry-run|--dry-run=*) set_debug_flag "$_a" ;;
    *) _args+=("$_a") ;;
  esac
done
set -- ${_args+"${_args[@]}"}

# Parse arguments
[[ "${1:-}" == "--version" ]] && { echo "$VERSION"; exit 0; }
[[ "${1:-}" == "--help" ]] && { usage; exit 0; }
while getopts "hs:v:m:DE" opt; do
  case $opt in
    h) usage; exit 0 ;;
    s) SIZE="$OPTARG" ;;
    v) VOLUME_DIR="$OPTARG" ;;
    m) MOUNT_DIR="$OPTARG" ;;
    D|E) refuse_removed_debug_flag "$opt" ;;
    *) usage >&2; exit 1 ;;
  esac
done
shift $((OPTIND - 1))

CONTAINER_NAME="${1:-}"

# The vault is created only through --vault, under its fixed
# name, so an ordinary container can never take the reserved name.
if [ "$VAULT_MODE" = true ]; then
  if [ -n "$CONTAINER_NAME" ]; then
    error_msg "--vault takes no container name: the state vault is always named '$VAULT_NAME'."
    exit 1
  fi
  CONTAINER_NAME="$VAULT_NAME"
  SIZE="${SIZE:-256M}"
elif is_vault_name "${CONTAINER_NAME%.*}"; then
  error_msg "'$CONTAINER_NAME' is reserved for the state vault. Create it with: ${VERA_PROG:-$0} --vault"
  exit 1
fi

if [ -z "$SIZE" ] || [ -z "$CONTAINER_NAME" ]; then
  usage >&2
  exit 1
fi

# resolve a non-interactive password source (--stdin or $VERA_PASSWORD).
# When active, the same password is reused for the create and the brief init
# mount, forwarded via veracrypt's --stdin. When inactive, VERA_PW is empty and
# STDIN_FLAG is unset, so veracrypt prompts exactly as before.
NONINT_PW=false
VERA_PW=""
# Arrays, not strings -- these expand into an argv list rather than
# being word-split by a shell.
STDIN_FLAG=()
CREATE_NONINT_FLAGS=()
if [ "$USE_STDIN" = true ] || [ -n "${VERA_PASSWORD:-}" ]; then
  NONINT_PW=true
  VERA_PW="$(read_noninteractive_password "$USE_STDIN")"
  # veracrypt rejects --stdin unless --non-interactive is also set (true for
  # both --create and --mount), so the two always travel together.
  STDIN_FLAG=(--stdin --non-interactive)
  # --random-source feeds entropy (no interactive collection); --no-size-check
  # keeps tiny (test) containers from being rejected against free-space
  # heuristics.
  CREATE_NONINT_FLAGS=(--stdin --non-interactive --random-source=/dev/urandom --no-size-check)
fi

# 2. Create volume and mount directory if needed

BASE_DIR="$HOME"
VOLUME_PATH="$BASE_DIR/$VOLUME_DIR"
CONTAINER_PATH="$VOLUME_PATH/$CONTAINER_NAME"
MOUNT_PATH="$BASE_DIR/$MOUNT_DIR"
MOUNT_POINT="$MOUNT_PATH/$CONTAINER_NAME"

if [ "$VAULT_MODE" = true ]; then
  for _f in "$VOLUME_PATH"/*; do
    [ -f "$_f" ] || continue
    _b="$(basename "$_f")"
    if is_vault_name "${_b%.*}"; then
      error_msg "This node already has a state vault: '$_f'."
      exit 1
    fi
  done
fi

if [ ! -d "$VOLUME_PATH" ]; then
  info_msg "Creating volume directory '$VOLUME_PATH'..."
  run_cmd_with_optional_sudo false mkdir -p "$VOLUME_PATH"
fi

if [ ! -d "$MOUNT_PATH" ]; then
  info_msg "Creating mount directory '$MOUNT_PATH'..."
  run_cmd_with_optional_sudo false mkdir -p "$MOUNT_PATH"
fi

# 3. Create Veracrypt container and mount it at mount point
info_msg "Creating VeraCrypt container '$CONTAINER_NAME' (size: $SIZE)"
if [ "$NONINT_PW" = true ]; then
  printf '%s\n' "$VERA_PW" | run_cmd_with_optional_sudo false \
    veracrypt --text ${CREATE_NONINT_FLAGS+"${CREATE_NONINT_FLAGS[@]}"} --create "$CONTAINER_PATH" --size "$SIZE" \
      --encryption AES --hash sha512 --filesystem hfs+ \
      --volume-type=normal --pim=0 --keyfiles=
else
  run_cmd_with_optional_sudo false \
    veracrypt --text --create "$CONTAINER_PATH" --size "$SIZE" \
      --encryption AES --hash sha512 --filesystem hfs+ \
      --volume-type=normal --pim=0 --keyfiles=
fi

info_msg "Mounting container at '$MOUNT_POINT'..."
run_cmd_with_optional_sudo false mkdir -p "$MOUNT_POINT"
if [ "$NONINT_PW" = true ]; then
  printf '%s\n' "$VERA_PW" | run_cmd_with_optional_sudo true \
    veracrypt --text ${STDIN_FLAG+"${STDIN_FLAG[@]}"} --mount "$CONTAINER_PATH" "$MOUNT_POINT" --pim=0 --keyfiles=
else
  run_cmd_with_optional_sudo true \
    veracrypt --text --mount "$CONTAINER_PATH" "$MOUNT_POINT" --pim=0 --keyfiles=
fi

# 4. Create a top-level dir inside the container
TOP_DIR="$MOUNT_POINT/$CONTAINER_NAME"
info_msg "Creating top-level directory: $TOP_DIR"
run_cmd_with_optional_sudo false mkdir -p "$TOP_DIR"

# 4b. Create the unison state directory as a SIBLING of the top-level dir
# (the internal-sibling layout). The top-level dir is the replica root vera-sync hands unison, so a
# sibling is inside the encrypted filesystem but above the replica -- unison
# never traverses it, which is what makes containment structural rather than
# an ignore. Creating it here means a new container is correct by
# construction: `vera sync` adopts the relocated placement for any container
# whose state directory exists, so nothing further is needed for this one.
STATE_DIR="$MOUNT_POINT/.unison"
info_msg "Creating unison state directory: $STATE_DIR"
run_cmd_with_optional_sudo false mkdir -p "$STATE_DIR"

# 5. Unmount
info_msg "Unmounting container..."
run_cmd_with_optional_sudo true veracrypt --text --dismount "$MOUNT_POINT"

info_msg "Container '$CONTAINER_NAME' created and unmounted successfully."

