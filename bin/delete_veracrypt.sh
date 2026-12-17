#!/usr/bin/env bash
#
# delete_veracrypt.sh
#
# Purpose:
#   `vera delete <name>...`: retire local VeraCrypt containers.
#   Destroys user data (the container file), so every name is validated
#   before anything changes and the operator types every name to confirm.
#   Local host only: acts on $HOME/volume, $HOME/mount and $HOME/<name>;
#   never touches a peer or an SSD.
#
#   Per name, in the order given:
#     1. dismount if mounted (targeted sudo); a failed dismount skips the
#        name with nothing of it removed;
#     2. remove the container file, $HOME/mount/<name>, and $HOME/<name>
#        only when it is a symlink into that mount point;
#     3. remove the name's archives from the state vault (vera_orphans,
#        via delete_vault_archives);
#     4. report, without touching it, what the other side of each pairing
#        still holds, from the container's own archive headers (read before
#        the dismount, while the state dir is reachable).
#
#   The state vault (vera-state) is accepted and always processed
#   last, even when an earlier name failed. Its listing warns that every
#   plain (-d) side's state on this node goes with it; step 3 does not apply
#   (its whole state dir is inside the container); step 4 lists the plain
#   pairs whose state goes. Other mounted containers stay mounted.
#
#   See docs/spec.md "Retiring a container: `vera delete` and orphan
#   tidy-up".
#

usage() {
  cat <<EOF
Usage: ${VERA_PROG:-$0} [--debug|--dry-run] [-h] <name> [<name>...]
       ${VERA_PROG:-$0} -i [--debug|--dry-run] [<name>...]
  Retire local VeraCrypt containers: dismount each (if mounted), delete its
  container file from \$HOME/volume/, its mount directory \$HOME/mount/<name>,
  and \$HOME/<name> when that is the mount symlink. Reports what the other
  side of each pairing still holds; never touches a peer or an SSD.

  Every name is checked before anything changes. You are then shown one
  listing and must type every name being deleted (any order) to confirm;
  anything else aborts with nothing changed. There is no flag that skips
  this confirmation.

  -i         Interactive: offer each container one at a time, with its own
             listing and a prompt to type its name; Enter or anything else
             skips it (a skip is not a failure). With no names, every
             container in \$HOME/volume/ is offered except the state vault
             (vera-state), which is offered only when named.
  --debug    Print each command, then run it
  --dry-run  List and print each command; change nothing, no prompt
  -h         Show this help and exit

  Naming the state vault (vera-state) retires every plain (-d) side's
  unison state on this machine at once: those pairs start fresh, and
  'vera sync' refuses plain sides here until 'vera create --vault' is run
  again. Container state is unaffected. vera-state is always deleted last,
  even if an earlier name failed.

Examples:
  ${VERA_PROG:-$0} --dry-run oldproj   # show what would be deleted
  ${VERA_PROG:-$0} oldproj scratch     # delete two containers, typed confirm
  ${VERA_PROG:-$0} -i                  # offer each container in turn
EOF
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

DEBUG_LEVEL=0
INTERACTIVE=false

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
while getopts "hiDE" opt; do
  case $opt in
    h) usage; exit 0 ;;
    i) INTERACTIVE=true ;;
    D|E) refuse_removed_debug_flag "$opt" ;;
    *) usage >&2; exit 1 ;;
  esac
done
shift $((OPTIND - 1))
refuse_late_options "the first container name" 0 "$@"

if [ $# -eq 0 ] && [ "$INTERACTIVE" = false ]; then
  error_msg "At least one container name is required; there is no implicit 'delete all'."
  usage >&2
  exit 1
fi

# The listing parse below reuses the positional parameters; keep the names.
ARGS=("$@")

# Base dir is an internal parameter (spec: local host only for now).
BASE_DIR="$HOME"
VOLUME_DIR="$BASE_DIR/volume"
MOUNT_DIR="$BASE_DIR/mount"
BASE_REAL=$(cd -P "$BASE_DIR" 2>/dev/null && pwd -P) || BASE_REAL="$BASE_DIR"

# `-i` with no names offers every container in $VOLUME_DIR, named as
# `vera mount` names them (one extension stripped). The state vault is
# offered only when named explicitly, never by this walk.
if [ "$INTERACTIVE" = true ] && [ "${#ARGS[@]}" -eq 0 ]; then
  ARGS=()
  for _f in "$VOLUME_DIR"/*; do
    [ -f "$_f" ] || continue
    _b=$(basename "$_f")
    is_vault_name "${_b%.*}" && continue
    ARGS+=("${_b%.*}")
  done
  if [ "${#ARGS[@]}" -eq 0 ]; then
    info_msg "No containers in '$VOLUME_DIR/' to offer (the state vault is offered only when named)."
    exit 0
  fi
fi

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Print the container file(s) for <name> in $VOLUME_DIR, one per line: the
# file named exactly <name>, or <name>.<ext> (vera mount strips one
# extension to get the name).
container_files_for() {
  local name="$1" f
  [ -f "$VOLUME_DIR/$name" ] && printf '%s\n' "$VOLUME_DIR/$name"
  for f in "$VOLUME_DIR/$name".*; do
    [ -f "$f" ] || continue
    # One extension only: foo.bar.hc is container 'foo.bar', not 'foo'.
    case "${f#"$VOLUME_DIR/$name".}" in *.*) continue ;; esac
    printf '%s\n' "$f"
  done
}

# The local veracrypt listing, parsed once: parallel arrays of volume file
# and mount point (first and last path fields of each listing line).
VC_FILES=()
VC_MPS=()
while IFS= read -r _line; do
  # shellcheck disable=SC2086
  set -- $_line
  [ $# -ge 4 ] || continue
  VC_FILES+=("$2")
  VC_MPS+=("${!#}")
done < <(veracrypt --text --list 2>/dev/null)
set --

# Print the mount point of <name>'s container if it is mounted: the listing
# line whose volume file is <file>, or whose mount point is
# $MOUNT_DIR/<name>. Empty when not mounted.
mounted_at() {
  local name="$1" file="$2" i
  i=0
  while [ "$i" -lt "${#VC_MPS[@]}" ]; do
    if [ "${VC_FILES[$i]}" = "$file" ] \
       || [ "${VC_MPS[$i]}" = "$MOUNT_DIR/$name" ] \
       || [ "${VC_MPS[$i]}" = "$BASE_REAL/mount/$name" ]; then
      printf '%s\n' "${VC_MPS[$i]}"
      return 0
    fi
    i=$((i + 1))
  done
  return 0
}

# True when $BASE_DIR/<name> is a symlink whose target is <mountdir>/<name>
# (textually, so it still holds after the dismount has left it dangling).
symlink_into_mount_dir() {
  local name="$1" link="$BASE_DIR/$1" t
  [ -L "$link" ] || return 1
  t=$(readlink "$link") || return 1
  t=$(norm_link_target "$BASE_DIR" "$t")
  case "$t" in
    "$MOUNT_DIR/$name/$name"|"$BASE_REAL/mount/$name/$name") return 0 ;;
  esac
  return 1
}

# Peer report lines for <name>, from the ar* headers in the container's
# state dir (<mountpoint>/.unison). Only an archive whose OWN root is this
# container's root drives a line; it names the other root of its pair. A
# sync whose two roots are both on this machine (container <-> SSD,
# container <-> local plain dir) is one unison process with one state dir,
# so the other replica's archive lands here too: that archive is
# never a peer source, and when it is present the other side's state goes
# with this container. Otherwise a peer root shaped .../<name>/<name> is a
# container peer (its archive sits in that container's state dir); anything
# else is a plain peer (its archive sits in that node's state vault).
#
# "Own root" is decided by path equality with the canonical form of
# <mountpoint>/<name>: unison realpaths a root before writing the header
# (e.g. /private/var/... for /var/...), so `cd -P && pwd -P` reproduces it
# exactly; the textual <mountpoint>/<name> is accepted as well. A shape test
# (.../mount/<name>/<name>) was rejected: an SSD side that is itself a
# container mount has the same shape and would be taken for this container.
# The host is not compared (the header's host name is unison's, not ours);
# a path under this machine's own mount point cannot belong to another host
# in an archive stored inside that mount.
# Read-only. Args: name mountpoint (empty: not mounted).
peer_report() {
  local name="$1" mp="$2" dir f hdr rh rp h1 p1 h2 p2 oh op kind n=0
  local own own_real i j sib
  local a_rh=() a_rp=() a_oh=() a_op=()
  if [ -z "$mp" ]; then
    echo "    peers: not read (container not mounted; its state is inside it)"
    return 0
  fi
  own="$mp/$name"
  own_real=$(cd -P "$own" 2>/dev/null && pwd -P) || own_real="$own"
  dir="$mp/.unison"
  for f in "$dir"/ar*; do
    [ -f "$f" ] || continue
    hdr=$(archive_header_roots "$f") || continue
    {
      IFS= read -r rh; IFS= read -r rp
      IFS= read -r h1; IFS= read -r p1
      IFS= read -r h2; IFS= read -r p2
    } <<< "$hdr"
    if [ "$h1" = "$rh" ] && [ "$p1" = "$rp" ]; then
      oh="$h2"; op="$p2"
    else
      oh="$h1"; op="$p1"
    fi
    a_rh+=("$rh"); a_rp+=("$rp"); a_oh+=("$oh"); a_op+=("$op")
  done
  i=0
  while [ "$i" -lt "${#a_rp[@]}" ]; do
    rp="${a_rp[$i]}"; oh="${a_oh[$i]}"; op="${a_op[$i]}"
    if [ "$rp" != "$own_real" ] && [ "$rp" != "$own" ]; then
      i=$((i + 1)); continue
    fi
    sib=false
    j=0
    while [ "$j" -lt "${#a_rp[@]}" ]; do
      if [ "$j" -ne "$i" ] && [ "${a_rh[$j]}" = "$oh" ] && [ "${a_rp[$j]}" = "$op" ]; then
        sib=true; break
      fi
      j=$((j + 1))
    done
    if [ "$sib" = true ]; then
      echo "    peer //${oh}/${op}: its state was in this container too; removed with it"
    else
      if [ "$(basename "$op")" = "$name" ] \
         && [ "$(basename "$(dirname "$op")")" = "$name" ]; then
        kind="container peer: its archive is in that container's state dir"
      else
        kind="plain peer: its archive is in that node's state vault"
      fi
      echo "    peer still holds: //${oh}/${op}  ($kind)"
    fi
    n=$((n + 1))
    i=$((i + 1))
  done
  [ "$n" -eq 0 ] && echo "    peers: none (no archive of this container's own in its state dir)"
  return 0
}

# Step 4 for the vault itself: its state dir holds the state of
# every plain side on this node, so list each pair whose state goes, from
# the ar* headers (own root <-> other root). Read-only. Args: mountpoint.
vault_pairs_report() {
  local mp="$1" f hdr rh rp h1 p1 h2 p2 oh op n=0
  if [ -z "$mp" ]; then
    echo "    plain pairs: not read (vault not mounted; its state is inside it)"
    return 0
  fi
  for f in "$mp/.unison"/ar*; do
    [ -f "$f" ] || continue
    hdr=$(archive_header_roots "$f") || continue
    {
      IFS= read -r rh; IFS= read -r rp
      IFS= read -r h1; IFS= read -r p1
      IFS= read -r h2; IFS= read -r p2
    } <<< "$hdr"
    if [ "$h1" = "$rh" ] && [ "$p1" = "$rp" ]; then
      oh="$h2"; op="$p2"
    else
      oh="$h1"; op="$p1"
    fi
    echo "    plain pair reset: ${rp} <-> //${oh}/${op}  (peer keeps its side)"
    n=$((n + 1))
  done
  [ "$n" -eq 0 ] && echo "    plain pairs: none (no archives in the vault's state dir)"
  return 0
}

# Step 3: remove <name>'s archives from the mounted state vault.
# Runs after step 2, when the container's root is gone, so the shared
# orphan routine (vera_orphans, lib/common.sh) finds exactly the archives
# whose root was this container: no separate matching rule here. Each ar*
# takes its fp*/sc* (same hash) with it. A root that may return is
# reported, never deleted. Vault not mounted: report that `vera clean`
# finishes it later. A dry run removed nothing in step 2, so the routine
# cannot see these archives yet; say so instead of guessing.
delete_vault_archives() {
  local name="$1"
  local class oname path root peer note dir hash f n=0
  if [ "$DEBUG_LEVEL" -ge 2 ]; then
    echo "    vault archives for '$name': found once the container file is gone; not listed in a dry run"
    return 0
  fi
  while IFS="$(printf '\t')" read -r class oname path root peer note; do
    case "$class" in
      vault-not-mounted)
        if [ "$VAULT_IN_RUN" = true ]; then
          echo "    vault archives for '$name': state vault not mounted; they go with it when it is deleted last in this run"
        else
          echo "    vault archives for '$name': state vault not mounted; left for 'vera clean' once it is mounted"
        fi
        n=$((n + 1)) ;;
      vault-archive-gone-container|vault-archive-gone-plain)
        [ "$oname" = "$name" ] || continue
        dir=$(dirname "$path")
        hash=$(basename "$path"); hash="${hash#ar}"
        for f in "$dir/ar$hash" "$dir/fp$hash" "$dir/sc$hash"; do
          [ -e "$f" ] || continue
          run_cmd_with_optional_sudo false rm -f "$f" \
            || warn_msg "Could not remove vault file '$f'; 'vera clean' will list it."
        done
        echo "    vault archive removed: ar$hash  (root $root, peer $peer)"
        n=$((n + 1)) ;;
      root-may-return)
        [ "$oname" = "$name" ] || continue
        echo "    vault archive kept: $(basename "$path")  (root $root may return: $note)"
        n=$((n + 1)) ;;
    esac
  done < <(vera_orphans "$BASE_DIR" "$name")
  [ "$n" -eq 0 ] && echo "    vault archives for '$name': none"
  return 0
}

# ---------------------------------------------------------------------------
# Validate every name before anything changes
# ---------------------------------------------------------------------------

NAMES=()
FILES=()
MPS=()
BAD=0
# The state vault, when named, is held back here and appended after the
# loop: it is always processed last (spec "Order and outcome").
VAULT_IN_RUN=false
VAULT_FILE=""
VAULT_MP=""
for name in "${ARGS[@]}"; do
  case "$name" in
    ""|-*|*/*|.|..)
      error_msg "'$name' is not a container name."
      BAD=1; continue ;;
  esac
  dup=false
  for n in ${NAMES+"${NAMES[@]}"}; do
    [ "$n" = "$name" ] && { dup=true; break; }
  done
  [ "$dup" = true ] && continue
  if is_vault_name "$name" && [ "$VAULT_IN_RUN" = true ]; then
    continue
  fi
  files=$(container_files_for "$name")
  if [ -z "$files" ]; then
    error_msg "No container file for '$name' in '$VOLUME_DIR/'."
    BAD=1; continue
  fi
  if [ "$(printf '%s\n' "$files" | wc -l | tr -d ' ')" -gt 1 ]; then
    error_msg "More than one container file for '$name' in '$VOLUME_DIR/':"
    printf '%s\n' "$files" | sed 's/^/  /' >&2
    BAD=1; continue
  fi
  if is_vault_name "$name"; then
    VAULT_IN_RUN=true
    VAULT_FILE="$files"
    VAULT_MP="$(mounted_at "$name" "$files")"
    continue
  fi
  NAMES+=("$name")
  FILES+=("$files")
  MPS+=("$(mounted_at "$name" "$files")")
done
if [ "$VAULT_IN_RUN" = true ]; then
  NAMES+=("$VAULT_NAME")
  FILES+=("$VAULT_FILE")
  MPS+=("$VAULT_MP")
fi

if [ "$BAD" -ne 0 ]; then
  error_msg "Nothing was changed."
  exit 1
fi

# ---------------------------------------------------------------------------
# One combined listing
# ---------------------------------------------------------------------------

# Print the listing entry for NAMES[<i>] (shared by the combined
# listing and the per-name -i prompt).
list_entry() {
  local i="$1" name file mp
  name="${NAMES[$i]}"; file="${FILES[$i]}"; mp="${MPS[$i]}"
  echo
  echo "  $name"
  if [ -n "$mp" ]; then
    echo "    mounted at:      $mp (dismounted first)"
  else
    echo "    mounted:         no"
  fi
  echo "    container file:  $file"
  if [ -d "$MOUNT_DIR/$name" ] || [ -n "$mp" ]; then
    echo "    mount directory: $MOUNT_DIR/$name"
  fi
  if symlink_into_mount_dir "$name"; then
    echo "    symlink:         $BASE_DIR/$name"
  elif [ -e "$BASE_DIR/$name" ] || [ -L "$BASE_DIR/$name" ]; then
    echo "    left alone:      $BASE_DIR/$name (not the mount symlink)"
  fi
  if is_vault_name "$name"; then
    echo "    THIS IS THE STATE VAULT. Deleting it (last in this run):"
    echo "    - every plain (-d) side's unison state on this machine goes with it;"
    echo "      each of those pairs starts fresh on its next sync"
    echo "    - the vault's kept/ area (from 'vera clean --keep') goes with it"
    echo "    - afterward this machine has no state vault: 'vera sync' refuses"
    echo "      plain sides here until 'vera create --vault' is run again"
    echo "    - container state is unaffected (it lives inside each container)"
    vault_pairs_report "$mp"
  else
    peer_report "$name" "$mp"
  fi
}

if [ "$INTERACTIVE" = false ]; then
  echo "vera delete will permanently delete, on this machine:"
  i=0
  while [ "$i" -lt "${#NAMES[@]}" ]; do
    list_entry "$i"
    i=$((i + 1))
  done
  echo
fi

# ---------------------------------------------------------------------------
# Typed confirmation (skipped only by --dry-run, which changes nothing)
# ---------------------------------------------------------------------------

if [ "$INTERACTIVE" = true ] && [ "$DEBUG_LEVEL" -lt 2 ]; then
  : # Confirmed one name at a time in the loop below.
elif [ "$DEBUG_LEVEL" -lt 2 ]; then
  ans=()
  # read -a splits on whitespace without globbing what was typed.
  read -r -a ans -p "Type every name above to delete it (${#NAMES[@]} name(s), any order): " || true
  typed=$(printf '%s\n' ${ans+"${ans[@]}"} | sort -u)
  want=$(printf '%s\n' "${NAMES[@]}" | sort -u)
  if [ "${#ans[@]}" -eq 0 ] || [ "$typed" != "$want" ]; then
    echo "Aborted: the names typed do not match. Nothing was changed."
    exit 1
  fi
else
  echo "Dry run: printing the commands vera delete would run."
fi

# ---------------------------------------------------------------------------
# Per-name deletion, in the order given
# ---------------------------------------------------------------------------

RESULTS=()
ANY_FAILED=false
i=0
while [ "$i" -lt "${#NAMES[@]}" ]; do
  name="${NAMES[$i]}"; file="${FILES[$i]}"; mp="${MPS[$i]}"

  # -i offers each name with its own listing and typed-name prompt.
  # Anything but the exact name skips it; a skip is not a failure.
  if [ "$INTERACTIVE" = true ]; then
    echo
    echo "vera delete will permanently delete, on this machine:"
    list_entry "$i"
    echo
    if [ "$DEBUG_LEVEL" -lt 2 ]; then
      reply=""
      read -r -p "Type '$name' to delete it (Enter skips): " reply || true
      if [ "$reply" != "$name" ]; then
        info_msg "Skipping '$name'."
        RESULTS+=("$name: skipped")
        i=$((i + 1))
        continue
      fi
    fi
  fi
  i=$((i + 1))
  echo
  info_msg "Deleting '$name'..."

  # Decide the symlink before anything moves.
  link_ok=false
  symlink_into_mount_dir "$name" && link_ok=true

  # 1. Dismount. A failure skips the name with nothing of it removed.
  if [ -n "$mp" ]; then
    if ! run_cmd_with_optional_sudo true veracrypt --text --dismount "$mp"; then
      error_msg "Failed to dismount '$mp' (files held open?); '$name' skipped, nothing of it removed."
      RESULTS+=("$name: failed (dismount refused; nothing removed)")
      ANY_FAILED=true
      continue
    fi
  fi

  # 2. Container file, mount dir, symlink.
  failed=""
  run_cmd_with_optional_sudo false rm -f "$file" || failed="container file"
  # A clone not yet mounted here still has its marker; it goes with the file.
  if [ -z "$failed" ] && [ -f "$(clone_marker_path "$VOLUME_DIR" "$name")" ]; then
    run_cmd_with_optional_sudo false rm -f "$(clone_marker_path "$VOLUME_DIR" "$name")" || failed="clone marker"
  fi
  if [ -z "$failed" ] && [ -d "$MOUNT_DIR/$name" ] && [ ! -L "$MOUNT_DIR/$name" ]; then
    # rmdir, never rm -r: after the dismount the mount point is empty; if it
    # is not, whatever is there is not the container's and is left.
    if ! run_cmd_with_optional_sudo false rmdir "$MOUNT_DIR/$name"; then
      warn_msg "'$MOUNT_DIR/$name' is not empty; left in place."
    fi
  fi
  if [ -z "$failed" ]; then
    if [ "$link_ok" = true ]; then
      run_cmd_with_optional_sudo false rm -f "$BASE_DIR/$name" || failed="symlink"
    elif [ -e "$BASE_DIR/$name" ] || [ -L "$BASE_DIR/$name" ]; then
      warn_msg "'$BASE_DIR/$name' is not the mount symlink of '$name'; left in place."
    fi
  fi

  # 3. Vault archives. Not for the vault itself: its whole state dir was
  # inside the container just removed.
  if [ -z "$failed" ]; then
    if is_vault_name "$name"; then
      echo "    state vault: its state dir went with the container; this machine has no vault now"
    else
      delete_vault_archives "$name"
    fi
  fi

  if [ -n "$failed" ]; then
    error_msg "Could not remove the $failed of '$name'."
    RESULTS+=("$name: failed (could not remove the $failed)")
    ANY_FAILED=true
  elif [ "$DEBUG_LEVEL" -ge 2 ]; then
    RESULTS+=("$name: would be deleted (dry run)")
  else
    RESULTS+=("$name: deleted")
  fi
done

echo
echo "Summary:"
for r in "${RESULTS[@]}"; do
  echo "  $r"
done
[ "$DEBUG_LEVEL" -ge 2 ] && echo "Dry run: nothing was changed."

[ "$ANY_FAILED" = true ] && exit 1
exit 0
