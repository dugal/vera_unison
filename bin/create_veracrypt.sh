#!/usr/bin/env bash
#
# create_veracrypt.sh
#
# Purpose:
#   Creates a VeraCrypt container of specified size, mounts it, initializes
#   its top-level directory and unison state directory, and leaves it
#   mounted and linked at ~/<name>. With --unmount it dismounts at the end
#   instead, for copying the container file elsewhere; the link is then made
#   by the next vera mount.
#
#   With --from <path>: measures a local directory tree, creates a
#   container sized to hold it, copies the tree in with ditto, verifies the
#   copy, and leaves the container mounted and linked at ~/<name>.
#
#   With --clone: block-copies a container to or from another macOS vera
#   node over ssh (see the --clone block below).
#

usage() {
  echo "Usage: ${VERA_PROG:-$0} -s <size> [--unmount] [-v <volume_directory>] [-m <mount_directory>] [--stdin] [--debug|--dry-run] [-h] <container_name>"
  echo "       ${VERA_PROG:-$0} --from <path> [-s <size>] [--replace] [--checksum] [-v <dir>] [-m <dir>] [--stdin] [--debug|--dry-run] [<container_name>]"
  echo "       ${VERA_PROG:-$0} --clone <host>:<name> [--stdin] [--debug|--dry-run]"
  echo "       ${VERA_PROG:-$0} --clone <name> --on <host>: [--debug|--dry-run]"
  echo "       ${VERA_PROG:-$0} --clone <name> --on <SSD_NAME> [--debug|--dry-run]"
  echo "       ${VERA_PROG:-$0} --vault [-s <size>] [-v <volume_directory>] [-m <mount_directory>] [--stdin] [--debug|--dry-run]"
  echo "  (plain form)       Create an empty container, initialize its top-level"
  echo "                     directory, and leave it mounted at ~/mount/<name> and"
  echo "                     linked at ~/<name>. Refused before anything is created"
  echo "                     when ~/<name> already exists (a directory, a file or"
  echo "                     any link)."
  echo "  -s <size>          Container size (e.g., 10M, 1G); with --vault, default 256M;"
  echo "                     with --from, optional and refused when smaller than the"
  echo "                     size the tree needs"
  echo "  --from <path>      Make the container from a local directory tree: measure"
  echo "                     it, create a container sized to hold it (the larger of"
  echo "                     need x 1.25 and need + 64M), copy the tree in with ditto,"
  echo "                     verify the copy, and leave the container mounted and"
  echo "                     linked at ~/<name>. container_name defaults to the"
  echo "                     tree's last path component. The tree is never changed"
  echo "                     unless --replace is given. Refused before anything is"
  echo "                     created when the tree holds FIFOs, sockets, devices,"
  echo "                     unreadable entries or files whose ACL denies delete,"
  echo "                     or when there is not enough free space."
  echo "  --replace          With --from, when the tree is ~/<name> itself: after the"
  echo "                     copy is verified, rename it to ~/<name>.pre-vera and put"
  echo "                     the container's link in its place. Nothing is deleted."
  echo "  --checksum         With --from, also compare every file's content"
  echo "  --unmount          Plain form only: dismount the container at the end"
  echo "                     instead of leaving it mounted and linked, so the"
  echo "                     container file can be copied elsewhere (an SSD's"
  echo "                     volume/, another host). ~/<name> must still be free:"
  echo "                     the next vera mount links it."
  echo "  --clone <host>:<name>"
  echo "                     Copy container <name> from <host> (another macOS vera"
  echo "                     node, over ssh) to this machine, block for block, and"
  echo "                     leave it mounted and linked at ~/<name> with its pair"
  echo "                     state reset. Needs the source's password and sudo. The"
  echo "                     source must be dismounted; it is never changed."
  echo "  --clone <name> --on <host>:"
  echo "                     Copy local container <name> to ~/volume on <host> and"
  echo "                     mark it as a clone; run vera mount on <host> next (it"
  echo "                     resets the copied pair state). Needs no password."
  echo "  --clone <name> --on <SSD_NAME>"
  echo "                     Copy local container <name> to /Volumes/<SSD_NAME>/volume"
  echo "                     (no ':' means an attached SSD), verify it by sha256 and"
  echo "                     mark it as a clone; run vera mount <SSD_NAME> next (it"
  echo "                     resets the copied pair state), then vera sync <SSD_NAME>."
  echo "                     A clone keeps its source's name and shares its master"
  echo "                     key and password; --from makes a new key. Names may hold"
  echo "                     only letters, digits, '_' and '-'. vera on <host> must"
  echo "                     be v3.4.0 or later (VERA_REMOTE_VERA names it when it"
  echo "                     is not on the non-interactive ssh PATH)."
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
  echo "  --dry-run          Print each command, do not run it (not with --debug);"
  echo "                     with --from, measure the tree and print the sizes and"
  echo "                     the plan without changing anything"
  echo "  -h                 Show this help and exit"
  echo "  container_name     filename of veracrypt container to create"
  echo "Examples:"
  echo "  ${VERA_PROG:-$0} -s 5G personal"
  echo "  ${VERA_PROG:-$0} -s 5G personal --unmount"
  echo "  ${VERA_PROG:-$0} --from ~/projects/notes"
  echo "  ${VERA_PROG:-$0} --from ~/notes --replace"
  echo "  ${VERA_PROG:-$0} --clone mini:notes"
  echo "  ${VERA_PROG:-$0} --clone notes --on mini:"
  echo "  ${VERA_PROG:-$0} --clone notes --on mySSD"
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

VERSION="v3.5.0"

# Default variables
VOLUME_DIR="volume"
MOUNT_DIR="mount"
SIZE=""
DEBUG_LEVEL=0
QUIET_MODE=false

# Forms of the cross-machine create grammar this version does not build. Refused
# by name so they are never misparsed as a path or a container name.
refuse_not_yet() {
  error_msg "vera create $1 is not supported yet."
  exit 1
}

# strip the long-form flags before getopts (which only handles
# short options); v3.0.0 adds --debug / --dry-run. USE_STDIN drives non-interactive password passthrough.
# v3.3.0 adds --from <path> (also --from=<path>), --replace and --checksum.
USE_STDIN=false
VAULT_MODE=false
FROM_GIVEN=false
FROM_SRC=""
REPLACE=false
CHECKSUM=false
UNMOUNT_AT_END=false
CLONE_GIVEN=false
CLONE_SRC=""
ON_GIVEN=false
ON_TARGET=""
_args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --stdin) USE_STDIN=true ;;
    --vault) VAULT_MODE=true ;;
    --debug|--debug=*|--dry-run|--dry-run=*) set_debug_flag "$1" ;;
    --from)
      if [ $# -lt 2 ]; then
        error_msg "--from needs a path."
        exit 1
      fi
      FROM_GIVEN=true; FROM_SRC="$2"; shift ;;
    --from=*) FROM_GIVEN=true; FROM_SRC="${1#--from=}" ;;
    --replace) REPLACE=true ;;
    --checksum) CHECKSUM=true ;;
    --unmount) UNMOUNT_AT_END=true ;;
    --clone|--on)
      if [ $# -lt 2 ]; then
        error_msg "$1 needs a value."
        exit 1
      fi
      if [ "$1" = --clone ]; then CLONE_GIVEN=true; CLONE_SRC="$2"; else ON_GIVEN=true; ON_TARGET="$2"; fi
      shift ;;
    --clone=*) CLONE_GIVEN=true; CLONE_SRC="${1#--clone=}" ;;
    --on=*) ON_GIVEN=true; ON_TARGET="${1#--on=}" ;;
    --) _args+=("$@"); break ;;
    *) _args+=("$1") ;;
  esac
  shift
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
refuse_late_options "the container name" 1 "$@"

CONTAINER_NAME="${1:-}"

if [ "$FROM_GIVEN" = false ]; then
  if [ "$REPLACE" = true ] || [ "$CHECKSUM" = true ]; then
    error_msg "--replace and --checksum apply only with --from <path>."
    exit 1
  fi
elif [ "$VAULT_MODE" = true ]; then
  error_msg "--from cannot be combined with --vault: the state vault is created empty."
  exit 1
elif [ "$UNMOUNT_AT_END" = true ]; then
  error_msg "--unmount applies only to a plain create: --from leaves the container mounted and linked."
  exit 1
fi

# The vault is created only through --vault, under its fixed
# name, so an ordinary container can never take the reserved name.
if [ "$VAULT_MODE" = true ]; then
  if [ -n "$CONTAINER_NAME" ]; then
    error_msg "--vault takes no container name: the state vault is always named '$VAULT_NAME'."
    exit 1
  fi
  CONTAINER_NAME="$VAULT_NAME"
  SIZE="${SIZE:-256M}"
elif [ "$FROM_GIVEN" = false ] && is_vault_name "${CONTAINER_NAME%.*}"; then
  error_msg "'$CONTAINER_NAME' is reserved for the state vault. Create it with: ${VERA_PROG:-$0} --vault"
  exit 1
fi

BASE_DIR="$HOME"
VOLUME_PATH="$BASE_DIR/$VOLUME_DIR"
MOUNT_PATH="$BASE_DIR/$MOUNT_DIR"

# ---------------------------------------------------------------------------
# --from prechecks. Everything that can refuse runs here, before
# anything is created; --dry-run stops at the end of this block.
# ---------------------------------------------------------------------------

# Free bytes on the filesystem holding <path> (or its nearest existing
# ancestor, when <path> does not exist yet).
free_bytes_at() {
  local p="$1"
  while [ ! -e "$p" ] && [ "$p" != "/" ]; do
    p=$(dirname "$p")
  done
  df -k -P "$p" 2>/dev/null | awk 'NR == 2 { printf "%.0f\n", $4 * 1024 }'
}

# Bytes as M with one decimal, for reports.
fmt_mb() {
  awk -v b="$1" 'BEGIN { printf "%.1fM", b / 1048576 }'
}

# veracrypt writes 256K of headers beyond the volume (measured on real containers).
VC_HEADER_BYTES=262144

# ---------------------------------------------------------------------------
# --clone: block-copy a container between two macOS vera nodes.
#
#   pull  --clone <host>:<name>         remote container -> here; ends
#                                       mounted and linked, pair state reset
#   push  --clone <name> --on <host>:   local container -> <host>; stops at
#                                       copied, marked for reset at its
#                                       first mount there
#
# Every refusal happens before anything is copied. The copy goes to a
# dotfile temp name at the destination (vera mount ignores dotfiles), is
# checked by sha256 on both ends, and is renamed into place only on a match,
# after the clone marker is written, so no placed copy is ever unmarked. The
# source is never touched. Remote work is one POSIX sh script per round
# trip with every value shell-quoted; names are restricted to letters,
# digits, '_' and '-' because rsync's remote-path quoting differs between
# rsync versions and openrsync.
# ---------------------------------------------------------------------------

# The remote vera, for a peer whose non-interactive PATH lacks it.
VERA_REMOTE_VERA="${VERA_REMOTE_VERA:-vera}"
# The first release whose vera mount resets a clone and whose vera sync
# refuses one; the other machine must run it or later.
CLONE_MIN_VERSION="v3.4.0"

# 0 when <have> is a vX.Y.Z release at or above <want>. Anything else -- an
# unstamped dev build, an empty answer -- is not.
version_at_least() {
  case "$1" in
    v[0-9]*.[0-9]*.[0-9]*) ;;
    *) return 1 ;;
  esac
  awk -v a="${1#v}" -v b="${2#v}" 'BEGIN {
    split(a, x, "."); split(b, y, ".")
    for (i = 1; i <= 3; i++) {
      if (x[i] + 0 > y[i] + 0) exit 0
      if (x[i] + 0 < y[i] + 0) exit 1
    }
    exit 0
  }'
}
CLONE_SSH=(ssh -o BatchMode=yes)

clone_refuse() {
  error_msg "$1"
  exit 1
}

# Run a POSIX sh script on <host> (one round trip).
clone_remote_sh() {
  "${CLONE_SSH[@]}" "$1" "sh -c $(shell_quote "$2")"
}

# POSIX sh script printing key=value facts about container <name> under
# $HOME on the machine that runs it. <vera> is the vera command whose
# version to report, or empty to skip that question.
clone_probe_sh() {
  local nq vq
  nq=$(shell_quote "$1")
  vq=$(shell_quote "${2:-}")
  cat <<EOF
n=$nq
vera=$vq
v="\$HOME/volume"; m="\$HOME/mount/\$n"; l="\$HOME/\$n"
echo "os=\$(uname -s)"
f=""
for c in "\$v/\$n" "\$v/\$n".*; do
  [ -f "\$c" ] || continue
  e=\${c#"\$v/\$n"}; e=\${e#.}
  case "\$e" in *.*) continue ;; esac
  f="\$c"; break
done
echo "file=\${f##*/}"
[ -n "\$f" ] && echo "size=\$(stat -f %z "\$f")"
if veracrypt --text --list 2>/dev/null | awk -v f="\$f" -v m="\$m" '(f != "" && \$2 == f) || \$NF == m { found = 1 } END { exit !found }'; then
  echo mounted=yes
else
  echo mounted=no
fi
if [ -d "\$m" ]; then
  if [ -n "\$(ls -A "\$m" 2>/dev/null)" ]; then echo mountdir=nonempty; else echo mountdir=empty; fi
else
  echo mountdir=absent
fi
if [ -L "\$l" ]; then echo "link=link:\$(readlink "\$l")"; elif [ -e "\$l" ]; then echo link=occupied; else echo link=free; fi
p="\$v"; while [ ! -e "\$p" ] && [ "\$p" != / ]; do p=\$(dirname "\$p"); done
echo "free=\$(df -k -P "\$p" 2>/dev/null | awk 'NR == 2 { printf "%.0f", \$4 * 1024 }')"
if [ -n "\$vera" ]; then
  echo "version=\$("\$vera" --version 2>/dev/null)"
fi
EOF
}

# Value of <key> in probe output <facts>.
clone_fact() {
  printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -1
}

clone_sha256_local() {
  shasum -a 256 "$1" | awk '{ print $1 }'
}

# sha256 of $HOME/volume/<file> on <host>.
clone_sha256_remote() {
  clone_remote_sh "$1" "shasum -a 256 \"\$HOME/volume\"/$(shell_quote "$2")" | awk '{ print $1 }'
}

# rsync <src> <dst> with --partial, up to three attempts, so a dropped
# connection resumes from what already arrived.
clone_rsync() {
  local i=1
  while :; do
    if run_cmd_with_optional_sudo false rsync -e "${CLONE_SSH[*]}" --partial "$1" "$2"; then
      return 0
    fi
    [ "$i" -ge 3 ] && return 1
    i=$((i + 1))
    warn_msg "The copy was interrupted; resuming (attempt $i of 3)..."
  done
}

if [ "$CLONE_GIVEN" = true ]; then
  [ "$FROM_GIVEN" = true ] && clone_refuse "--from and --clone cannot be combined: --from makes a new container, --clone copies one."
  [ "$VAULT_MODE" = true ] && clone_refuse "--clone cannot be combined with --vault: the state vault is never cloned."
  [ -n "$SIZE" ] && clone_refuse "-s does not apply to --clone: the copy is the size of its source."
  [ "$UNMOUNT_AT_END" = true ] && clone_refuse "--unmount does not apply to --clone: a pull ends mounted and linked, a push mounts nothing."

  case "$CLONE_SRC" in
    *:*)
      CLONE_DIR=pull
      CLONE_HOST="${CLONE_SRC%%:*}"
      CLONE_NAME="${CLONE_SRC#*:}"
      if [ "$ON_GIVEN" = true ]; then
        clone_refuse "--clone <host>:<name> copies to this machine and takes no --on. Copying between two other machines is not supported: run vera create on one of them."
      fi
      ;;
    *)
      CLONE_DIR=push
      CLONE_NAME="$CLONE_SRC"
      [ "$ON_GIVEN" = true ] || clone_refuse "--clone <name> needs a destination: --on <host>: (or give --clone <host>:<name> to copy from <host> to here)."
      case "$ON_TARGET" in
        *:) CLONE_HOST="${ON_TARGET%:}" ;;
        *:*) clone_refuse "--on <host>: takes no path after the ':'; the copy always goes to ~/volume on <host>." ;;
        *) CLONE_DIR=ssd; CLONE_SSD="$ON_TARGET" ;;
      esac
      ;;
  esac

  if [ "$CLONE_DIR" = ssd ]; then
    case "$CLONE_SSD" in
      ''|-*|*/*|.|..)
        clone_refuse "'$CLONE_SSD' is not an SSD name: give the name it is attached under in /Volumes (or <host>: with the ':' to copy to another machine)." ;;
    esac
  else
    case "$CLONE_HOST" in
      ''|-*|*[!A-Za-z0-9._@-]*)
        clone_refuse "'$CLONE_HOST' is not a host vera can clone to or from: use an ssh host name or alias (letters, digits, '.', '_', '-', '@')." ;;
    esac
  fi
  case "$CLONE_NAME" in
    ''|-*|*[!A-Za-z0-9_-]*)
      clone_refuse "'$CLONE_NAME' cannot be cloned: a cloned container's name may hold only letters, digits, '_' and '-'." ;;
  esac
  if is_vault_name "$CLONE_NAME"; then
    clone_refuse "'$CLONE_NAME' is the state vault, which is never synced and never cloned."
  fi
  if [ -n "$CONTAINER_NAME" ] && [ "$CONTAINER_NAME" != "$CLONE_NAME" ]; then
    clone_refuse "A clone keeps its source's name ('$CLONE_NAME'): vera sync pairs containers by name. Leave the name out, or give '$CLONE_NAME'."
  fi
  CONTAINER_NAME="$CLONE_NAME"
  if [ "$CLONE_DIR" != pull ] && [ "$USE_STDIN" = true ]; then
    clone_refuse "--stdin does not apply to a push: nothing is mounted here or there."
  fi

  # ---- Onto an attached SSD: a local copy into <SSD>/volume, checked like a
  # push to a host, and like one it stops at copied and marked. The SSD's
  # first vera mount resets the copied pair state; vera sync refuses the name
  # on the SSD side until then.
  if [ "$CLONE_DIR" = ssd ]; then
    SSD_BASE="${VERA_SYNC_VOLUMES_DIR:-/Volumes}/$CLONE_SSD"
    if [ ! -d "$SSD_BASE" ]; then
      clone_refuse "No SSD named '$CLONE_SSD' is attached ('$SSD_BASE' does not exist). To copy to another machine instead, write the host with a ':' (--on $CLONE_SSD:)."
    fi
    _drift=$(detect_ssd_ordinal_drift "$CLONE_SSD")
    if [ -n "$_drift" ]; then
      clone_refuse "SSD '$CLONE_SSD' is also mounted as '$_drift' (an ordinal-suffixed mount): eject it and attach it again cleanly. Nothing was copied."
    fi
    info_msg "Checking '$CLONE_NAME' on this machine and on SSD '$CLONE_SSD'..."
    LOCAL_FACTS=$(sh -c "$(clone_probe_sh "$CLONE_NAME" "")")
    SSD_FACTS=$(HOME="$SSD_BASE" sh -c "$(clone_probe_sh "$CLONE_NAME" "")")
    SRC_FILE=$(clone_fact "$LOCAL_FACTS" file)
    SRC_SIZE=$(clone_fact "$LOCAL_FACTS" size)
    [ -n "$SRC_FILE" ] || clone_refuse "No container named '$CLONE_NAME' in ~/volume on this machine."
    if [ "$(clone_fact "$LOCAL_FACTS" mounted)" = yes ]; then
      clone_refuse "'$CLONE_NAME' is mounted on this machine; a block copy of a mounted container is not consistent. Dismount it first: vera unmount"
    fi
    _df=$(clone_fact "$SSD_FACTS" file)
    [ -z "$_df" ] || clone_refuse "A container named '$CLONE_NAME' already exists on SSD '$CLONE_SSD': $SSD_BASE/volume/$_df."
    [ "$(clone_fact "$SSD_FACTS" mountdir)" != nonempty ] ||
      clone_refuse "$SSD_BASE/mount/$CLONE_NAME exists and is not empty."
    case "$(clone_fact "$SSD_FACTS" link)" in
      free) ;;
      link:*) clone_refuse "$SSD_BASE/$CLONE_NAME is a link to '$(clone_fact "$SSD_FACTS" link | sed 's/^link://')'; the clone's link needs that name on the SSD." ;;
      *) clone_refuse "$SSD_BASE/$CLONE_NAME already exists; the clone's link needs that name on the SSD. Move it aside first." ;;
    esac
    _free=$(clone_fact "$SSD_FACTS" free)
    if [ "${_free:-0}" -lt "${SRC_SIZE:-0}" ]; then
      clone_refuse "Not enough free space for '$CLONE_NAME' ($(fmt_mb "$SRC_SIZE")) on SSD '$CLONE_SSD': $(fmt_mb "${_free:-0}") free. Nothing was copied."
    fi

    SSD_VOL="$SSD_BASE/volume"
    PART="$SSD_VOL/.$CLONE_NAME.vera-partial"
    MARKER="$SSD_VOL/.$CLONE_NAME$CLONE_MARKER_SUFFIX"
    echo "Clone:           '$CLONE_NAME' ($(fmt_mb "$SRC_SIZE")) onto SSD '$CLONE_SSD'"
    echo "Plan:"
    echo "  copy     $VOLUME_PATH/$SRC_FILE -> $PART"
    echo "  verify   sha256 of the whole file on both sides"
    echo "  place    $SSD_VOL/$SRC_FILE, with the clone marker $MARKER"
    echo "  then:    vera mount $CLONE_SSD (resets the copied pair state), then vera sync $CLONE_SSD"
    echo "Note:            the copy shares the source's master key and password, so one captured key unlocks both; vera create --from makes a new key."
    if [ "${DEBUG_LEVEL:-0}" -eq 2 ]; then
      echo "Dry run: nothing was changed."
      exit 0
    fi

    ssd_fail() {
      trap - INT TERM HUP
      [ -n "${1:-}" ] && error_msg "$1"
      rm -f "$PART"
      error_msg "The source was not changed."
      exit 1
    }
    trap 'echo; ssd_fail "Interrupted."' INT TERM HUP
    if [ ! -d "$SSD_VOL" ]; then
      run_cmd_with_optional_sudo false mkdir -p "$SSD_VOL" || ssd_fail "Could not create '$SSD_VOL'."
    fi
    info_msg "Copying '$SRC_FILE' to SSD '$CLONE_SSD'..."
    run_cmd_with_optional_sudo false cp "$VOLUME_PATH/$SRC_FILE" "$PART" || ssd_fail "The copy to '$PART' did not finish."
    info_msg "Verifying the copy (sha256 on both sides)..."
    _a=$(clone_sha256_local "$VOLUME_PATH/$SRC_FILE")
    _b=$(clone_sha256_local "$PART")
    if [ -z "$_a" ] || [ "$_a" != "$_b" ]; then
      ssd_fail "The copy on SSD '$CLONE_SSD' does not match the source (sha256 '$_a' here, '$_b' there)."
    fi
    : > "$MARKER" || ssd_fail "Could not write the clone marker '$MARKER'."
    if ! mv "$PART" "$SSD_VOL/$SRC_FILE"; then
      rm -f "$MARKER"
      ssd_fail "Could not put the copy in place at '$SSD_VOL/$SRC_FILE'."
    fi
    trap - INT TERM HUP
    info_msg "Copied '$CLONE_NAME' to $SSD_VOL/$SRC_FILE, marked as a clone."
    info_msg "Next: vera mount $CLONE_SSD (it resets the copied pair state), then vera sync $CLONE_SSD"
    info_msg "The copy shares this container's master key and password."
    exit 0
  fi

  CLONE_CANON=$(canonical_ssh_url "$CLONE_HOST")
  [ -n "$CLONE_CANON" ] || clone_refuse "ssh cannot resolve '$CLONE_HOST' (ssh -G found no host name or user)."

  info_msg "Checking '$CLONE_NAME' on this machine and on $CLONE_HOST..."
  LOCAL_FACTS=$(sh -c "$(clone_probe_sh "$CLONE_NAME" "")")
  REMOTE_FACTS=$(clone_remote_sh "$CLONE_HOST" "$(clone_probe_sh "$CLONE_NAME" "$VERA_REMOTE_VERA")") ||
    clone_refuse "Could not reach $CLONE_HOST over ssh (key authentication, BatchMode). Nothing was copied."

  [ "$(clone_fact "$REMOTE_FACTS" os)" = Darwin ] ||
    clone_refuse "$CLONE_HOST is not macOS ($(clone_fact "$REMOTE_FACTS" os)); clone works only between macOS vera nodes."
  _pv=$(clone_fact "$REMOTE_FACTS" version)
  if ! version_at_least "$_pv" "$CLONE_MIN_VERSION"; then
    clone_refuse "vera on $CLONE_HOST ('$VERA_REMOTE_VERA') is '${_pv:-not found}'; clone needs $CLONE_MIN_VERSION or later there, because an older vera mount would not reset the copied pair state and an older vera sync would not refuse before that. Upgrade vera on $CLONE_HOST, then run this again."
  fi

  if [ "$CLONE_DIR" = pull ]; then
    SRC_FACTS="$REMOTE_FACTS"; DST_FACTS="$LOCAL_FACTS"
    SRC_WHERE="on $CLONE_HOST"; DST_WHERE="on this machine"
    UNMOUNT_HINT="vera unmount (on $CLONE_HOST)"
  else
    SRC_FACTS="$LOCAL_FACTS"; DST_FACTS="$REMOTE_FACTS"
    SRC_WHERE="on this machine"; DST_WHERE="on $CLONE_HOST"
    UNMOUNT_HINT="vera unmount"
  fi

  # Source: present and unmounted.
  SRC_FILE=$(clone_fact "$SRC_FACTS" file)
  SRC_SIZE=$(clone_fact "$SRC_FACTS" size)
  [ -n "$SRC_FILE" ] || clone_refuse "No container named '$CLONE_NAME' in ~/volume $SRC_WHERE."
  if [ "$(clone_fact "$SRC_FACTS" mounted)" = yes ]; then
    clone_refuse "'$CLONE_NAME' is mounted $SRC_WHERE; a block copy of a mounted container is not consistent. Dismount it first: $UNMOUNT_HINT"
  fi

  # Destination: nothing of that name, enough space.
  _df=$(clone_fact "$DST_FACTS" file)
  [ -z "$_df" ] || clone_refuse "A container named '$CLONE_NAME' already exists $DST_WHERE: ~/volume/$_df."
  [ "$(clone_fact "$DST_FACTS" mountdir)" != nonempty ] ||
    clone_refuse "~/mount/$CLONE_NAME $DST_WHERE exists and is not empty."
  if [ "$CLONE_DIR" = pull ]; then
    case "$(home_link_state "$BASE_DIR" "$CLONE_NAME")" in
      free) ;;
      ours) clone_refuse "'$BASE_DIR/$CLONE_NAME' is a leftover link from a container no longer here. Remove it with: vera clean" ;;
      foreign-link) clone_refuse "'$BASE_DIR/$CLONE_NAME' is a link to '$(readlink "$BASE_DIR/$CLONE_NAME")'; the clone's link needs that name." ;;
      *) clone_refuse "'$BASE_DIR/$CLONE_NAME' already exists; the clone's link needs that name. Move it aside first." ;;
    esac
  else
    case "$(clone_fact "$DST_FACTS" link)" in
      free) ;;
      link:*) clone_refuse "~/$CLONE_NAME on $CLONE_HOST is a link to '$(clone_fact "$DST_FACTS" link | sed 's/^link://')'; the clone's link needs that name there." ;;
      *) clone_refuse "~/$CLONE_NAME already exists on $CLONE_HOST; the clone's link needs that name there. Move it aside first." ;;
    esac
  fi
  _free=$(clone_fact "$DST_FACTS" free)
  if [ "${_free:-0}" -lt "${SRC_SIZE:-0}" ]; then
    clone_refuse "Not enough free space for '$CLONE_NAME' ($(fmt_mb "$SRC_SIZE")) in ~/volume $DST_WHERE: $(fmt_mb "${_free:-0}") free. Nothing was copied."
  fi

  PART=".$CLONE_NAME.vera-partial"
  MARKER_NAME=".$CLONE_NAME$CLONE_MARKER_SUFFIX"
  MOUNT_POINT="$MOUNT_PATH/$CLONE_NAME"
  TOP_DIR="$MOUNT_POINT/$CLONE_NAME"
  echo "Clone:           $CLONE_DIR '$CLONE_NAME' ($(fmt_mb "$SRC_SIZE"))"
  echo "Peer:            $CLONE_HOST ($CLONE_CANON, vera $(clone_fact "$REMOTE_FACTS" version))"
  echo "Plan:"
  if [ "$CLONE_DIR" = pull ]; then
    echo "  copy     $CLONE_HOST:~/volume/$SRC_FILE -> $VOLUME_PATH/$PART (rsync over ssh, resumable)"
    echo "  verify   sha256 of the whole file on both ends"
    echo "  place    $VOLUME_PATH/$SRC_FILE (with the clone marker $VOLUME_PATH/$MARKER_NAME)"
    echo "  mount    $MOUNT_POINT (needs the source's password and sudo)"
    echo "  reset    empty $MOUNT_POINT/.unison: the source's pairs do not carry over"
    echo "  link     $BASE_DIR/$CLONE_NAME -> $TOP_DIR"
    echo "  leave the container mounted"
  else
    echo "  copy     $VOLUME_PATH/$SRC_FILE -> $CLONE_HOST:~/volume/$PART (rsync over ssh, resumable)"
    echo "  verify   sha256 of the whole file on both ends"
    echo "  place    $CLONE_HOST:~/volume/$SRC_FILE, with the clone marker ~/volume/$MARKER_NAME"
    echo "  then on $CLONE_HOST: vera mount (resets the copied pair state), then from here: vera sync -r $CLONE_HOST"
  fi
  echo "Note:            the copy shares the source's master key and password, so one captured key unlocks both; vera create --from makes a new key."

  if [ "${DEBUG_LEVEL:-0}" -eq 2 ]; then
    echo "Dry run: nothing was changed."
    exit 0
  fi

  # Failure path: remove the temp copy at the destination, never touch the
  # source. A pull whose file is already placed keeps it (and its marker).
  CLONE_TMP_LOCAL=""
  CLONE_TMP_REMOTE=false
  clone_fail() {
    trap - INT TERM HUP
    [ -n "${1:-}" ] && error_msg "$1"
    if [ -n "$CLONE_TMP_LOCAL" ] && [ -e "$CLONE_TMP_LOCAL" ]; then
      rm -f "$CLONE_TMP_LOCAL"
    fi
    if [ "$CLONE_TMP_REMOTE" = true ]; then
      if ! clone_remote_sh "$CLONE_HOST" "rm -f \"\$HOME/volume\"/$(shell_quote "$PART")" >/dev/null 2>&1; then
        error_msg "Could not remove the partial copy on $CLONE_HOST; remove ~/volume/$PART there."
      fi
    fi
    error_msg "The source was not changed."
    exit 1
  }
  trap 'echo; clone_fail "Interrupted."' INT TERM HUP

  if [ "$CLONE_DIR" = push ]; then
    clone_remote_sh "$CLONE_HOST" 'mkdir -p "$HOME/volume"' || clone_fail "Could not create ~/volume on $CLONE_HOST."
    CLONE_TMP_REMOTE=true
    info_msg "Copying '$SRC_FILE' to $CLONE_HOST..."
    clone_rsync "$VOLUME_PATH/$SRC_FILE" "$CLONE_HOST:volume/$PART" || clone_fail "The copy to $CLONE_HOST did not finish."
    info_msg "Verifying the copy (sha256 on both ends)..."
    _a=$(clone_sha256_local "$VOLUME_PATH/$SRC_FILE")
    _b=$(clone_sha256_remote "$CLONE_HOST" "$PART")
    if [ -z "$_a" ] || [ "$_a" != "$_b" ]; then
      clone_fail "The copy on $CLONE_HOST does not match the source (sha256 '$_a' here, '$_b' there)."
    fi
    _place="v=\"\$HOME/volume\"; : > \"\$v\"/$(shell_quote "$MARKER_NAME") && mv \"\$v\"/$(shell_quote "$PART") \"\$v\"/$(shell_quote "$SRC_FILE")"
    clone_remote_sh "$CLONE_HOST" "$_place" || clone_fail "Could not put the copy in place on $CLONE_HOST."
    CLONE_TMP_REMOTE=false
    trap - INT TERM HUP
    info_msg "Copied '$CLONE_NAME' to $CLONE_HOST:~/volume/$SRC_FILE, marked as a clone."
    info_msg "Next: run 'vera mount' on $CLONE_HOST (it resets the copied pair state), then from here: vera sync -r $CLONE_HOST"
    info_msg "The copy shares this container's master key and password."
    exit 0
  fi

  # Pull.
  if [ ! -d "$VOLUME_PATH" ]; then
    run_cmd_with_optional_sudo false mkdir -p "$VOLUME_PATH" || clone_fail "Could not create '$VOLUME_PATH'."
  fi
  CLONE_TMP_LOCAL="$VOLUME_PATH/$PART"
  info_msg "Copying '$SRC_FILE' from $CLONE_HOST..."
  clone_rsync "$CLONE_HOST:volume/$SRC_FILE" "$CLONE_TMP_LOCAL" || clone_fail "The copy from $CLONE_HOST did not finish."
  info_msg "Verifying the copy (sha256 on both ends)..."
  _a=$(clone_sha256_remote "$CLONE_HOST" "$SRC_FILE")
  _b=$(clone_sha256_local "$CLONE_TMP_LOCAL")
  if [ -z "$_a" ] || [ "$_a" != "$_b" ]; then
    clone_fail "The copy does not match the source on $CLONE_HOST (sha256 '$_a' there, '$_b' here)."
  fi
  CONTAINER_PATH="$VOLUME_PATH/$SRC_FILE"
  : > "$VOLUME_PATH/$MARKER_NAME" || clone_fail "Could not write the clone marker '$VOLUME_PATH/$MARKER_NAME'."
  mv "$CLONE_TMP_LOCAL" "$CONTAINER_PATH" || clone_fail "Could not put the copy in place at '$CONTAINER_PATH'."
  CLONE_TMP_LOCAL=""
  trap - INT TERM HUP

  # From here the verified file stays, marked: whatever fails, the next
  # vera mount resets the pair state.
  clone_unfinished() {
    error_msg "$1"
    error_msg "The verified copy is at '$CONTAINER_PATH', marked as a clone: run 'vera mount' to mount it, reset its pair state and link it."
    exit 1
  }
  _stdin=()
  _pw=""
  if [ "$USE_STDIN" = true ] || [ -n "${VERA_PASSWORD:-}" ]; then
    _pw="$(read_noninteractive_password "$USE_STDIN")"
    _stdin=(--stdin --non-interactive)
  fi
  [ -d "$MOUNT_PATH" ] || run_cmd_with_optional_sudo false mkdir -p "$MOUNT_PATH"
  run_cmd_with_optional_sudo false mkdir -p "$MOUNT_POINT"
  info_msg "Mounting '$CLONE_NAME' at '$MOUNT_POINT' (the source's password)..."
  if [ -n "$_pw" ]; then
    printf '%s\n' "$_pw" | run_cmd_with_optional_sudo true \
      veracrypt --text ${_stdin+"${_stdin[@]}"} --mount "$CONTAINER_PATH" "$MOUNT_POINT" --pim=0 --keyfiles=
  else
    run_cmd_with_optional_sudo true \
      veracrypt --text --mount "$CONTAINER_PATH" "$MOUNT_POINT" --pim=0 --keyfiles=
  fi || clone_unfinished "veracrypt could not mount '$CONTAINER_PATH'."
  [ -d "$TOP_DIR" ] || clone_unfinished "'$TOP_DIR' is missing: the source is not a container vera created."
  clone_marker_reset "$VOLUME_PATH" "$CLONE_NAME" "$MOUNT_POINT" ||
    clone_unfinished "Could not empty '$MOUNT_POINT/.unison'."
  [ "$(home_link_state "$BASE_DIR" "$CLONE_NAME")" = free ] ||
    clone_unfinished "'$BASE_DIR/$CLONE_NAME' appeared during the copy; the clone is mounted but not linked."
  info_msg "Creating symbolic link: $BASE_DIR/$CLONE_NAME -> $TOP_DIR"
  run_cmd_with_optional_sudo false ln -s "$TOP_DIR" "$BASE_DIR/$CLONE_NAME" ||
    clone_unfinished "Could not create the link '$BASE_DIR/$CLONE_NAME'."
  info_msg "Cloned '$CLONE_NAME' from $CLONE_HOST: mounted at '$MOUNT_POINT', linked at '$BASE_DIR/$CLONE_NAME'."
  info_msg "Its pair state was reset: the first vera sync with $CLONE_HOST starts fresh."
  info_msg "The copy shares the source's master key and password; vera create --from makes a new key."
  exit 0
elif [ "$ON_GIVEN" = true ]; then
  [ "$FROM_GIVEN" = true ] && refuse_not_yet "--from <path> --on <target>"
  clone_refuse "--on <host>: needs --clone <name>."
fi

if [ "$FROM_GIVEN" = true ]; then
  # host:name, unless a local path of that spelling exists.
  if [ ! -e "$FROM_SRC" ] && [[ "$FROM_SRC" == ?*:* ]] && [[ "${FROM_SRC%%:*}" != */* ]]; then
    refuse_not_yet "--from <host>:<name>"
  fi
  if [ ! -d "$FROM_SRC" ] || [ ! -r "$FROM_SRC" ] || [ ! -x "$FROM_SRC" ]; then
    error_msg "--from: '$FROM_SRC' is not a readable directory."
    exit 1
  fi
  SRC_P=$(cd "$FROM_SRC" && pwd -P) || exit 1

  # The tree must not hold vera's own container files or mount points.
  for _d in "$VOLUME_PATH" "$MOUNT_PATH"; do
    [ -d "$_d" ] || continue
    _dp=$(cd "$_d" && pwd -P) || continue
    case "$_dp/" in
      "$SRC_P/"*)
        error_msg "--from: '$FROM_SRC' contains '$_d'; a container cannot hold vera's own containers or mount points."
        exit 1 ;;
    esac
  done

  # Name: the tree's last component unless given.
  if [ -z "$CONTAINER_NAME" ]; then
    _n="$FROM_SRC"
    while [ "${_n%/}" != "$_n" ] && [ "$_n" != "/" ]; do _n="${_n%/}"; done
    CONTAINER_NAME=$(basename "$_n")
    case "$CONTAINER_NAME" in
      .|..|/) CONTAINER_NAME=$(basename "$SRC_P") ;;
    esac
  fi
  case "$CONTAINER_NAME" in
    ''|/|-*|*/*|*[[:space:]]*|*.*)
      error_msg "'$CONTAINER_NAME' cannot be a container name: it must not be empty, start with '-', or contain '/', '.' or whitespace. Give a name after the options."
      exit 1 ;;
  esac
  if is_vault_name "$CONTAINER_NAME"; then
    error_msg "'$CONTAINER_NAME' is reserved for the state vault."
    exit 1
  fi
  for _f in "$VOLUME_PATH"/*; do
    [ -e "$_f" ] || continue
    _b=$(basename "$_f")
    if [ "${_b%.*}" = "$CONTAINER_NAME" ]; then
      error_msg "A container named '$CONTAINER_NAME' already exists: '$_f'."
      exit 1
    fi
  done
  if [ -d "$MOUNT_PATH/$CONTAINER_NAME" ] && [ -n "$(ls -A "$MOUNT_PATH/$CONTAINER_NAME" 2>/dev/null)" ]; then
    error_msg "'$MOUNT_PATH/$CONTAINER_NAME' exists and is not empty."
    exit 1
  fi

  # ~/<name> is where the link goes.
  LINK_PATH="$BASE_DIR/$CONTAINER_NAME"
  ASIDE_PATH="$LINK_PATH.pre-vera"
  LINK_IS_SRC=false
  if [ -d "$LINK_PATH" ] && [ ! -L "$LINK_PATH" ] && [ "$(cd "$LINK_PATH" && pwd -P)" = "$SRC_P" ]; then
    LINK_IS_SRC=true
  fi
  if [ "$REPLACE" = true ]; then
    if [ "$LINK_IS_SRC" = false ]; then
      error_msg "--replace applies only when the tree is '$LINK_PATH' itself (a plain directory)."
      exit 1
    fi
    if [ -e "$ASIDE_PATH" ] || [ -L "$ASIDE_PATH" ]; then
      error_msg "--replace would rename the tree to '$ASIDE_PATH', which already exists."
      exit 1
    fi
  elif [ -e "$LINK_PATH" ] || [ -L "$LINK_PATH" ]; then
    if [ "$LINK_IS_SRC" = true ]; then
      error_msg "'$LINK_PATH' is the tree itself, so the container's link has nowhere to go. Add --replace to rename the tree to '$ASIDE_PATH' once the copy is verified, or give another container name."
    else
      error_msg "'$LINK_PATH' is already in use; the container's link needs that name. Give another container name."
    fi
    exit 1
  fi

  # Entries a ditto copy cannot carry (it blocks forever on a FIFO).
  info_msg "Checking '$FROM_SRC' for entries a copy cannot carry..."
  _scan=$(vera_tree_prescan "$SRC_P")
  case $? in
    0) ;;
    1)
      error_msg "--from: '$FROM_SRC' holds entries the copy cannot carry; nothing was created. Remove or move them, then run again:"
      printf '%s\n' "$_scan" | sed 's/^/  /' >&2
      exit 1 ;;
    *) exit 1 ;;
  esac

  info_msg "Measuring '$FROM_SRC'..."
  _m=$(vera_tree_measure "$SRC_P") || exit 1
  read -r NEED DATA ENTRIES XATTR <<EOM
$_m
EOM
  RULE_MB=$(vera_size_for_need "$NEED")
  RULE_BYTES=$(( RULE_MB * 1048576 ))
  if [ -n "$SIZE" ]; then
    SIZE_BYTES=$(vera_size_bytes "$SIZE") || {
      error_msg "-s '$SIZE' is not a size (a whole number with an optional K, M, G or T)."
      exit 1
    }
    SIZE_NOTE="-s"
  else
    SIZE="${RULE_MB}M"
    SIZE_BYTES=$RULE_BYTES
    SIZE_NOTE="the larger of need x 1.25 and need + 64M"
  fi
  NEED_FREE=$(( SIZE_BYTES + VC_HEADER_BYTES ))
  FREE=$(free_bytes_at "$VOLUME_PATH")
  FREE=${FREE:-0}

  echo "Source:          $FROM_SRC"
  echo "Entries:         $ENTRIES"
  echo "Data:            $(fmt_mb "$DATA") (apparent size, 4K blocks, hard links once)"
  echo "Xattrs:          $(fmt_mb "$XATTR")"
  echo "Need:            $(fmt_mb "$NEED") ($NEED bytes)"
  echo "Container size:  $SIZE ($SIZE_NOTE)"
  if [ "$FREE" -ge "$NEED_FREE" ]; then
    echo "Free space:      $(fmt_mb "$FREE") at '$VOLUME_PATH', enough"
  else
    echo "Free space:      $(fmt_mb "$FREE") at '$VOLUME_PATH', NOT enough (needs $(fmt_mb "$NEED_FREE"))"
  fi

  if [ "$SIZE_BYTES" -lt "$RULE_BYTES" ]; then
    error_msg "-s $SIZE is smaller than this tree needs (${RULE_MB}M). Leave -s out, or give at least ${RULE_MB}M."
    exit 1
  fi
  if [ "$FREE" -lt "$NEED_FREE" ]; then
    error_msg "Not enough free space for a $SIZE container at '$VOLUME_PATH'; nothing was created."
    exit 1
  fi

  MOUNT_POINT="$MOUNT_PATH/$CONTAINER_NAME"
  TOP_DIR="$MOUNT_POINT/$CONTAINER_NAME"
  _verify="type, size, mode, flags, mtime, link targets, hard links, xattrs, ACLs"
  [ "$CHECKSUM" = true ] && _verify="$_verify, content"
  echo "Plan:"
  echo "  create   $VOLUME_PATH/$CONTAINER_NAME ($SIZE, HFS+)"
  echo "  mount    $MOUNT_POINT"
  echo "  copy     $FROM_SRC -> $TOP_DIR (ditto, complete)"
  echo "  verify   $_verify"
  if [ "$REPLACE" = true ]; then
    echo "  rename   $LINK_PATH -> $ASIDE_PATH"
  fi
  echo "  link     $LINK_PATH -> $TOP_DIR"
  echo "  leave the container mounted"

  if [ "${DEBUG_LEVEL:-0}" -eq 2 ]; then
    echo "Dry run: nothing was changed."
    exit 0
  fi
fi

if [ -z "$SIZE" ] || [ -z "$CONTAINER_NAME" ]; then
  usage >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Plain create prechecks: the container ends linked at ~/<name> (or is linked
# there by the next vera mount, with --unmount), so that name must be free
# before anything is created (docs/spec.md "The home link"). The vault keeps
# its own end state and is not checked here.
# ---------------------------------------------------------------------------
if [ "$FROM_GIVEN" = false ] && [ "$VAULT_MODE" = false ]; then
  # vera mount names a container's mount point, root and link after the file
  # name cut at its last dot, so a dotted name here would never be linked.
  case "$CONTAINER_NAME" in
    ''|/|-*|*/*|*[[:space:]]*|*.*)
      error_msg "'$CONTAINER_NAME' cannot be a container name: it must not be empty, start with '-', or contain '/', '.' or whitespace."
      exit 1 ;;
  esac
  for _f in "$VOLUME_PATH"/*; do
    [ -e "$_f" ] || continue
    _b=$(basename "$_f")
    if [ "${_b%.*}" = "$CONTAINER_NAME" ]; then
      error_msg "A container named '$CONTAINER_NAME' already exists: '$_f'. Nothing was created."
      exit 1
    fi
  done
  LINK_PATH="$BASE_DIR/$CONTAINER_NAME"
  case "$(home_link_state "$BASE_DIR" "$CONTAINER_NAME")" in
    free) ;;
    ours)
      error_msg "'$LINK_PATH' is a link left by a container named '$CONTAINER_NAME' that is no longer here; the new container's link needs that name. Nothing was created. Remove the leftover with: vera clean"
      exit 1 ;;
    foreign-link)
      error_msg "'$LINK_PATH' is a link to '$(readlink "$LINK_PATH")'; the new container's link needs that name. Nothing was created. Move it aside or give another container name."
      exit 1 ;;
    *)
      error_msg "'$LINK_PATH' already exists and is not a link; the new container's link needs that name. Nothing was created. Move it aside or give another container name."
      exit 1 ;;
  esac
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

CONTAINER_PATH="$VOLUME_PATH/$CONTAINER_NAME"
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

vc_create() {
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
}

vc_mount() {
  if [ "$NONINT_PW" = true ]; then
    printf '%s\n' "$VERA_PW" | run_cmd_with_optional_sudo true \
      veracrypt --text ${STDIN_FLAG+"${STDIN_FLAG[@]}"} --mount "$CONTAINER_PATH" "$MOUNT_POINT" --pim=0 --keyfiles=
  else
    run_cmd_with_optional_sudo true \
      veracrypt --text --mount "$CONTAINER_PATH" "$MOUNT_POINT" --pim=0 --keyfiles=
  fi
}

# ---------------------------------------------------------------------------
# Failure path of every create: dismount, leave the container file, name the
# remedy. With --from, the source tree is never touched before verification,
# and a --replace rename that cannot be completed is undone before this runs.
# ---------------------------------------------------------------------------
FROM_MOUNTED=false
create_fail() {
  trap - INT TERM HUP
  [ -n "${1:-}" ] && error_msg "$1"
  if [ "$FROM_MOUNTED" = true ]; then
    info_msg "Dismounting '$MOUNT_POINT'..."
    if ! run_cmd_with_optional_sudo true veracrypt --text --dismount "$MOUNT_POINT"; then
      warn_msg "Could not dismount '$MOUNT_POINT'; dismount it with: vera unmount"
    fi
  fi
  if [ -e "$CONTAINER_PATH" ]; then
    error_msg "The new container was left at '$CONTAINER_PATH', not linked. Remove it with: vera delete $CONTAINER_NAME"
  fi
  if [ "$FROM_GIVEN" = true ]; then
    error_msg "The source tree '$FROM_SRC' was not changed."
  fi
  exit 1
}
from_fail() { create_fail "$@"; }

trap 'echo; create_fail "Interrupted."' INT TERM HUP

# 3. Create Veracrypt container and mount it at mount point
info_msg "Creating VeraCrypt container '$CONTAINER_NAME' (size: $SIZE)"
if ! vc_create; then
  create_fail "veracrypt could not create '$CONTAINER_PATH'."
fi

info_msg "Mounting container at '$MOUNT_POINT'..."
run_cmd_with_optional_sudo false mkdir -p "$MOUNT_POINT"
if vc_mount; then
  FROM_MOUNTED=true
else
  create_fail "veracrypt could not mount '$CONTAINER_PATH' at '$MOUNT_POINT'."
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

if [ "$FROM_GIVEN" = true ]; then
  # A source container's .unison is a sibling of its root and is not
  # carried, so the new container starts with no sync history.
  [ -d "$TOP_DIR" ] || from_fail "'$TOP_DIR' was not created."
  _in=$(free_bytes_at "$TOP_DIR")
  if [ "${_in:-0}" -lt "$NEED" ]; then
    from_fail "The new container has $(fmt_mb "${_in:-0}") free, less than the $(fmt_mb "$NEED") the tree needs."
  fi

  info_msg "Copying '$FROM_SRC' into '$TOP_DIR'..."
  vera_tree_fill "$SRC_P" "$TOP_DIR" || from_fail "The copy did not finish."

  info_msg "Verifying the copy..."
  _vargs=()
  [ "$CHECKSUM" = true ] && _vargs+=(--checksum)
  # The verify's work files hold the tree's names: keep them inside the
  # container, beside .unison and outside the root.
  _report=$(vera_tree_verify ${_vargs+"${_vargs[@]}"} --work "$MOUNT_POINT" "$SRC_P" "$TOP_DIR")
  _vrc=$?
  if [ "$_vrc" -eq 1 ]; then
    error_msg "The copy does not match '$FROM_SRC':"
    printf '%s\n' "$_report" | awk -F'\t' '$1 != "not-carried"' | head -50 | sed 's/^/  /' >&2
    from_fail ""
  elif [ "$_vrc" -ne 0 ]; then
    from_fail "The copy could not be verified."
  fi
  _nc=$(printf '%s\n' "$_report" | awk -F'\t' '$1 == "not-carried"')
  if [ -n "$_nc" ]; then
    warn_msg "Not carried by the copy (the container's filesystem cannot hold them):"
    printf '%s\n' "$_nc" | sed 's/^not-carried	/  /' >&2
  fi

  if [ "$REPLACE" = true ]; then
    info_msg "Renaming '$LINK_PATH' to '$ASIDE_PATH'..."
    run_cmd_with_optional_sudo false mv "$LINK_PATH" "$ASIDE_PATH" ||
      from_fail "Could not rename '$LINK_PATH'."
  fi
fi

# 5. End state. The vault, and a plain create given --unmount, end dismounted;
# every other create ends mounted and linked at ~/<name>.
if [ "$VAULT_MODE" = true ] || [ "$UNMOUNT_AT_END" = true ]; then
  trap - INT TERM HUP
  info_msg "Unmounting container..."
  # The container is complete by now: a failed dismount leaves it valid but
  # still mounted, so say that and exit non-zero rather than claim success.
  if ! run_cmd_with_optional_sudo true veracrypt --text --dismount "$MOUNT_POINT"; then
    error_msg "Container '$CONTAINER_NAME' was created at '$CONTAINER_PATH', but the dismount failed: it is still mounted at '$MOUNT_POINT'. The container file is fine; dismount it with: vera unmount"
    exit 1
  fi
  # A dry run printed every step and ran none: it must not claim success.
  if [ "${DEBUG_LEVEL:-0}" -eq 2 ]; then
    echo "Dry run: nothing was changed."
    exit 0
  fi
  info_msg "Container '$CONTAINER_NAME' created and unmounted successfully."
  exit 0
fi

if [ "${DEBUG_LEVEL:-0}" -lt 2 ] && [ ! -d "$TOP_DIR" ]; then
  create_fail "'$TOP_DIR' was not created."
fi
info_msg "Creating symbolic link: $LINK_PATH -> $TOP_DIR"
if ! run_cmd_with_optional_sudo false ln -s "$TOP_DIR" "$LINK_PATH"; then
  if [ "$REPLACE" = true ]; then
    mv "$ASIDE_PATH" "$LINK_PATH" || {
      error_msg "Could not rename '$ASIDE_PATH' back to '$LINK_PATH'; the tree is at '$ASIDE_PATH'."
    }
  fi
  create_fail "Could not create the link '$LINK_PATH'."
fi
trap - INT TERM HUP

if [ "${DEBUG_LEVEL:-0}" -eq 2 ]; then
  echo "Dry run: nothing was changed."
  exit 0
fi

if [ "$FROM_GIVEN" = true ]; then
  info_msg "Container '$CONTAINER_NAME' created from '$FROM_SRC': mounted at '$MOUNT_POINT', linked at '$LINK_PATH'."
  if [ "$REPLACE" = true ]; then
    info_msg "The original tree is at '$ASIDE_PATH'; remove it yourself once you are satisfied."
  fi
  info_msg "The container starts with no sync history: any pairing the tree had does not carry over."
  exit 0
fi

info_msg "Container '$CONTAINER_NAME' created: mounted at '$MOUNT_POINT', linked at '$LINK_PATH'."
info_msg "To copy the container file elsewhere, dismount it first with: vera unmount"
