#!/usr/bin/env bash
#
# mount_veracrypt.sh
#
# Purpose:
#   Mounts VeraCrypt containers from a specified directory to a mount directory,
#   creates symbolic links, and handles optional localhost mode.
#

usage() {
  echo "Usage: ${VERA_PROG:-$0} [-c <name>]... [-v <volume_dir>] [-m <mount_dir>] [--stdin] [--debug|--dry-run] [-h] [SSD_NAME]"
  echo "  -c   Mount only the named container (repeatable), without the y/n"
  echo "       prompt. Localhost mode still mounts the state vault first. A name"
  echo "       with no container file is refused before anything is mounted;"
  echo "       one already mounted is reported and left as it is."
  echo "  -v   Volume directory (default: volume)"
  echo "  -m   Mount directory (default: mount)"
  echo "  --stdin  Read the container password from stdin (one line) instead of"
  echo "           prompting, and mount every container without the per-container"
  echo "           y/n prompt (unattended). Forwarded to veracrypt via --stdin so"
  echo "           it never appears in 'ps' or debug output. \$VERA_PASSWORD is an"
  echo "           env fallback. Default: prompt per container and for the password."
  echo "  --debug    Print each command, then run it"
  echo "  --dry-run  Print each command, do not run it (not with --debug)"
  echo "  -h   Show this help and exit"
  echo "  [SSD_NAME]  Name of SSD at /Volumes/<SSD_NAME>. If omitted, uses"
  echo "              \$HOME as base directory (localhost mode)."
  echo "Examples:"
  echo "  ${VERA_PROG:-$0} mySSD    # mount containers from /Volumes/mySSD/volume/"
  echo "  ${VERA_PROG:-$0}          # mount containers from \$HOME/volume/"
  echo "  ${VERA_PROG:-$0} -c notes mySSD   # mount only 'notes' from /Volumes/mySSD/volume/"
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

VERSION="v3.5.0"

# Defaults
VOLUME_DIR="volume"
MOUNT_DIR="mount"
DEBUG_LEVEL=0
QUIET_MODE=false
SELECTED=()

# strip the long-form flags before getopts (short options only);
# v3.0.0 adds --debug / --dry-run.
USE_STDIN=false
_args=()
for _a in "$@"; do
  case "$_a" in
    --stdin) USE_STDIN=true ;;
    --debug|--debug=*|--dry-run|--dry-run=*) set_debug_flag "$_a" ;;
    *) _args+=("$_a") ;;
  esac
done
set -- ${_args+"${_args[@]}"}

[[ "${1:-}" == "--version" ]] && { echo "$VERSION"; exit 0; }
[[ "${1:-}" == "--help" ]] && { usage; exit 0; }
while getopts "hv:m:c:DE" opt; do
  case $opt in
    h) usage; exit 0 ;;
    c) SELECTED+=("$OPTARG") ;;
    v) VOLUME_DIR="$OPTARG" ;;
    m) MOUNT_DIR="$OPTARG" ;;
    D|E) refuse_removed_debug_flag "$opt" ;;
    *) usage >&2; exit 1 ;;
  esac
done
shift $((OPTIND - 1))
refuse_late_options "the SSD name" 1 "$@"

# resolve a non-interactive password source (--stdin or $VERA_PASSWORD).
# When active, mount runs unattended: it reads the password once, reuses it for
# every container via veracrypt's --stdin, and skips the per-container y/n
# prompt. When inactive, the interactive prompt-and-mount flow is unchanged.
NONINT_PW=false
VERA_PW=""
# An array, not a string -- expands into an argv list rather than
# being word-split by a shell.
STDIN_FLAG=()
if [ "$USE_STDIN" = true ] || [ -n "${VERA_PASSWORD:-}" ]; then
  NONINT_PW=true
  VERA_PW="$(read_noninteractive_password "$USE_STDIN")"
  # veracrypt rejects --stdin for --mount unless --non-interactive is also set.
  STDIN_FLAG=(--stdin --non-interactive)
fi

# localhost mode is the default when SSD_NAME is omitted.
SSD_NAME="${1:-}"
if [ -z "$SSD_NAME" ]; then
  info_msg "No SSD name given; using \$HOME as base directory."
  BASE_DIR="$HOME"
else
  # VERA_SYNC_VOLUMES_DIR overrides /Volumes (test-only, the same seam as
  # vera sync), so SSD mode can run against a scratch tree.
  BASE_DIR="${VERA_SYNC_VOLUMES_DIR:-/Volumes}/$SSD_NAME"
  if [ ! -d "$BASE_DIR" ]; then
    error_msg "SSD '$SSD_NAME' is not mounted at '$BASE_DIR'."
    exit 1
  fi
fi

VOLUME_PATH="$BASE_DIR/$VOLUME_DIR"
MOUNT_PATH="$BASE_DIR/$MOUNT_DIR"

# Check volume directory
if [ ! -d "$VOLUME_PATH" ]; then
  error_msg "Volume directory '$VOLUME_PATH' does not exist."
  exit 1
fi

# Selection: every named container must exist before anything happens.
if [ ${#SELECTED[@]} -gt 0 ]; then
  for _n in "${SELECTED[@]}"; do
    if [ -n "$SSD_NAME" ] && is_vault_name "$_n"; then
      error_msg "-c $_n: the state vault belongs under \$HOME, never on an SSD. Nothing was done."
      exit 1
    fi
  done
  require_selected_containers "$VOLUME_PATH" "${SELECTED[@]}"
fi

# Create mount directory if missing
if [ ! -d "$MOUNT_PATH" ]; then
  info_msg "Creating mount directory: $MOUNT_PATH"
  run_cmd_with_optional_sudo false mkdir -p "$MOUNT_PATH"
fi

# The state vault is mounted FIRST. A plain repo is skipped while
# the vault is unmounted, so it has to be up before anything else is.
# D2: never on an SSD -- SSD mode runs one local unison whose state is on the
# home side, so a vault there would never be read.
CONTAINER_FILES=()
for container_file in "$VOLUME_PATH"/*; do
  [ -f "$container_file" ] || continue
  _b="$(basename "$container_file")"
  # With -c, only the named containers, plus the vault (mounted first so
  # a plain repo is never skipped for want of it).
  if [ ${#SELECTED[@]} -gt 0 ] && ! is_vault_name "${_b%.*}" \
     && ! word_in "${_b%.*}" "${SELECTED[@]}"; then
    continue
  fi
  if is_vault_name "${_b%.*}"; then
    if [ -n "$SSD_NAME" ]; then
      warn_msg "Skipping '$container_file': the state vault belongs under \$HOME, never on an SSD."
      continue
    fi
    CONTAINER_FILES=("$container_file" ${CONTAINER_FILES+"${CONTAINER_FILES[@]}"})
  else
    CONTAINER_FILES+=("$container_file")
  fi
done

# Link <base>/<name> to the container's internal dir, by the one home-link
# rule shared with create and clone (docs/spec.md "The home link"). Never
# runs `ln` over an existing entry: BSD ln treats an existing directory as
# the destination and nests the link inside it, leaving <base>/<name> a
# plaintext directory. Never repoints a link it did not write. A container
# left unlinked stays mounted; its name is added to UNLINKED and the run
# exits 1 at the end.
UNLINKED=()
# Containers veracrypt refused to mount (wrong password, interrupted prompt,
# a damaged header). Never "mounted but not linked": nothing is mounted.
NOT_MOUNTED=()
link_home() {  # <name> <symlink_path> <internal_dir>
  local name="$1" link="$2" want="$3" state target
  state=$(home_link_state "$BASE_DIR" "$name")
  if [ "$state" = foreign-link ] && [ "$(norm_link_target "$BASE_DIR" "$(readlink "$link")")" = "$want" ]; then
    # Our own link under a non-default -m mount directory.
    state=ours
  fi
  case "$state" in
    free)
      info_msg "Creating symbolic link: $link -> $want"
      run_cmd_with_optional_sudo false ln -s "$want" "$link"
      ;;
    ours)
      info_msg "'$link' already links to the container."
      ;;
    foreign-link)
      target=$(readlink "$link")
      warn_msg "'$link' is a link to '$target', not to '$want'. Left untouched: '$name' is mounted but not linked. Remove or repoint '$link' and run vera mount again."
      UNLINKED+=("$name")
      ;;
    *)
      if [ -d "$link" ]; then target="a real directory"; else target="a real file"; fi
      warn_msg "'$link' is $target, not a link: '$name' is mounted but not linked. Move '$link' aside and run vera mount again."
      UNLINKED+=("$name")
      ;;
  esac
}

# Iterate over containers
for container_file in ${CONTAINER_FILES+"${CONTAINER_FILES[@]}"}; do
  if [ ! -f "$container_file" ]; then
    continue
  fi

  container_name="$(basename "$container_file")"
  mount_point="$MOUNT_PATH/${container_name%.*}"
  symlink_path="$BASE_DIR/${container_name%.*}"
  internal_dir="$mount_point/${container_name%.*}"

  # Check if container is already mounted
  if veracrypt --text --list 2>/dev/null | grep -q "$mount_point"; then
    info_msg "Container '$container_name' already mounted at '$mount_point'. Skipping."
    # Still apply the link rule, so "move it aside and run vera mount
    # again" links a container a previous run left unlinked.
    [ -d "$internal_dir" ] && link_home "${container_name%.*}" "$symlink_path" "$internal_dir"
    continue
  fi

  # Prompt (skipped under --stdin, which mounts unattended, and under -c,
  # where naming the container is the answer).
  if [ "$NONINT_PW" = true ] || [ ${#SELECTED[@]} -gt 0 ]; then
    ans="y"
  else
    read -p "Mount '$container_name' to '$mount_point'? (y/n) " ans
  fi
  if [[ "$ans" =~ ^[Yy]$ ]]; then
    info_msg "Mounting '$container_name' -> '$mount_point'..."
    run_cmd_with_optional_sudo false mkdir -p "$mount_point"
    if [ "$NONINT_PW" = true ]; then
      printf '%s\n' "$VERA_PW" | run_cmd_with_optional_sudo true \
        veracrypt --text ${STDIN_FLAG+"${STDIN_FLAG[@]}"} --mount "$container_file" "$mount_point" --pim=0 --keyfiles=
    else
      run_cmd_with_optional_sudo true \
        veracrypt --text --mount "$container_file" "$mount_point" --pim=0 --keyfiles=
    fi
    vc_rc=$?
    # A failed mount leaves only the plaintext mount dir: no clone reset,
    # no link, no state dir there.
    if [ "$vc_rc" -ne 0 ]; then
      error_msg "veracrypt could not mount '$container_file' (exit $vc_rc): '${container_name%.*}' is not mounted."
      NOT_MOUNTED+=("${container_name%.*}")
      continue
    fi

    # A clone's first mount: empty the pair state it was copied with, then
    # drop its marker, before the link step. Only once the internal dir is
    # there -- a failed mount leaves the plaintext mount dir, which must not
    # be touched, and the marker, so a later mount retries.
    if [ -d "$internal_dir" ] && [ -f "$(clone_marker_path "$VOLUME_PATH" "${container_name%.*}")" ]; then
      if clone_marker_reset "$VOLUME_PATH" "${container_name%.*}" "$mount_point"; then
        info_msg "'${container_name%.*}' is a clone: the pair state it was copied with was removed, so its first sync starts fresh."
      else
        warn_msg "Could not reset the copied pair state of clone '${container_name%.*}'; vera sync refuses it until a later vera mount resets it."
      fi
    fi

    # Create symlink if internal dir exists
    if [ -d "$internal_dir" ]; then
      link_home "${container_name%.*}" "$symlink_path" "$internal_dir"
      # The unison state directory, a SIBLING of the internal dir
      # (inside the container, above the replica root), mirroring what
      # create_veracrypt.sh does for a new container. Creating it does not
      # relocate anything: vera sync relocates a side only once its state
      # directory holds an archive (per-side placement); a missing one is
      # what vera sync reports as "not fully initialized". Idempotent; a
      # directory operation, so no sudo.
      state_dir="$mount_point/.unison"
      if [ ! -d "$state_dir" ]; then
        info_msg "Creating unison state directory: $state_dir"
        run_cmd_with_optional_sudo false mkdir -p "$state_dir"
      fi
    else
      if [ "${DEBUG_LEVEL:-0}" -eq 2 ]; then
        info_msg "Dry run: '$internal_dir' would be linked after a real mount."
      else
        warn_msg "No directory '$internal_dir' inside container: '${container_name%.*}' is mounted but not linked."
        UNLINKED+=("${container_name%.*}")
      fi
    fi
  else
    info_msg "Skipping '$container_name'."
  fi
done

if [ ${#NOT_MOUNTED[@]} -gt 0 ]; then
  error_msg "Could not mount: ${NOT_MOUNTED[*]}"
fi
if [ ${#UNLINKED[@]} -gt 0 ]; then
  error_msg "Mounted but not linked: ${UNLINKED[*]}"
fi
if [ ${#NOT_MOUNTED[@]} -gt 0 ] || [ ${#UNLINKED[@]} -gt 0 ]; then
  exit 1
fi
