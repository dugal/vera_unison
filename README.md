# vera_unison

## What it is

vera_unison is a set of macOS shell tools for keeping encrypted
home-directory data in sync between machines without trusting a cloud
service. A single `vera` command creates and mounts VeraCrypt
containers, syncs directories into them with Unison, and diagnoses or
smoke-tests the result. There are two ways to deploy it: with the
containers on a portable SSD that travels between machines, or with the
containers on a remote host that the local machine syncs to over SSH. It
is built for one operator working across a small number of machines who
wants offline, file-level encryption with deterministic, conflict-aware
sync.

## Requirements

- **macOS.** vera_unison uses macOS-only facilities -- `diskutil` to
  eject the SSD and `dscl` to canonicalize the home directory -- so it is
  not portable to Linux as written.
- **[VeraCrypt](https://veracrypt.fr)** -- the encryption engine,
  installed as a Homebrew cask.
- **[Unison](https://github.com/bcpierce00/unison)** -- the file
  synchronizer, installed automatically as a formula dependency.

## Install

```bash
brew install --cask veracrypt        # encryption engine (required)
brew install dugal/tap/vera-unison    # installs unison automatically
```

## Quickstart

The portable-SSD workflow, end to end:

```bash
# 1. Create a 5G encrypted container named 'mydata' (lands in ~/volume/)
vera create -s 5G mydata

# 2. Move ~/volume/mydata into your SSD's volume/ directory, then mount it
vera mount mySSD

# 3. Sync $HOME/mydata into the mounted container
vera sync mySSD

# 4. Unmount all containers and eject the SSD when done
vera unmount mySSD
```

To confirm your install works, run `vera selftest` -- a live-Unison sync smoke
on a throwaway disk image, no sudo required. To exercise the *whole* pipeline
(a real create -> mount -> sync -> unmount cycle over a throwaway encrypted
container), run `vera selftest --full` after `sudo -v` (it needs VeraCrypt,
macFUSE, and sudo; see "Verify your installation" below).

`vera --help` lists the subcommands; `vera <subcommand> --help` shows each
one's flags.

## Commands

| Subcommand | Description |
|---|---|
| `vera create` | Create a new VeraCrypt container of a given size and initialize a top-level directory |
| `vera mount` | Walk a `volume/` directory, prompt per container, mount each, and link `<base>/<name>` into the container |
| `vera unmount` | Unmount all containers under a base directory and optionally eject the SSD |
| `vera sync` | Discover mounted containers and sync `$HOME/<name>` into each, locally or over SSH |
| `vera diag` | Inspect vera sync's cached canonical tuple and on-disk Unison archives per side (read-only) |
| `vera selftest` | Live-Unison sync smoke: drive a real sync on a throwaway volume and assert the seeded ignores are honoured (isolated, idempotent, no sudo). `--full` runs the whole create/mount/sync/unmount pipeline over a real encrypted container (needs VeraCrypt + macFUSE + sudo) |

The flat names `vera-create`, `vera-mount`, `vera-unmount`, `vera-sync`,
`vera-diag`, and `vera-selftest` also work as thin compatibility shims
that route through `vera <subcommand>`.

## Usage

### Create a container

```bash
vera create -s 5G mydata
```

Creates a 5G VeraCrypt container named `mydata` in `~/volume/`, mounts
it briefly to initialize a `mydata/` top-level directory inside, then
unmounts. By default the container uses AES encryption, the `sha512`
hash, and an HFS+ filesystem (VeraCrypt's `--encryption`, `--hash`, and
`--filesystem` defaults for this tool).

Move the resulting container file (`~/volume/mydata`) to wherever it
will live -- the `volume/` directory of a portable SSD for the SSD
workflow, or its eventual home on a remote host for the SSH workflow.

---

vera_unison supports two principal workflows. Pick the one that matches
how you want your encrypted data to live.

### Workflow A: portable SSD as the encrypted vault

The SSD holds the container files. You plug it in, mount the
containers, sync `$HOME/<name>` into each one, then unmount and unplug
when done. The SSD travels between machines and is the canonical
replica.

The SSD must have a `volume/` directory at its root holding the
container files. After `vera mount` runs, each container is mounted at
`/Volumes/<SSD>/mount/<name>` and a convenience symlink is created at
`/Volumes/<SSD>/<name>` pointing into the container's top-level
directory. `vera sync` expects this layout.

```bash
vera mount mySSD          # walk /Volumes/mySSD/volume/, prompt per container
vera sync mySSD           # sync $HOME/<name> -> /Volumes/mySSD/<name> per container
vera unmount mySSD        # unmount all and eject
```

Variants:

```bash
vera unmount -i mySSD     # prompt before each unmount
vera unmount -n mySSD     # unmount but do not eject
```

If any container fails to unmount, the SSD is left mounted.

**Keep the SSD name stable.** Workflow A addresses the drive at
`/Volumes/<SSD>`, which macOS derives from the drive's volume name. Give
the SSD a unique, consistent name (Finder -> right-click -> Rename) and
avoid plugging in two drives with the same name at once -- otherwise macOS
appends an ordinal (`/Volumes/mySSD 1`), which `vera sync` refuses to sync
against. For a mount point that does not depend on the volume name, mount
by UUID (`diskutil info /Volumes/<SSD> | grep "Volume UUID"`).

### Workflow B: remote host over SSH

The container files live on a remote host. You separately mount them
on that host (vera_unison does not manage the remote side -- run
`veracrypt --mount` there, or script it over SSH). With matching mount
paths on both ends, `vera sync -r` pushes `$HOME/<name>` to the remote
mount point for each container that is currently mounted locally.

```bash
vera sync -r user@host    # sync $HOME/<name> -> user@host:<name> per container
```

Before each directory pair, `vera sync` ssh-probes the remote with
`veracrypt --text --list` and skips any container that is not currently
mounted there, warning per skip and printing an end-of-run summary. If
`veracrypt` is not on PATH on the remote at all, the run aborts with a
hard error; pass `-X` to bypass the check entirely when the remote
intentionally does not run veracrypt.

In remote mode, only containers whose container path is under
`/Users/`, `/home/`, or `/Volumes/Macintosh HD/` are synced by default;
pass `-a` to include all discovered containers regardless of container
path. If client and server Unison versions differ, pass `-A` so Unison
invokes the version-matched binary on the remote.

```bash
vera sync -a -r user@host       # include all containers
vera sync -A -r user@host       # mismatched unison versions
vera sync -X -r user@host       # bypass remote-mount-detection (remote has no veracrypt)
```

This workflow assumes the locally mounted containers are the same set
you want pushed remotely. The remote side must already have matching
containers mounted at compatible paths.

### Including extra directories

Both workflows support extra `$HOME/<dir>` paths beyond the discovered
containers, via repeatable `-d`:

```bash
vera sync -d notes -d dotfiles mySSD
vera sync -d notes -d dotfiles -r user@host
```

For local mode, the destination is created on the SSD if missing. For
remote mode, Unison creates it on the remote side if permissions allow.

In remote mode, `-d <name>` refuses to sync when remote `$HOME/<name>`
is a symlink AND `<name>` is NOT in the remote's currently-mounted
VeraCrypt container list. That sub-case typically means a
vera-mount-managed (`vera mount`) mount layer is currently unmounted, and a sync
would write into the mount-point host directory; those bytes would be
shadowed once the container is later mounted. The symlink probe does
NOT inspect the link target, so the refusal also fires on unrelated
user symlinks (e.g. a hand-made `ln -s ~/Documents/notes ~/notes`)
and on stale/dangling symlinks left over from decommissioned
containers. If your `-d` target on the remote is a real symlink that
you want vera sync to follow, either replace it with a plain
directory on the remote, or pass `-X` to bypass the remote-side check
entirely.

When the remote container IS currently mounted, `-d <name>` proceeds:
Unison resolves the remote symlink through to the decrypted directory
and merges content. This is the intended plain-dir-to-decrypted-layer
flow -- common when the local side is a dev environment without
VeraCrypt and the remote is a workstation that has it.

### Localhost mode (no SSD, no remote)

For testing or single-machine use, containers can live in `$HOME`
itself. Localhost mode is the default whenever no SSD name is given:
containers are read from `~/volume/` and mounted under
`~/mount/<name>`:

```bash
vera mount                # no SSD name -> use $HOME as base directory
vera unmount              # unmount only; no eject
```

(The v1.x `-l` flag is gone; omitting the SSD name means the same
thing.) There is no localhost mode for `vera sync` -- with no SSD and
no remote, there is no destination for it to sync to.

### Diagnostics: inspect cache vs on-disk state

`vera diag` reads what vera sync recorded after each successful sync
(at `~/.vera-sync/last-sync.<name>`) and compares it against the
actual `ar*` archive files in each side's resolved Unison
archive-dir. It is read-only -- it never invokes Unison or vera sync
-- and is safe to run at any time.

```bash
vera diag sync                       # all locally-mounted containers, local side only
vera diag sync personal              # one container
vera diag sync -r user@host          # add remote-side probe over SSH
vera diag sync --all -r user@host    # every container with a cached tuple, both sides
```

The output groups by container and ends with a findings line. "No
findings" is the healthy state; surfaced findings name the specific
drift (empty cached hash with archives present on disk, cached hash
not matching any on-disk archive, mismatched local/remote
Unison-dirs, etc.) with enough context to act on.

### Recovery: forced sync with an explicit winning side

When two roots were previously synced and one side was subsequently
wiped, Unison's archive will interpret the missing files as deletions
and propagate them back to the surviving side. `vera sync -F <side>`
is the recovery path; `<side>` names which side wins (overwrites the
other):

```bash
vera sync -F local mySSD             # SSD workflow, local overwrites SSD
vera sync -F ssd   mySSD             # SSD workflow, SSD overwrites local
vera sync -F local -r user@host      # SSH workflow, local overwrites remote
vera sync -F remote -r user@host     # SSH workflow, remote overwrites local
```

`-F` passes `-ignorearchives -force <winning_root>` to Unison and
prompts per volume with a FORCED SYNC block naming the winning side,
losing side, and the effect; the user must type the winning side
keyword (`local`, `remote`, or `ssd`) to proceed -- typing anything
else skips the volume. `-F` is incompatible with `-q` (quiet mode)
by design: the per-volume prompt cannot be suppressed. Use only
after one side has been wiped; this overwrites the losing side
unconditionally.

### Customizing the sync profile (`vera-sync.prf`)

`vera sync` drives Unison with its own managed profile, `vera-sync.prf`,
in your Unison directory (`~/.unison/vera-sync.prf`, or
`~/Library/Application Support/Unison/vera-sync.prf` on macOS machines
without a pre-existing `~/.unison/`). On the first run that finds this
file missing or empty, `vera sync` seeds it with a baseline set of
`ignore` directives:

```
# vera-sync managed profile (seeded once on first run; not modified afterward).
# You may add, remove, or change unison directives below; vera-sync will
# preserve any non-empty contents byte-for-byte.

ignore = Name .DS_Store
ignore = Name ._*
ignore = Name Thumbs.db
ignore = Name __MACOSX
ignore = Name .bash_history
ignore = Name .keychain
ignore = Name .unison
ignore = Name unison.log
ignore = Name .svn
ignore = Name .worktrees
```

This file is a **user extension point**. After it has been seeded, you
may add, remove, or change any Unison directives in it -- extra `ignore`
patterns, `ignorenot` exceptions, `perms`, `maxthreads`, or anything else
Unison's profile format accepts. `vera sync` only seeds the file when it
is missing or empty; any non-empty profile is preserved byte-for-byte on
every subsequent run, so your edits survive across syncs and across
upgrades. To reset to the seeded baseline, delete (or empty) the file and
run `vera sync` again.

### Verify your installation

`vera selftest` confirms a fresh install actually works before you trust
it with real data. It comes in two tiers.

**Default -- the sync smoke.** Drives a real `vera sync` run in SSD mode
against a throwaway disk image and asserts the seeded ignore patterns
(including `.worktrees`) are honoured while real content transfers.
VeraCrypt is mocked, so this needs no sudo and no encrypted container:

```bash
vera selftest             # run the live-unison sync smoke, then clean up
vera selftest --keep      # keep the scratch dir for inspection
```

It is fully isolated -- only synthetic scratch data is touched, your real
home and `~/.unison` are never read or modified -- idempotent across
repeated runs, and needs no sudo. It exits 0 on success.

**`--full` -- the whole-pipeline smoke.** Drives a real
`vera create` -> `vera mount` -> `vera sync` -> `vera unmount` cycle over
a throwaway ~10MB encrypted container in an isolated temp `$HOME`
(password supplied via `--stdin`). This is the tier that actually
exercises every command in the Quickstart, not just `sync`:

```bash
sudo -v                   # cache sudo credentials first
vera selftest --full      # real create/mount/sync/unmount cycle
```

It needs VeraCrypt, macFUSE, and non-interactive sudo (mount and unmount
run VeraCrypt under sudo). When any of those is unavailable it **skips
cleanly (exit 0)** with a message rather than failing -- so it is safe to
run in a bare `brew install` container, where the default sync smoke
remains the meaningful check. Like the default tier it is fully isolated
and cleans up on exit (`--keep` retains the scratch dir).

**Non-interactive passwords.** `vera create --stdin` and
`vera mount --stdin` read the container password from stdin (one line)
instead of prompting, forwarding it to VeraCrypt via `--stdin` so it never
appears in `ps` output or the `-D`/`-E` debug echo. `$VERA_PASSWORD` is an
environment fallback. These are what let `--full` run unattended; the
default for both commands remains an interactive prompt.

## Behavior notes

`vera sync` is deliberately conservative: when a layout is ambiguous or a
side looks wiped, it refuses or skips rather than risk destroying data.
The cases you may hit:

- **Remote container not mounted (`vera sync -r`).** Before each pair,
  `vera sync` probes the remote with `veracrypt --text --list` and skips
  any container that is not currently mounted there. An unmounted
  container looks like an empty directory to Unison, which would otherwise
  mirror "empty" back and delete your local copy. If the remote has no
  `veracrypt` on PATH at all, the run aborts. Pass `-X` to bypass when the
  remote intentionally does not run VeraCrypt.
- **`-d` into an unmounted remote mount layer.** `vera sync -d <name>`
  refuses when remote `$HOME/<name>` is a symlink and `<name>` is not in
  the remote's currently-mounted container list -- writing there would land
  bytes in the mount-point host directory that get shadowed once the
  container is mounted. The probe does not inspect the link target, so it
  also fires on unrelated or stale symlinks. Replace the remote symlink
  with a plain directory, or pass `-X`. When the container *is* mounted,
  `-d <name>` proceeds and merges into the decrypted layer.
- **Ordinal-drifted SSD mount.** If the SSD remounted as `/Volumes/<SSD> 1`
  (a macOS duplicate-name suffix), `vera sync` hard-refuses rather than
  sync against a stale mount. Eject and remount cleanly, or run
  `vera unmount` first.
- **Forced recovery is explicit.** `vera sync -F <side>` overwrites the
  losing side unconditionally and makes you type the winning-side keyword
  at a per-volume prompt; it cannot run under `-q`. Use it only after one
  side has been wiped (see "Recovery" above).

## What's changed

See [CHANGELOG.md](CHANGELOG.md) for the release history.

## License

Released under the [MIT License](LICENSE). Copyright (c) 2026 dougtech.
