#!/usr/bin/env bash
#
# sync_volumes.sh
#
# Purpose:
# A comprehensive script to synchronize directories from the home directory
# to either:
#   1) A locally mounted SSD at /Volumes/<SSD_NAME>, or
#   2) A remote host (via Unison + SSH).
#
# Key Points:
#   - VeraCrypt-mounted containers are discovered via `veracrypt --text --list`.
#   - In local mode, we only keep mount points under /Volumes/<SSD_NAME>.
#     * For discovered containers, we expect a symbolic link at /Volumes/<SSD_NAME>/<container_name>.
#   - In remote mode, by default we only include containers whose *container_path* matches
#     ^/Users/|^/home/|^/Volumes/Macintosh\ HD/, unless `-a` is given (include all).
#   - Additional directories (-d) are always synced from ~/dir_name to SSD or remote:
#     * If local: create directory on /Volumes/<SSD_NAME> if missing.
#     * If remote: rely on Unison to create on the remote side if permissions allow.
#
# Features:
#   -D / -E debug levels (print+run or print+skip)
#   -S => slow check (-fastcheck false)
#   -q => quiet mode => only errors/warnings, plus '-silent' for Unison
#   -i => interactive => prompt before each sync (incompatible with -q)
#   -a => all containers (remote mode) => skip local path filter
#   -A => pass -addversionno to unison (renamed from -V in v2.0.0)
#   -d => additional directories
#
##############################################################################
#

usage() {
  echo "Usage: ${VERA_PROG:-$0} [-r <host>] [-a] [-d <dir>] [-D|-E] [-S] [-q] [-i] [-A] [-F <side>] [-X] [-h] [SSD_NAME]"
  echo "  -r <host>   Remote mode (e.g., user@server)"
  echo "  -a          All containers in remote mode (skip local path filter)."
  echo "  -d <dir>    Additional local directory to sync (repeatable)"
  echo "  -D          Debug level 1 (print+run)"
  echo "  -E          Debug level 2 (print+skip)"
  echo "  -S          Slow check (fastcheck false)"
  echo "  -q          Quiet mode (only errors/warnings, plus -silent in unison)"
  echo "  -i          Interactive mode (prompt before each sync)"
  echo "  -A          Add -addversionno to unison (use when remote unison version differs)"
  echo "  -F <side>   FORCE sync (DESTRUCTIVE: <side> overwrites the other side)."
  echo "              In -r mode <side> is 'local' or 'remote'."
  echo "              In SSD mode <side> is 'local' or 'ssd'."
  echo "              Passes -ignorearchives -force <winning_root> to unison."
  echo "              Prompts per volume; user must type the winning side keyword"
  echo "              to confirm. Incompatible with -q."
  echo "  -X          Skip remote-mount-detection check (use when remote does not run veracrypt)."
  echo "  -h          Show this help and exit"
  echo "  [SSD_NAME]  If local, name of SSD at /Volumes/<SSD_NAME>"
  echo "Examples:"
  echo "  ${VERA_PROG:-$0} mySSD              # sync mounted containers to /Volumes/mySSD"
  echo "  ${VERA_PROG:-$0} -r user@host       # sync mounted containers to a remote host"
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

# Avoids unison implicitly loading the user's default.prf.
#
# Takes the resolved unison directory, because under per-container state relocation the
# profile is per container: $UNISON fixes where vera-sync.prf is read from,
# not just where archives live.
ensure_unison_profile() {
  local profile_dir="$1"
  local profile_file="$profile_dir/vera-sync.prf"
  # seed the baseline ignore profile when missing OR empty. The `-s`
  # test treats an empty file as uninitialized so v1.0.1+ users -- who already
  # have an empty vera-sync.prf from the managed-profile landing -- still get
  # the baseline ignores once IGNORE_PATTERNS is gone. Any non-empty
  # pre-existing profile is left untouched (the user extension point).
  [[ ! -e "$profile_file" || ! -s "$profile_file" ]] || return 0

  # Per-container profiles: an in-container profile seeds from the global profile
  # when that is non-empty, otherwise from the baseline. The seed-once rule is kept
  # verbatim -- seeded once, preserved byte-for-byte thereafter -- and only
  # its SOURCE changes. That carries existing customizations into each
  # container for free (no hand copying, nothing stranded) and demotes
  # ~/.unison/vera-sync.prf to a seed template: editing it later does not
  # retro-apply, which is visible and honest rather than silently divergent.
  # A future guarded-section mechanism would make propagation real for those who want it.
  local seed_file
  seed_file="$(find_unison_dir)/vera-sync.prf"
  if [ "$profile_file" != "$seed_file" ] && [ -s "$seed_file" ]; then
    cp "$seed_file" "$profile_file"
    info_msg "Seeded '$profile_file' from '$seed_file' (seed template; edits there do not retro-apply)."
  else
    write_baseline_profile "$profile_file"
  fi
}

# True when this node's root for <name> is a mounted container.
#
# A discovered container (not `-d`) is the mount symlink by construction --
# it came from veracrypt's mounted list, and check_vc_symlink_local refuses
# it otherwise -- so the symlink test is enough, as before.
#
# A `-d` name needs more than a symlink: `-d foo` may be a user's own symlink
# into a plain tree (a cloud-storage folder, say), and treating that as a
# container would report it as needing a migration that `vera migrate-state`
# never performs, on every run. So a `-d` name counts as a container only
# when $HOME/<name> resolves to <mount_point>/<name> for a mount point in
# veracrypt's local list whose basename is <name> -- the layout `vera mount`
# creates, and the only one whose `$HOME/<name>/..` lands inside the
# container. That is also the root shape `vera migrate-state` acts on.
local_root_is_container() {
  local name="$1" is_additional="$2"
  is_container_symlink "$name" "$HOME_DIR" || return 1
  [ "$is_additional" = true ] || return 0
  symlink_into_mount "$name" "$HOME_DIR" ${LOCAL_VC_MOUNTS+"${LOCAL_VC_MOUNTS[@]}"}
}

# Decide which unison state directory this repo syncs with (per-side
# placement).
#
# Adoption is by CONTENT, not by a flag: a container whose internal-sibling
# state directory holds at least one ar* is relocated. Since v2.3.0
# `vera mount` creates that directory for every container it mounts, so its
# mere existence no longer signals intent -- the archive inside it does.
#
# The v2.2.0 half-migration REFUSAL is now a fallback: an empty state
# directory, with a prior sync on record (the cached canonical tuple) and
# archives still in ~/.unison, syncs against ~/.unison exactly as it did
# before relocation, and the container is reported as needing
# `vera migrate-state`. Falling back is as safe as refusing against the
# hazard the guard existed for -- syncing against an EMPTY archive set, which
# re-fingerprints and resurrects deletions (footgun 1) -- because the
# archives being used are the ones that exist. Stage D (v3.0.0) turns every
# un-migrated side back into a refusal, once Stage C has migrated every node.
#
# The first-sync discriminator is unchanged: with no cached tuple there is no
# prior archive for this pair anywhere, so a container whose state directory
# exists is relocated by construction rather than sent to ~/.unison.
#
# Sets REPO_UNISON_DIR, REPO_RELOCATED, REPO_IS_CONTAINER, REPO_IN_VAULT,
# REPO_SERVERCMD (always empty here; the remote half is decided by
# resolve_remote_state) and resets REPO_LAGGING. Returns 1 to skip the repo
# (a plain side whose vault is not mounted, or mid-migration; the outcome is
# recorded), else 0.
resolve_repo_state() {
  local dir_name="$1" is_additional="$2"
  REPO_UNISON_DIR=""
  REPO_RELOCATED=false
  REPO_IS_CONTAINER=false
  REPO_IN_VAULT=false
  REPO_SERVERCMD=""
  REPO_LAGGING=()

  # Plain directories have no container to host state, and the derivation
  # FAILS OPEN for them: `..` is resolved after the symlink, so for a plain
  # directory under $HOME it lands back on the plaintext ~/.unison while
  # reporting itself as relocated (measured on `-d home`). Gate on the root's
  # KIND, which is what makes the derivation land inside a container
  # (local_root_is_container). The policy is therefore per root rather than
  # global, and that is stated in the README rather than left to be
  # discovered. A plain root has no migration, so it is never reported as
  # lagging.
  #
  # The gate is the root's kind, not how the name was
  # given. A `-d` name that is a locally mounted container is placed as a
  # container, because unison records its realpath'd root as
  # container-shaped and `vera migrate-state`, which sees only that header,
  # moves its archive into the container. Exempting it here left the next
  # `vera sync -d` with no archive for the pair ("inconsistent state").
  #
  # A plain root's state goes to this node's state vault when there
  # is one (resolve_plain_state); only a node with no vault keeps the
  # plaintext default directory.
  if ! local_root_is_container "$dir_name" "$is_additional"; then
    resolve_plain_state "$dir_name"
    return
  fi
  REPO_IS_CONTAINER=true

  if ! container_state_relocated "$dir_name" "$HOME_DIR"; then
    REPO_UNISON_DIR=$(find_unison_dir --create)
    REPO_LAGGING+=("local")
    return 0
  fi

  # Never --create the state directory: that is `vera mount`'s and
  # `vera migrate-state`'s job. container_state_relocated requires it to
  # exist, which also keeps the unmounted case failing closed -- with the
  # container unmounted $HOME/<name> is a dangling symlink, so the path is
  # ENOENT rather than a freshly created plaintext directory.
  REPO_RELOCATED=true
  REPO_UNISON_DIR=$(container_state_dir "$dir_name" "$HOME_DIR")
  return 0
}

# Placement of a PLAIN side on this node.
#
# A plain root has no container to hold its state, so it goes to this node's
# state vault -- one shared unison dir, the vault's own internal-sibling state
# directory (D4). Decided per ROOT, not with the containers' "any ar* in the
# state dir" test: the vault dir is shared by every plain pair, so an ar*
# there says nothing about this one.
#
#   vault mounted   -> the vault, unless the default unison dir still holds an
#                      ar* naming this pair's root(s) (not migrated yet: stay
#                      there, report "local" as lagging). With neither, this
#                      is a first sync, in the vault by construction.
#   vault dangling  -> SKIP. The vault exists but is not mounted; falling back
#                      would sync against an empty archive set, which
#                      resurrects deletions.
#   no vault        -> the plaintext default dir, with a warning naming
#                      `vera create --vault` (once per run). Additive v2.4.0
#                      behavior; v3.0.0 makes it a refusal.
#   vault staging   -> SKIP, as for a container mid-migration.
#
# SSD mode (R4): one local unison keeps BOTH archives of the pair in this one
# directory, so both roots are checked and the two halves always land
# together. In remote mode only this node's root is ours to place.
#
# Sets REPO_UNISON_DIR and REPO_IN_VAULT; may append "local" to REPO_LAGGING.
# Returns 1 to skip the repo (outcome recorded).
NO_LOCAL_VAULT_WARNED=false
resolve_plain_state() {
  local dir_name="$1" vstat r roots=() where
  vstat=$(local_vault_status "$HOME_DIR" ${LOCAL_VC_MOUNTS+"${LOCAL_VC_MOUNTS[@]}"})
  r=$(cd -P "$HOME_DIR/$dir_name" 2>/dev/null && pwd -P) && roots+=("$r")
  if [ "$REMOTE_MODE" = false ]; then
    r=$(cd -P "$BASE_DIR/$dir_name" 2>/dev/null && pwd -P) && roots+=("$r")
  fi
  where=$(plain_side_placement "$vstat" "$HOME_DIR" ${roots+"${roots[@]}"})
  case "$where" in
    vault)
      REPO_UNISON_DIR=$(vault_state_dir "$HOME_DIR")
      REPO_IN_VAULT=true ;;
    legacy)
      REPO_UNISON_DIR=$(find_unison_dir --create)
      REPO_LAGGING+=("local") ;;
    no-vault)
      REPO_UNISON_DIR=$(find_unison_dir --create)
      if [ "$NO_LOCAL_VAULT_WARNED" = false ]; then
        warn_msg "This node has no state vault, so the unison state of plain (-d) directories stays in plaintext '$REPO_UNISON_DIR'."
        warn_msg "Create one with 'vera create --vault', mount it with 'vera mount', then run 'vera migrate-state'."
        NO_LOCAL_VAULT_WARNED=true
      fi ;;
    no-state-dir)
      REPO_UNISON_DIR=$(find_unison_dir --create)
      warn_msg "The state vault is mounted but has no state directory '$(vault_state_dir "$HOME_DIR")'; run 'vera mount' to create it. '$dir_name' uses plaintext '$REPO_UNISON_DIR' on this run." ;;
    vault-unmounted)
      warn_msg "Skipping '$dir_name': this node's state vault ('$HOME_DIR/$VAULT_NAME') is not mounted."
      warn_msg "Its unison state may live in the vault, and syncing without it would start from an empty archive set. Mount it ('vera mount') and sync again."
      record_outcome "$dir_name" "skipped: state vault not mounted"
      ANY_FAILED=true
      return 1 ;;
    migrating)
      warn_msg "Skipping '$dir_name': an interrupted 'vera migrate-state' left '$(migrate_staging_dir "$VAULT_NAME" "$HOME_DIR")'."
      warn_msg "Re-run 'vera migrate-state' to finish the move, then sync again."
      record_outcome "$dir_name" "skipped: migration in progress"
      ANY_FAILED=true
      return 1 ;;
  esac
  return 0
}

# Remote half of per-side placement (introduced in v2.2.0, reworked in
# v2.3.0).
#
# Each side of a pair keeps its own archive and finds it through its own
# $UNISON, so the two sides need not agree. The initiator dictates the
# responder's $UNISON (-servercmd) only when the peer's state directory
# already holds an archive -- or on a first sync, where the peer is relocated
# by construction just as the local side is. Otherwise the peer keeps its
# default unison directory and is reported as lagging. Deciding this per
# side, rather than copying the local decision, closes a hole v2.2.0 had:
# with the initiator un-migrated and the peer migrated, nothing was dictated,
# so the peer re-fingerprinted from an emptied ~/.unison (footgun 1 from the
# responder side) and no guard looked.
#
# A failed probe means the peer's archive location is unknown. Guessing
# ~/.unison reopens that hole whenever the peer has migrated, so the
# container is skipped instead.
#
# -X ("the peer does not run veracrypt") bypasses the probe like every other
# remote check, and keeps the v2.2.0 rule: dictate iff this side is
# relocated.
#
# An interrupted migration on the peer (probe field 4) skips the container,
# for the same reason the local guard does.
#
# Sets REPO_SERVERCMD and REPO_REMOTE_DICTATED; appends the host to
# REPO_LAGGING when the peer is not migrated. Returns 1 to skip the repo.
resolve_remote_state() {
  local dir_name="$1" host="$2"
  REPO_REMOTE_DICTATED=false
  if [ "$SKIP_REMOTE_MOUNT_CHECK" = true ]; then
    if [ "$REPO_RELOCATED" = true ]; then
      REPO_SERVERCMD=$(remote_servercmd_for_container "$dir_name")
      REPO_REMOTE_DICTATED=true
    fi
    return 0
  fi

  local probe rc=0 ex
  probe=$(remote_state_probe "$host" "$dir_name")
  peer_state_relocated "$dir_name" "$probe" || rc=$?
  case "$rc" in
    0)
      REPO_SERVERCMD=$(remote_servercmd_for_container "$dir_name")
      REPO_REMOTE_DICTATED=true
      read -r ex _ <<< "$probe"
      if [ "$ex" -eq 0 ]; then
        info_msg "Remote '$host' has no state directory for '$dir_name' yet; unison will create it inside the container on this run."
      fi ;;
    1)
      REPO_LAGGING+=("$host") ;;
    3)
      warn_msg "Skipping '$dir_name': an interrupted 'vera migrate-state' on $host left its staging directory behind."
      warn_msg "Re-run 'vera migrate-state -c $dir_name' on $host to finish the move, then sync again."
      record_outcome "$dir_name" "skipped: remote migration in progress"
      ANY_FAILED=true
      return 1 ;;
    *)
      warn_msg "Skipping '$dir_name': could not probe where $host keeps its unison archives for it."
      warn_msg "Syncing without knowing would risk pointing $host at an empty archive directory. Check ssh to $host and re-run."
      record_outcome "$dir_name" "skipped: remote state probe failed"
      ANY_FAILED=true
      return 1 ;;
  esac
  return 0
}

# Remote half of per-side placement for a `-d` name
# Used whatever this
# side's root is: since v2.4.0 a `-d` name that is a mounted container HERE
# places its own side as a container, but the peer's root is still
# unverified, so it is probed here rather than assumed.
#
# Placement is per side, decided by the PEER's root kind, in one round trip
# (remote_d_peer_probe):
#
#   container peer -- the name is in the peer's veracrypt mounted list
#     (REMOTE_MOUNTED) AND its $HOME/<name> is a resolving symlink: the
#     decision is resolve_remote_state's, unchanged (relocated -> dictate the
#     container's state dir; not migrated -> legacy plus warning; staging or
#     probe failure -> skip). Before v2.4.0 nothing was dictated here, and a
#     peer that had moved its archive into the container failed
#     "inconsistent state" (rc=3).
#
#   dangling symlink for a name the peer reports as mounted -- the peer's
#     layout is broken; nothing is dictated, with a warning.
#
#   plain peer -- anything else: a plain directory, nothing there, or a name
#     the peer has not mounted (R2). The peer's side is placed by the same
#     rule as a plain side here (D5): its vault when mounted (dictated as
#     `env UNISON="$HOME"/'vera-state/../.unison'`), its legacy dir when an
#     archive there still names its root (reported as lagging), SKIP when its
#     vault exists but is not mounted or is mid-migration, and its plaintext
#     default dir with a warning naming the host when it has no vault.
#     "Dictate nothing" is no longer safe for a plain peer: its own
#     `vera migrate-state` (D7) moves its archive into its vault, and a sync
#     that dictates nothing then fails rc=3 -- the mixed-pair failure again.
#
# A failed probe means the peer's archive location is unknown: skip.
# -X: the caller does not reach here, so nothing is dictated for a `-d` name
# (misusing -X on a container peer is left to v3.0.0).
#
# Sets REPO_SERVERCMD / REPO_REMOTE_DICTATED / REPO_REMOTE_STATE_NAME (the
# name whose state dir was dictated, for the post-sync archive hash) and
# REPO_REMOTE_ROOT_PLAIN (the peer's root is a plain directory, for the container-to-plain
# warning), and may append the host to REPO_LAGGING. Returns 1 to skip the
# repo.
NO_PEER_VAULT_WARNED=false
resolve_remote_state_d_peer() {
  local dir_name="$1" host="$2" probe kind vkind vex vmp vlm _rname
  local mounted=false vault_mounted=false
  REPO_REMOTE_DICTATED=false
  REPO_REMOTE_ROOT_PLAIN=false
  for _rname in ${REMOTE_MOUNTED+"${REMOTE_MOUNTED[@]}"}; do
    [ "$_rname" = "$dir_name" ] && mounted=true
    is_vault_name "$_rname" && vault_mounted=true
  done

  if ! probe=$(remote_d_peer_probe "$host" "$dir_name"); then
    warn_msg "Skipping '-d $dir_name': could not probe where $host keeps its unison archives for it."
    warn_msg "Syncing without knowing would risk pointing $host at an empty archive set. Check ssh to $host and re-run."
    record_outcome "$dir_name" "skipped: remote state probe failed"
    ANY_FAILED=true
    return 1
  fi
  read -r kind vkind vex vmp vlm <<< "$probe"

  if [ "$mounted" = true ]; then
    case "$kind" in
      link)
        resolve_remote_state "$dir_name" "$host"
        return ;;
      dangling)
        warn_msg "'-d $dir_name': $host has a container '$dir_name' mounted, but its \$HOME/$dir_name is not the mount symlink ($kind); not directing $host to an in-container state directory."
        return 0 ;;
    esac
  fi

  # A plain peer side (R2). A name the peer has not mounted reaches here only
  # when its $HOME/<name> is not a symlink (that case was refused above),
  # so it is a plain directory or nothing yet: plain either way.
  REPO_REMOTE_ROOT_PLAIN=true
  case "$(peer_plain_placement "$vkind" "$vex" "$vmp" "$vlm" "$vault_mounted")" in
    vault)
      REPO_SERVERCMD=$(remote_servercmd_for_container "$VAULT_NAME")
      REPO_REMOTE_DICTATED=true
      REPO_REMOTE_STATE_NAME="$VAULT_NAME" ;;
    legacy)
      REPO_LAGGING+=("$host") ;;
    no-state-dir)
      warn_msg "$host has its state vault mounted but no state directory in it; run 'vera mount' there. Its side of '-d $dir_name' stays in its plaintext unison directory on this run." ;;
    migrating)
      warn_msg "Skipping '-d $dir_name': an interrupted 'vera migrate-state' on $host left its state vault's staging directory behind."
      warn_msg "Re-run 'vera migrate-state' on $host to finish the move, then sync again."
      record_outcome "$dir_name" "skipped: remote migration in progress"
      ANY_FAILED=true
      return 1 ;;
    vault-unmounted)
      warn_msg "Skipping '-d $dir_name': $host has a state vault that is not mounted."
      warn_msg "Its side of the pair may keep its unison state there; syncing without it would point $host at an empty archive set. Run 'vera mount' on $host and sync again."
      record_outcome "$dir_name" "skipped: remote state vault not mounted"
      ANY_FAILED=true
      return 1 ;;
    no-vault)
      if [ "$NO_PEER_VAULT_WARNED" = false ]; then
        warn_msg "$host has no state vault, so its side of plain (-d) pairs keeps unison state in plaintext there."
        warn_msg "On $host: 'vera create --vault', 'vera mount', then 'vera migrate-state'."
        NO_PEER_VAULT_WARNED=true
      fi ;;
  esac
  return 0
}

# A `-d` name that is a container here and a plain directory on the
# remote (an SSH peer, or the SSD) writes the container's decrypted content to
# an unencrypted directory. `-d` is the only gate, and it is the same flag a
# plain-to-plain or plain-to-container sync uses, so typing it confirms
# nothing; say so. A warning, not a refusal: v2.4.0 refuses nothing that
# syncs today (v3.0.0 moves this pairing behind a per-directory flag).
warn_container_to_plain() {
  local dir_name="$1" where="$2"
  warn_msg "'-d $dir_name': '\$HOME/$dir_name' is a VeraCrypt container here, but $where is a plain, unencrypted directory."
  warn_msg "This sync writes the container's decrypted content there."
}

# Warn about a container that is not migrated on one or both sides, at the
# top of its sync, and offer to skip it. Default is
# to proceed: migration is not required before Stage D. No prompt when stdin
# is not a terminal, under -i (whose own prompt carries the question), or
# under -F (whose keyword confirmation is the one prompt).
#
# Returns 1 when the operator chose to skip.
offer_migration_skip() {
  local dir_name="$1" sides
  [ ${#REPO_LAGGING[@]} -gt 0 ] || return 0
  sides=$(lagging_sides)
  warn_msg "'$dir_name' is not migrated on: $sides. Syncing against the plaintext unison directory there."
  warn_msg "Run 'vera migrate-state' on each listed node to move its archives into the container (or, for a plain directory, the state vault)."
  if [ "$INTERACTIVE_MODE" = true ] || [ -n "$FORCE_SIDE" ] || [ ! -t 0 ]; then
    return 0
  fi
  local ans
  read -r -p "Skip '$dir_name' until it is migrated? [y/N] " ans
  case "$ans" in
    [yY][eE][sS]|[yY])
      echo "Skipping '$dir_name'."
      record_outcome "$dir_name" "skipped: needs migration"
      return 1 ;;
  esac
  return 0
}

lagging_sides() {
  local IFS=,
  printf '%s\n' "${REPO_LAGGING[*]}" | sed 's/,/, /g'
}

# Outcome text for a completed run, annotated when a side is not migrated.
outcome_with_lagging() {
  if [ ${#REPO_LAGGING[@]} -gt 0 ]; then
    printf '%s (needs migration: %s)\n' "$1" "$(lagging_sides)"
  else
    printf '%s\n' "$1"
  fi
}

# Probe the remote host for VeraCrypt-mounted container names.
#
# Pre-probes with `command -v veracrypt` so we can distinguish
# "veracrypt absent" from "veracrypt present but nothing mounted" --
# the two cases have different policies upstream.
#
# Prints one container name per line on stdout.
# Exit codes:
#   0  probe succeeded (output may be empty if nothing is mounted)
#   1  SSH itself failed (network, auth, host down -- ssh exit 255)
#   2  veracrypt not installed on the remote host
remote_mounted_containers() {
  local host="$1"
  local rc list_out

  ssh -o BatchMode=yes "$host" 'command -v veracrypt >/dev/null 2>&1'
  rc=$?
  if [ "$rc" -ne 0 ]; then
    [ "$rc" -eq 255 ] && return 1
    return 2
  fi

  list_out=$(ssh -o BatchMode=yes "$host" 'veracrypt --text --list 2>/dev/null')
  rc=$?
  [ "$rc" -eq 255 ] && return 1

  [ -z "$list_out" ] && return 0

  while IFS= read -r line; do
    # shellcheck disable=SC2086
    set -- $line
    [ $# -lt 4 ] && continue
    basename "$4"
  done <<< "$list_out"
}

VERSION="v2.4.0"

# Per-repo outcome tracking.
# Parallel arrays indexed by repo iteration order.
OUTCOME_NAMES=()
OUTCOME_STATUSES=()
OUTCOME_DIAGS=()
ANY_FAILED=false

record_outcome() {
  OUTCOME_NAMES+=("$1")
  OUTCOME_STATUSES+=("$2")
  OUTCOME_DIAGS+=("${3:-}")
}

# Diagnostic signal patterns, as one already-lowercased ERE.
#
# Matched with awk against tolower($0) rather than `grep -i`, so the
# pattern must be written in lowercase and must avoid character classes whose
# meaning would change under lowercasing (e.g. [[:upper:]]). Add new
# alternations in lowercase.
UNISON_DIAG_RE='^(error|fatal error|failed|warning)|no archive files|archive[s]? .* lost|recovery procedure|to recover|conflict[s]?|skipping non-empty|connection .* failed|^ssh:|lost connection|permission denied|modified during synchronization|type .true. to'

# Extract actionable lines from unison's combined output, read from stdin.
# Emits at most the first six lines matching UNISON_DIAG_RE; if none matched,
# emits the last three non-blank lines, so a non-zero exit never goes
# unexplained in the summary.
#
# This is a streaming filter with bounded memory -- at most six
# matches and a three-slot ring are retained, so a multi-gigabyte sync costs
# no more than an empty one. It replaces a temp-file capture that wrote
# unison's full plaintext action log to /tmp and leaked it on any interrupt.
extract_unison_diagnostics() {
  # LC_ALL=C: matching is byte-wise ASCII, which is all UNISON_DIAG_RE needs.
  # It also drains ~30% faster than the inherited multibyte locale, and this filter
  # sits in unison's output path -- see the throughput note in the caller.
  LC_ALL=C awk -v re="$UNISON_DIAG_RE" '
    { if (nm < 6 && tolower($0) ~ re) m[nm++] = $0
      if (NF) t[(nt++) % 3] = $0 }
    END { if (nm) { for (i = 0; i < nm; i++) print m[i] }
          else { s = (nt > 3 ? nt - 3 : 0)
                 for (i = s; i < nt; i++) print t[i % 3] } }'
}

# Resolve the ssh wrapper unison is told to use in remote mode
# (-sshcmd). OpenSSH puts any non-tty stdio descriptor into O_NONBLOCK, and
# the stderr unison hands ssh is the same pipe as unison's stdout (merged
# below), so plain ssh turns unison's stdout non-blocking and a reconciliation
# burst dies with Sys_blocked_io. The wrapper gives ssh a private stderr pipe.
# Measured: plain ssh crashes at ~790 lines into a stalled reader; the wrapper
# completes 4000+ lines, 3/3.
#
# Dev tree: bin/ssh_private_stderr.sh beside this script. Installed:
# libexec/ssh-private-stderr beside libexec/sync. Prints the path, or nothing
# when neither exists -- the caller then falls back to plain ssh, which is
# exactly the pre-fix behavior, so a packaging slip degrades rather than
# breaks.
find_ssh_wrapper() {
  local dir
  dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  local cand
  for cand in "$dir/ssh_private_stderr.sh" "$dir/ssh-private-stderr"; do
    if [ -x "$cand" ]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

# Run unison for one repo. Honors DEBUG_LEVEL (0=run, 1=print+run,
# 2=print+skip). Live output reaches the terminal while a streaming filter
# extracts failure diagnostics from the same stream; nothing touches disk.
#
# Takes the command as an argv list ("$@"), not as a string to be
# eval'd. Container names and -d arguments reach unison as literal arguments,
# so a name containing a backtick, $(...), quote, or space is passed through
# rather than re-parsed by the shell.
#
# Sets globals:
#   LAST_UNISON_RC      numeric exit code from unison (0 if dry-run sentinel)
#   LAST_UNISON_DIAG    multi-line diagnostic excerpt (empty unless rc != 0)
#   LAST_UNISON_DRYRUN  true when DEBUG_LEVEL=2 short-circuited
run_unison_for_repo() {
  LAST_UNISON_RC=0
  LAST_UNISON_DIAG=""
  LAST_UNISON_DRYRUN=false

  if [ "${DEBUG_LEVEL:-0}" -gt 0 ]; then
    # Rendered with %q rather than interpolated, so argument boundaries stay
    # visible and the line is unambiguous. No password passes through this
    # command -- unison takes credentials from ssh, not argv.
    echo "[DEBUG] Would run: $(printf '%q ' "$@")"
  fi
  if [ "${DEBUG_LEVEL:-0}" -ge 2 ]; then
    echo "[DEBUG] Skipping execution (debug level 2)."
    LAST_UNISON_DRYRUN=true
    return 0
  fi

  # fd 3 carries this function's stdout into the pipeline, so `tee` keeps the
  # live terminal output while the diagnostic filter consumes the same stream
  # and yields only the handful of lines the per-repo summary needs.
  # PIPESTATUS[0] is unison's own status, not tee's or awk's.
  local diag
  { diag=$( "$@" 2>&1 | tee /dev/fd/3 | extract_unison_diagnostics
            exit "${PIPESTATUS[0]}" ); LAST_UNISON_RC=$?; } 3>&1
  if [ "$LAST_UNISON_RC" -ne 0 ]; then
    LAST_UNISON_DIAG="$diag"
  fi
}

ADDITIONAL_DIRS=()
ALL_CONTAINERS=false
REMOTE_MODE=false
REMOTE_HOST=""
DEBUG_LEVEL=0  # 0 => none, 1 => print+run, 2 => print+skip
QUIET_MODE=false
SLOW_CHECK=false
INTERACTIVE_MODE=false
ADD_VERSIONNO=false
FORCE_SIDE=""
SKIP_REMOTE_MOUNT_CHECK=false
SSH_WRAPPER=""   # set in remote mode by find_ssh_wrapper
SSD_NAME=""
BASE_DIR=""

[[ "${1:-}" == "--version" ]] && { echo "$VERSION"; exit 0; }
[[ "${1:-}" == "--help" ]] && { usage; exit 0; }
# -A replaces the former -V (unison -addversionno); -V clashed with
# the conventional short form of --version.
while getopts "hr:ad:DESqiAF:X" opt; do
  case $opt in
    h) usage; exit 0 ;;
    r) REMOTE_MODE=true; REMOTE_HOST="$OPTARG" ;;
    a) ALL_CONTAINERS=true ;;
    d) ADDITIONAL_DIRS+=("$OPTARG") ;;
    D) DEBUG_LEVEL=1 ;;
    E) DEBUG_LEVEL=2 ;;
    S) SLOW_CHECK=true ;;
    q) QUIET_MODE=true ;;
    i) INTERACTIVE_MODE=true ;;
    A) ADD_VERSIONNO=true ;;
    F) FORCE_SIDE="$OPTARG" ;;
    X) SKIP_REMOTE_MOUNT_CHECK=true ;;
    *) usage >&2; exit 1 ;;
  esac
done
shift $((OPTIND - 1))

# The state vault is never a repo.
for _d in ${ADDITIONAL_DIRS+"${ADDITIONAL_DIRS[@]}"}; do
  if is_vault_name "$_d"; then
    error_msg "-d $_d: '$VAULT_NAME' is the state vault, which holds unison state and is never synced itself."
    exit 1
  fi
done

if [ "$INTERACTIVE_MODE" = true ] && [ "$QUIET_MODE" = true ]; then
  error_msg "Cannot use -i (interactive) with -q (quiet)."
  exit 1
fi

if [ -n "$FORCE_SIDE" ] && [ "$QUIET_MODE" = true ]; then
  error_msg "Cannot use -F (force) with -q (quiet): forced sync requires per-volume confirmation."
  exit 1
fi

# validate -F <side> keyword against the inferred mode. Mode is
# inferred from -r: present -> remote mode (local|remote); absent -> SSD
# mode (local|ssd).
if [ -n "$FORCE_SIDE" ]; then
  if [ "$REMOTE_MODE" = true ]; then
    case "$FORCE_SIDE" in
      local|remote) ;;
      ssd)
        error_msg "-F ssd is only valid in SSD mode (without -r)."
        exit 1
        ;;
      *)
        error_msg "-F: invalid side '$FORCE_SIDE'. Valid keywords in remote mode: local, remote."
        exit 1
        ;;
    esac
  else
    case "$FORCE_SIDE" in
      local|ssd) ;;
      remote)
        error_msg "-F remote is only valid with -r (remote mode)."
        exit 1
        ;;
      *)
        error_msg "-F: invalid side '$FORCE_SIDE'. Valid keywords in SSD mode: local, ssd."
        exit 1
        ;;
    esac
  fi
fi

# Rule 1: derive HOME_DIR from the OS user record so that mount-aliased
# entry paths (/Users/<login>/...) resolve to the canonical home (/Users/<canonical>/...).
HOME_DIR=$(canonical_home_local)
if [ -z "$HOME_DIR" ]; then
  error_msg "Could not determine canonical home for $(id -un) via dscl."
  error_msg "vera-sync requires macOS user record lookup to work."
  exit 1
fi

# Determine local vs remote
if [ "$REMOTE_MODE" = true ]; then
  if [ $# -gt 0 ]; then
    warn_msg "Extra arguments ignored in remote mode: $*"
  fi
  info_msg "Operating in remote mode. Host: $REMOTE_HOST"
  # Rules 5+6: canonicalize the host string via `ssh -G` and build the
  # unison URL with a relative path (the remote symlink layer resolves on-disk).
  CANONICAL_REMOTE=$(canonical_ssh_url "$REMOTE_HOST")
  if [ -z "$CANONICAL_REMOTE" ]; then
    error_msg "Could not derive canonical SSH URL for '$REMOTE_HOST' via 'ssh -G'."
    exit 1
  fi
  if [ "$CANONICAL_REMOTE" != "ssh://$REMOTE_HOST" ]; then
    info_msg "Canonicalized -r $REMOTE_HOST -> $CANONICAL_REMOTE"
  fi
  BASE_DIR="$CANONICAL_REMOTE"
  # The ssh unison uses must not share unison's stdout pipe.
  SSH_WRAPPER=$(find_ssh_wrapper) || {
    SSH_WRAPPER=""
    warn_msg "ssh wrapper not found beside $(basename "$0"); using plain ssh. A large change listing may fail with Sys_blocked_io -- 'vera sync -q' avoids it."
  }
else
  # local => need SSD_NAME
  SSD_NAME="${1:-}"
  if [ -z "$SSD_NAME" ]; then
    error_msg "Missing SSD_NAME for local mode."
    usage >&2
    exit 1
  fi
  # VERA_SYNC_VOLUMES_DIR overrides /Volumes (test-only, as in
  # detect_ssd_ordinal_drift), so SSD mode can run against a scratch tree.
  BASE_DIR="${VERA_SYNC_VOLUMES_DIR:-/Volumes}/$SSD_NAME"
  if [ ! -d "$BASE_DIR" ]; then
    error_msg "SSD '$SSD_NAME' not mounted at '$BASE_DIR'."
    exit 1
  fi
  # Rule 4: ordinal-suffixed sibling indicates stale mount; refuse.
  drifted=$(detect_ssd_ordinal_drift "$SSD_NAME")
  if [ -n "$drifted" ]; then
    error_msg "Refusing to sync via SSD '$SSD_NAME': ordinal-suffixed mount detected at '$drifted'."
    error_msg "Eject the SSD and remount it cleanly, or run 'vera-unmount $SSD_NAME' first."
    exit 1
  fi
  info_msg "Operating in local mode, SSD path: $BASE_DIR"
fi

#  Discover VeraCrypt Containers

VC_CONTAINERS=()
LOCAL_VC_MOUNTS=()

while IFS= read -r line; do
  # Split into fields
  set -- $line
  [ $# -lt 4 ] && continue  # skip malformed lines

  container_path="$2"
  mount_point="$4"
  # Every local mount point, unfiltered: local_root_is_container uses it to
  # tell a `-d` name that is a mounted container from a plain directory.
  LOCAL_VC_MOUNTS+=("$mount_point")

  # The state vault is mounted like a container but is never a
  # repo; its own placement is decided where a plain side needs it.
  is_vault_name "$(basename "$mount_point")" && continue

  if [ "$REMOTE_MODE" = false ]; then
    # local => only keep if mount_point starts with $BASE_DIR
    if [[ "$mount_point" == "$BASE_DIR"* ]]; then
      # We'll store the "basename" => container name
      c_name="$(basename "$mount_point")"
      VC_CONTAINERS+=("$c_name")
    fi
  else
    # remote => if -a => keep all
    # else => filter container_path
    if [ "$ALL_CONTAINERS" = true ]; then
      c_name="$(basename "$mount_point")"
      VC_CONTAINERS+=("$c_name")
    else
      if [[ "$container_path" =~ ^/Users/ ]] \
         || [[ "$container_path" =~ ^/home/ ]] \
         || [[ "$container_path" =~ ^/Volumes/Macintosh\ HD/ ]]; then
        c_name="$(basename "$mount_point")"
        VC_CONTAINERS+=("$c_name")
      fi
    fi
  fi
done < <(veracrypt --text --list 2>/dev/null)

# Print discovered volumes
if [ ${#VC_CONTAINERS[@]} -gt 0 ]; then
  info_msg "Discovered VeraCrypt container(s): ${VC_CONTAINERS[*]}"
  info_msg
else
  info_msg "No VeraCrypt containers discovered (or none match filters)."
fi

# Probe remote for mounted containers. Hard-fail on SSH error
# or veracrypt absent; -X bypasses entirely. Additional -d dirs are
# never gated by this check.
REMOTE_MOUNTED=()
SKIPPED_REMOTE_UNMOUNTED=()
if [ "$REMOTE_MODE" = true ] && [ "$SKIP_REMOTE_MOUNT_CHECK" = false ]; then
  info_msg "Probing remote '$REMOTE_HOST' for mounted containers..."
  remote_list=$(remote_mounted_containers "$REMOTE_HOST")
  probe_rc=$?
  case "$probe_rc" in
    0)
      while IFS= read -r _rname; do
        [ -n "$_rname" ] && REMOTE_MOUNTED+=("$_rname")
      done <<< "$remote_list"
      if [ ${#REMOTE_MOUNTED[@]} -gt 0 ]; then
        info_msg "Remote mounted container(s): ${REMOTE_MOUNTED[*]}"
      else
        info_msg "Remote has no containers mounted."
      fi
      ;;
    1)
      error_msg "SSH to '$REMOTE_HOST' failed; cannot determine remote mount state."
      exit 1
      ;;
    2)
      error_msg "veracrypt not installed on remote '$REMOTE_HOST'. Use -X to skip this check."
      exit 1
      ;;
  esac
fi

# capture local unison version (used by version-match preflight and
# by the cached canonical tuple).
local_unison_ver=$(local_unison_version)
if [ -z "$local_unison_ver" ]; then
  error_msg "Could not determine local unison version. Is 'unison' installed?"
  exit 1
fi

# unison version skew check (remote mode). Empirically, small skew
# (e.g., 2.54.0 vs 2.53.8) syncs cleanly, so a mismatch is a warning rather
# than a refusal. The warning still surfaces drift so the user can keep the
# two sides from getting too far apart.
if [ "$REMOTE_MODE" = true ]; then
  remote_unison_ver=$(remote_unison_version "$REMOTE_HOST")
  if [ -z "$remote_unison_ver" ]; then
    error_msg "Could not determine remote unison version on '$REMOTE_HOST'."
    error_msg "Verify SSH access and that 'unison' is installed on the remote."
    exit 1
  fi
  if [ "$local_unison_ver" != "$remote_unison_ver" ]; then
    warn_msg "Unison version skew: local=$local_unison_ver, remote ($REMOTE_HOST)=$remote_unison_ver."
    warn_msg "Small skew typically syncs cleanly; large skew risks 'No archive' errors."
    warn_msg "Keep the two sides aligned (e.g., 'brew upgrade unison' on the older side)."
  else
    info_msg "Unison version match: $local_unison_ver"
  fi
fi

# Build Final List of Directories to Sync
DIRS_TO_SYNC=()
DIRS_TO_SYNC+=("${VC_CONTAINERS[@]}")
# A name both discovered and given with -d (or given with -d twice) is synced
# once. Each pass used the same state location since v2.4.0, so the second
# was only wasted work. The name keeps its -d treatment (is_additional below
# tests membership in ADDITIONAL_DIRS), exactly as each pass had before.
for _d in "${ADDITIONAL_DIRS[@]}"; do
  if [[ " ${DIRS_TO_SYNC[*]} " == *" $_d "* ]]; then
    info_msg "'-d $_d': already in this run's list; syncing it once."
    continue
  fi
  DIRS_TO_SYNC+=("$_d")
done

if [ ${#DIRS_TO_SYNC[@]} -eq 0 ]; then
  info_msg "No directories found or specified."
  exit 0
fi

# ensure_unison_profile moved INSIDE the discovery loop (per-container profiles):
# the profile is per container, so it cannot be seeded once before the roots
# are known. This re-orders every preflight that reads the profile and is the
# main mechanical cost of the decision.

# Build unison flags from common
UNISON_FLAGS=($(build_unison_flags))
if [ "$ADD_VERSIONNO" = true ]; then
  UNISON_FLAGS+=("-addversionno")
fi

for dir_name in "${DIRS_TO_SYNC[@]}"; do
  source_dir="$HOME_DIR/$dir_name"

  is_additional=false
  if [[ " ${ADDITIONAL_DIRS[*]} " == *" $dir_name "* ]]; then
    is_additional=true
  fi

  if [ ! -d "$source_dir" ]; then
    warn_msg "Local source '$source_dir' does not exist. Skipping '$dir_name'."
    record_outcome "$dir_name" "skipped: source missing"
    echo
    continue
  fi

  # Rule 3: VC names must be symlinks on both sides; -d names exempt.
  # Remote-side check is gated by -X (same opt-out as the VC mount probe).
  if [ "$is_additional" = false ]; then
    if ! check_vc_symlink_local "$HOME_DIR" "$dir_name"; then
      warn_msg "Refusing to sync '$dir_name': '$HOME_DIR/$dir_name' is not a symlink (expected VC mount layer)."
      record_outcome "$dir_name" "skipped: local symlink missing"
      echo
      continue
    fi
    if [ "$REMOTE_MODE" = true ] && [ "$SKIP_REMOTE_MOUNT_CHECK" = false ]; then
      if ! check_vc_symlink_remote "$REMOTE_HOST" "$dir_name"; then
        warn_msg "Refusing to sync '$dir_name': remote '\$HOME/$dir_name' is not a symlink on $REMOTE_HOST."
        record_outcome "$dir_name" "skipped: remote symlink missing"
        echo
        continue
      fi
    fi
  fi

  # -d names are exempt from the local-side VC checks
  # above. If the remote symlink exists but the corresponding container
  # is NOT currently mounted, unison would write into the mount-point
  # host directory and those bytes would be shadowed once the container
  # is mounted later -- refuse this narrow sub-case.
  #
  # When the remote VC is currently mounted, the symlink resolves
  # through to the decrypted layer; the sync is the intended
  # plain-dir-to-decrypted-layer flow -- proceed. The reverse-direction
  # hazard (local VC mount + remote plain dir) is prevented by the
  # non-`-d` flow's VC symlink + remote-mount checks above.
  #
  # -X bypasses (same opt-out as the symlink checks).
  if [ "$is_additional" = true ] \
     && [ "$REMOTE_MODE" = true ] \
     && [ "$SKIP_REMOTE_MOUNT_CHECK" = false ]; then
    remote_is_mounted=false
    for _rname in "${REMOTE_MOUNTED[@]}"; do
      if [ "$_rname" = "$dir_name" ]; then
        remote_is_mounted=true
        break
      fi
    done
    if [ "$remote_is_mounted" = false ] \
       && check_vc_symlink_remote "$REMOTE_HOST" "$dir_name"; then
      warn_msg "Refusing to sync '-d $dir_name': remote '\$HOME/$dir_name' on $REMOTE_HOST is an unmounted VeraCrypt mount-point symlink."
      warn_msg "Syncing now would write into the mount-point host directory; those bytes would be shadowed once the container is mounted. Mount the remote container first, or pick a different name."
      record_outcome "$dir_name" "skipped: -d remote unmounted vc symlink"
      echo
      continue
    fi
  fi

  dest_dir="$BASE_DIR/$dir_name"

  # cached canonical tuple is diagnostic-only.
  # Emit canonicalization-diff messages so the user sees input drift since
  # the last successful sync; print a first-sync notice when no cache exists.
  # Archive presence is unison's concern, not vera-sync's.
  CACHE_FILE_PATH=$(vera_sync_cache_file "$dir_name")
  emit_canonicalization_diff "$dir_name" "$source_dir" "$dest_dir" "$local_unison_ver"
  if [ ! -f "$CACHE_FILE_PATH" ]; then
    info_msg "First sync for '$dir_name' -- unison archive will be created."
  fi

  # An interrupted `vera migrate-state` leaves its staging
  # directory behind, and until a re-run removes it the state directory may
  # hold one ar* of a pair without the other -- which unison reads as a
  # first sync, re-fingerprinting and resurrecting deletions. Skip rather
  # than guess; the remedy is to re-run the verb, which resumes the move.
  # Since v2.4.0 this covers a `-d` name that is a mounted container too: its
  # state is placed in the container like any other's.
  if local_root_is_container "$dir_name" "$is_additional" \
     && migration_in_progress "$dir_name" "$HOME_DIR"; then
    warn_msg "Skipping '$dir_name': an interrupted 'vera migrate-state' left '$(migrate_staging_dir "$dir_name" "$HOME_DIR")'."
    warn_msg "Re-run 'vera migrate-state -c $dir_name' to finish the move, then sync again."
    record_outcome "$dir_name" "skipped: migration in progress"
    ANY_FAILED=true
    echo
    continue
  fi

  # Resolve this side's unison state directory and seed the
  # per-container profile. Must precede the unison invocation and every
  # preflight that reads the profile.
  if ! resolve_repo_state "$dir_name" "$is_additional"; then
    echo
    continue
  fi
  ensure_unison_profile "$REPO_UNISON_DIR"
  if [ "$REPO_RELOCATED" = true ]; then
    info_msg "Unison state for '$dir_name' is relocated into the container: '$REPO_UNISON_DIR'."
    warn_state_paths_outside_container "$REPO_UNISON_DIR" "$HOME_DIR/$dir_name/.."
  elif [ "$REPO_IN_VAULT" = true ]; then
    info_msg "Unison state for '$dir_name' is in the state vault: '$REPO_UNISON_DIR'."
    warn_state_paths_outside_container "$REPO_UNISON_DIR" "$HOME_DIR/$VAULT_NAME/.."
  fi

  if [ "$REMOTE_MODE" = true ]; then
    # skip if remote container is not mounted (unless -X or
    # this is an additional -d directory, which is not a veracrypt
    # container and is not subject to the check). When the
    # literal match fails but a case-insensitive match exists, surface
    # the mismatch explicitly instead of the misleading "not mounted"
    # message; -X bypasses both branches.
    if [ "$SKIP_REMOTE_MOUNT_CHECK" = false ]; then
      if [ "$is_additional" = false ]; then
        remote_has=false
        remote_case_mismatch=""
        _dir_name_lc=$(printf '%s' "$dir_name" | tr '[:upper:]' '[:lower:]')
        for _rname in "${REMOTE_MOUNTED[@]}"; do
          if [ "$_rname" = "$dir_name" ]; then
            remote_has=true
            break
          fi
          _rname_lc=$(printf '%s' "$_rname" | tr '[:upper:]' '[:lower:]')
          if [ "$_rname_lc" = "$_dir_name_lc" ]; then
            remote_case_mismatch="$_rname"
          fi
        done
        if [ "$remote_has" = false ]; then
          if [ -n "$remote_case_mismatch" ]; then
            warn_msg "Container '$dir_name' has case-mismatched remote form '$remote_case_mismatch' on '$REMOTE_HOST'; skipping."
            warn_msg "Rename one side to match (case matters for archive-hash stability)."
            record_outcome "$dir_name" "skipped: case mismatch"
          else
            warn_msg "Container '$dir_name' not mounted on remote; skipping."
            SKIPPED_REMOTE_UNMOUNTED+=("$dir_name")
            record_outcome "$dir_name" "skipped: remote unmounted"
          fi
          echo
          continue
        fi
      fi
    fi

    # Per-side placement, remote half. Deliberately after the
    # mounted-container checks above: a container that is not mounted on the
    # peer must report that, not where the peer keeps its archives.
    #
    # The peer's half follows the PEER's root kind, never this side's
    # root kind. For a `-d` name the peer's root is unverified -- the checks
    # above that establish a container peer are skipped for `-d` -- so it is
    # probed whatever this side's root is: a `-d` name that is a
    # container here may be a plain directory there, and dictating
    # `$HOME/<name>/../.unison` to a plain peer would move it off its own
    # archive. Under -X nothing is dictated for a `-d` name, as before.
    REPO_REMOTE_DICTATED=false
    REPO_REMOTE_STATE_NAME="$dir_name"
    if [ "$is_additional" = true ]; then
      if [ "$SKIP_REMOTE_MOUNT_CHECK" = false ] \
         && ! resolve_remote_state_d_peer "$dir_name" "$REMOTE_HOST"; then
        echo
        continue
      fi
      if [ "$SKIP_REMOTE_MOUNT_CHECK" = false ] \
         && [ "$REPO_IS_CONTAINER" = true ] && [ "$REPO_REMOTE_ROOT_PLAIN" = true ]; then
        warn_container_to_plain "$dir_name" "$REMOTE_HOST:\$HOME/$dir_name"
      fi
    elif [ "$REPO_IS_CONTAINER" = true ]; then
      if ! resolve_remote_state "$dir_name" "$REMOTE_HOST"; then
        echo
        continue
      fi
    fi
    if ! offer_migration_skip "$dir_name"; then
      echo
      continue
    fi

    dest_dir="$BASE_DIR/$dir_name"
    if [ -n "$FORCE_SIDE" ]; then
      if [ "$FORCE_SIDE" = "local" ]; then
        win_label="local"
        win_path="$source_dir"
        lose_label="remote"
        lose_path="$dest_dir"
      else
        win_label="remote"
        win_path="$dest_dir"
        lose_label="local"
        lose_path="$source_dir"
      fi
      echo "FORCED SYNC"
      echo "  Winning side: $win_label ($win_path)"
      echo "  Losing side:  $lose_label ($lose_path)"
      echo "  Effect: all content present on $lose_label but not $win_label"
      echo "          will be DELETED. All content on $win_label will overwrite"
      echo "          $lose_label."
      echo "This cannot be undone."
      echo "Type the winning side keyword to confirm (or anything else to skip): "
      read -r ans
      if [ "$ans" != "$win_label" ]; then
        echo "Skipping '$dir_name'."
        record_outcome "$dir_name" "skipped: declined"
        echo
        continue
      fi
    elif [ "$INTERACTIVE_MODE" = true ]; then
      echo "Synchronizing local '$source_dir' -> remote '$dest_dir'..."
      # Under -i this is the container's one prompt; when a side is
      # not migrated it carries the question offer_migration_skip would ask.
      if [ ${#REPO_LAGGING[@]} -gt 0 ]; then
        read -p "Proceed with '$dir_name' (not migrated on: $(lagging_sides))? [y/N] " ans
        skip_status="skipped: needs migration"
      else
        read -p "Proceed? [y/N] " ans
        skip_status="skipped: declined"
      fi
      case "$ans" in
        [yY][eE][sS]|[yY]) echo "Continuing..." ;;
        *)  echo "Skipping '$dir_name'."
            record_outcome "$dir_name" "$skip_status"
            echo; continue ;;
      esac
    else
      info_msg "Synchronizing '$source_dir' -> '$dest_dir'..."
    fi

    # run unison
    EXTRA_FLAGS=()
    if [ -n "$FORCE_SIDE" ]; then
      if [ "$FORCE_SIDE" = "local" ]; then
        EXTRA_FLAGS+=("-ignorearchives" "-force" "$source_dir")
      else
        EXTRA_FLAGS+=("-ignorearchives" "-force" "$dest_dir")
      fi
    fi
    # $UNISON is scoped to this invocation on both sides -- exported
    # for our own unison call, and carried to the responder inline by
    # -servercmd. Nothing persists in either machine's environment, rc files,
    # or sshd config. One computed value drives both, plus the two probe
    # channels below.
    SERVER_FLAGS=()
    [ -n "$REPO_SERVERCMD" ] && SERVER_FLAGS=("-servercmd" "$REPO_SERVERCMD")
    # Route ssh through the private-stderr wrapper (see
    # find_ssh_wrapper). Resolved once per run, before the loop.
    [ -n "$SSH_WRAPPER" ] && SERVER_FLAGS+=("-sshcmd" "$SSH_WRAPPER")
    run_unison_for_repo env UNISON="$REPO_UNISON_DIR" \
      unison vera-sync "${UNISON_FLAGS[@]}" "${EXTRA_FLAGS[@]}" \
      ${SERVER_FLAGS+"${SERVER_FLAGS[@]}"} \
      -sshargs -C "$source_dir" "$dest_dir"
    if [ "$LAST_UNISON_DRYRUN" = true ]; then
      record_outcome "$dir_name" "$(outcome_with_lagging dry-run)"
    elif [ "$LAST_UNISON_RC" -eq 0 ]; then
      record_outcome "$dir_name" "$(outcome_with_lagging ok)"
      # Rule 7: refresh cached canonical tuple from observed state.
      l_hash=$(capture_local_archive_hash "$REPO_UNISON_DIR")
      r_hash=""
      if [ "$SKIP_REMOTE_MOUNT_CHECK" = false ]; then
        if [ "$REPO_REMOTE_DICTATED" = true ]; then
          r_hash=$(capture_remote_archive_hash "$REMOTE_HOST" "$(remote_state_dir_expr "$REPO_REMOTE_STATE_NAME")")
        else
          r_hash=$(capture_remote_archive_hash "$REMOTE_HOST")
        fi
      fi
      write_cached_tuple "$dir_name" "$source_dir" "$dest_dir" "$local_unison_ver" "$l_hash" "$r_hash" || true
    else
      record_outcome "$dir_name" "fail rc=$LAST_UNISON_RC" "$LAST_UNISON_DIAG"
      ANY_FAILED=true
    fi
    echo
  else
    # local
    dest_dir="$BASE_DIR/$dir_name"

    # If it's an additional dir, create on SSD if needed
    if [[ " ${ADDITIONAL_DIRS[*]} " == *" $dir_name "* ]]; then
      # The SSD side is plain when it is not a symlink at all (a
      # directory, or nothing yet and created below). A symlink there is the
      # SSD's own container layout, or a broken one; neither is plain.
      if [ "$REPO_IS_CONTAINER" = true ] && [ ! -L "$dest_dir" ]; then
        warn_container_to_plain "$dir_name" "'$dest_dir' on the SSD"
      fi
      if [ ! -d "$dest_dir" ] && [ ! -L "$dest_dir" ]; then
        info_msg "Creating destination directory '$dest_dir'..."
        run_cmd_with_optional_sudo false mkdir -p "$dest_dir"
      fi
    else
      # If you expect a symlink for VeraCrypt, you can do that check here
      if [ ! -L "$dest_dir" ]; then
        warn_msg "Symbolic link '$dest_dir' does not exist. Skipping '$dir_name'."
        record_outcome "$dir_name" "skipped: symlink missing"
        echo
        continue
      fi
    fi

    if ! offer_migration_skip "$dir_name"; then
      echo
      continue
    fi

    if [ -n "$FORCE_SIDE" ]; then
      if [ "$FORCE_SIDE" = "local" ]; then
        win_label="local"
        win_path="$source_dir"
        lose_label="ssd"
        lose_path="$dest_dir"
      else
        win_label="ssd"
        win_path="$dest_dir"
        lose_label="local"
        lose_path="$source_dir"
      fi
      echo "FORCED SYNC"
      echo "  Winning side: $win_label ($win_path)"
      echo "  Losing side:  $lose_label ($lose_path)"
      echo "  Effect: all content present on $lose_label but not $win_label"
      echo "          will be DELETED. All content on $win_label will overwrite"
      echo "          $lose_label."
      echo "This cannot be undone."
      echo "Type the winning side keyword to confirm (or anything else to skip): "
      read -r ans
      if [ "$ans" != "$win_label" ]; then
        echo "Skipping '$dir_name'."
        record_outcome "$dir_name" "skipped: declined"
        echo
        continue
      fi
    elif [ "$INTERACTIVE_MODE" = true ]; then
      echo "Synchronizing local '$source_dir' -> '$dest_dir'..."
      # Under -i this is the container's one prompt; when a side is
      # not migrated it carries the question offer_migration_skip would ask.
      if [ ${#REPO_LAGGING[@]} -gt 0 ]; then
        read -p "Proceed with '$dir_name' (not migrated on: $(lagging_sides))? [y/N] " ans
        skip_status="skipped: needs migration"
      else
        read -p "Proceed? [y/N] " ans
        skip_status="skipped: declined"
      fi
      case "$ans" in
        [yY][eE][sS]|[yY]) echo "Continuing..." ;;
        *)  echo "Skipping '$dir_name'."
            record_outcome "$dir_name" "$skip_status"
            echo; continue ;;
      esac
    else
      info_msg "Synchronizing '$source_dir' -> '$dest_dir'..."
    fi

    EXTRA_FLAGS=()
    if [ -n "$FORCE_SIDE" ]; then
      if [ "$FORCE_SIDE" = "local" ]; then
        EXTRA_FLAGS+=("-ignorearchives" "-force" "$source_dir")
      else
        EXTRA_FLAGS+=("-ignorearchives" "-force" "$dest_dir")
      fi
    fi
    run_unison_for_repo env UNISON="$REPO_UNISON_DIR" \
      unison vera-sync "${UNISON_FLAGS[@]}" "${EXTRA_FLAGS[@]}" \
      "$source_dir" "$dest_dir"
    if [ "$LAST_UNISON_DRYRUN" = true ]; then
      record_outcome "$dir_name" "$(outcome_with_lagging dry-run)"
    elif [ "$LAST_UNISON_RC" -eq 0 ]; then
      record_outcome "$dir_name" "$(outcome_with_lagging ok)"
      # Rule 7: refresh cached canonical tuple from observed state.
      # Local SSD mode has no separate remote; remote_archive_hash stays empty.
      l_hash=$(capture_local_archive_hash "$REPO_UNISON_DIR")
      write_cached_tuple "$dir_name" "$source_dir" "$dest_dir" "$local_unison_ver" "$l_hash" "" || true
    else
      record_outcome "$dir_name" "fail rc=$LAST_UNISON_RC" "$LAST_UNISON_DIAG"
      ANY_FAILED=true
    fi
    echo
  fi
done

# Per-repository outcome summary. Printed unconditionally, even
# under -q, to give an at-a-glance recap after the dense unison output.
if [ ${#OUTCOME_NAMES[@]} -gt 0 ]; then
  echo
  echo "Per-repository outcomes:"
  maxlen=0
  for st in "${OUTCOME_STATUSES[@]}"; do
    [ "${#st}" -gt "$maxlen" ] && maxlen=${#st}
  done
  for i in "${!OUTCOME_NAMES[@]}"; do
    printf '  %-*s  %s\n' "$maxlen" "${OUTCOME_STATUSES[i]}" "${OUTCOME_NAMES[i]}"
    if [ -n "${OUTCOME_DIAGS[i]}" ]; then
      while IFS= read -r diag_line; do
        [ -n "$diag_line" ] && echo "      $diag_line"
      done <<< "${OUTCOME_DIAGS[i]}"
    fi
  done
fi

if [ ${#SKIPPED_REMOTE_UNMOUNTED[@]} -gt 0 ]; then
  # Always print, even under -q (Design Decision 3).
  echo "Skipped ${#SKIPPED_REMOTE_UNMOUNTED[@]} container(s) not mounted on remote: ${SKIPPED_REMOTE_UNMOUNTED[*]}"
fi

info_msg "Synchronization complete."

if [ "$ANY_FAILED" = true ]; then
  exit 1
fi

