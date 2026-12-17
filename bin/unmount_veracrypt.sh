#!/usr/bin/env bash
#
# unmount_veracrypt.sh
#
# Purpose:
#   Unmounts VeraCrypt containers and optionally ejects the SSD, if no containers remain.
#

usage() {
  echo "Usage: ${VERA_PROG:-$0} [-c <name>]... [-i] [-n] [--debug|--dry-run] [-h] [SSD_NAME]"
  echo "  -c   Unmount only the named container (repeatable); the state vault"
  echo "       only when named, and then last. A name with no container file is"
  echo "       refused before anything is dismounted; one not mounted is"
  echo "       reported. The SSD is ejected only when none of its containers"
  echo "       is left mounted."
  echo "  -i   Interactive (prompt before unmounting each container)"
  echo "  -n   No eject"
  echo "  --debug    Print each command, then run it"
  echo "  --dry-run  Print each command, do not run it (not with --debug)"
  echo "  -h   Show this help and exit"
  echo "  [SSD_NAME]  Name of SSD at /Volumes/<SSD_NAME>. If omitted, uses"
  echo "              \$HOME as base directory (localhost mode, no ejection)."
  echo "Examples:"
  echo "  ${VERA_PROG:-$0} mySSD    # unmount containers under /Volumes/mySSD, then eject"
  echo "  ${VERA_PROG:-$0}          # unmount containers under \$HOME, no ejection"
  echo "  ${VERA_PROG:-$0} -c notes # unmount only 'notes' under \$HOME"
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

INTERACTIVE=false
NOEJECT=false
DEBUG_LEVEL=0
SELECTED=()

# Strip the long-only --debug / --dry-run before getopts (short
# options only).
_args=()
for _a in "$@"; do
  case "$_a" in
    --debug|--debug=*|--dry-run|--dry-run=*) set_debug_flag "$_a" ;;
    *) _args+=("$_a") ;;
  esac
done
set -- ${_args+"${_args[@]}"}

[[ "${1:-}" == "--version" ]] && { echo "$VERSION"; exit 0; }
[[ "${1:-}" == "--help" ]] && { usage; exit 0; }
while getopts "hinc:DE" opt; do
  case $opt in
    h) usage; exit 0 ;;
    c) SELECTED+=("$OPTARG") ;;
    i) INTERACTIVE=true ;;
    n) NOEJECT=true ;;
    D|E) refuse_removed_debug_flag "$opt" ;;
    *) usage >&2; exit 1 ;;
  esac
done
shift $((OPTIND - 1))
refuse_late_options "the SSD name" 1 "$@"

# localhost mode is the default when SSD_NAME is omitted. LOCALHOST
# stays as the internal marker driving the eject-skip branches below.
SSD_NAME="${1:-}"
if [ -z "$SSD_NAME" ]; then
  info_msg "No SSD name given; using \$HOME as base directory, skipping SSD ejection."
  LOCALHOST=true
  BASE_DIR="$HOME"
else
  LOCALHOST=false
  # VERA_SYNC_VOLUMES_DIR overrides /Volumes (test-only, the same seam as
  # vera mount and vera sync).
  BASE_DIR="${VERA_SYNC_VOLUMES_DIR:-/Volumes}/$SSD_NAME"

  if [ ! -d "$BASE_DIR" ]; then
    error_msg "SSD '$SSD_NAME' not mounted at '$BASE_DIR'."
    exit 1
  fi
fi

if [ ${#SELECTED[@]} -gt 0 ]; then
  require_selected_containers "$BASE_DIR/volume" "${SELECTED[@]}"
fi

info_msg "Unmounting VeraCrypt containers from '$BASE_DIR'..."

MOUNTED_VOLUMES=$(veracrypt --text --list 2>/dev/null | grep "$BASE_DIR" | awk '{print $2}')

# With -c, keep only the named containers; the rest stay mounted and are
# remembered so the eject decision can see them.
LEFT_MOUNTED=""
if [ ${#SELECTED[@]} -gt 0 ]; then
  _kept="" _seen=""
  for _v in $MOUNTED_VOLUMES; do
    _b="$(basename "$_v")"; _b="${_b%.*}"
    if word_in "$_b" "${SELECTED[@]}"; then
      _kept="$_kept$_v"$'\n'
      _seen="$_seen $_b"
    else
      LEFT_MOUNTED="$LEFT_MOUNTED $_b"
    fi
  done
  for _n in "${SELECTED[@]}"; do
    case " $_seen " in
      *" $_n "*) ;;
      *) info_msg "'$_n' is not mounted from '$BASE_DIR'; nothing to do for it." ;;
    esac
  done
  MOUNTED_VOLUMES="$_kept"
fi

# The state vault is dismounted LAST, so it stays up until every
# container whose sync could need it is down.
_others="" _vault=""
for _v in $MOUNTED_VOLUMES; do
  _b="$(basename "$_v")"
  if is_vault_name "${_b%.*}"; then
    _vault="$_vault$_v"$'\n'
  else
    _others="$_others$_v"$'\n'
  fi
done
MOUNTED_VOLUMES="$(printf '%s%s' "$_others" "$_vault")"

if [ -z "$MOUNTED_VOLUMES" ]; then
  info_msg "No VeraCrypt containers currently mounted from '$BASE_DIR'."
  if [ -n "$LEFT_MOUNTED" ] && [ "$LOCALHOST" = false ] && [ "$NOEJECT" = false ]; then
    info_msg "Containers remain mounted from '$BASE_DIR' (not named with -c):$LEFT_MOUNTED; not ejecting SSD '$SSD_NAME'."
    exit 0
  fi
  # Possibly still eject if not -l or -n
  if [ "$LOCALHOST" = false ] && [ "$NOEJECT" = false ]; then
    info_msg "Ejecting SSD '$SSD_NAME'..."
    run_cmd_with_optional_sudo false diskutil eject "$BASE_DIR"
  fi
  exit 0
else
  info_msg "Found the following mounted containers:"
  echo "$MOUNTED_VOLUMES"
  echo
fi

# A declined prompt and a failed dismount are different outcomes.
# Declining leaves a container mounted by the operator's choice (exit 0); a
# failed dismount is an error (exit 1). Either one keeps the SSD attached.
DECLINED=""
FAILED=false

for mount_point in $MOUNTED_VOLUMES; do
  if [ "$INTERACTIVE" = true ]; then
    read -p "Unmount container at '$mount_point'? (y/n) " response
    if [[ ! "$response" =~ ^[Yy]$ ]]; then
      info_msg "Skipping '$mount_point'."
      DECLINED="$DECLINED $mount_point"
      continue
    fi
  fi

  info_msg "Unmounting container at '$mount_point'..."
  run_cmd_with_optional_sudo true veracrypt --text --dismount "$mount_point"
  if [ $? -ne 0 ]; then
    error_msg "Failed to unmount '$mount_point'."
    FAILED=true
  fi
  echo
done

if [ -n "$DECLINED" ]; then
  info_msg "Left mounted at your request:$DECLINED"
fi

# Eject if appropriate
if [ "$LOCALHOST" = false ] && [ "$NOEJECT" = false ]; then
  if [ "$FAILED" = true ]; then
    error_msg "One or more containers failed to unmount. Skipping SSD ejection."
    exit 1
  elif [ -n "$DECLINED" ]; then
    info_msg "Containers remain mounted; not ejecting SSD '$SSD_NAME'."
  elif [ -n "$LEFT_MOUNTED" ]; then
    info_msg "Containers remain mounted from '$BASE_DIR' (not named with -c):$LEFT_MOUNTED; not ejecting SSD '$SSD_NAME'."
  else
    info_msg "Ejecting SSD '$SSD_NAME'..."
    run_cmd_with_optional_sudo false diskutil eject "$BASE_DIR"
  fi
else
  if [ "$LOCALHOST" = true ]; then
    info_msg "Localhost mode: skipping SSD ejection."
  elif [ "$NOEJECT" = true ]; then
    info_msg "No-eject option specified."
  fi
  if [ "$FAILED" = true ]; then
    error_msg "One or more containers failed to unmount."
    exit 1
  fi
fi

info_msg "Done."

