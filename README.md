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

**Upgrading with existing containers?** Their Unison archives -- a plaintext
index of every synced path -- are still in `~/.unison`, outside encryption.
Once per machine that syncs, with the containers mounted, run
`vera migrate-state --dry-run` and then `vera migrate-state` to move them
inside. Until you do, `vera sync` keeps working and warns per container. See
"Relocating Unison state into the container" below.

## Commands

| Subcommand | Description |
|---|---|
| `vera create` | Create a new VeraCrypt container of a given size and initialize its top-level directory and `.unison` state directory |
| `vera mount` | Walk a `volume/` directory, prompt per container, mount each, link `<base>/<name>` into the container, and make sure the container has its `.unison` state directory |
| `vera unmount` | Unmount all containers under a base directory and optionally eject the SSD |
| `vera sync` | Discover mounted containers and sync `$HOME/<name>` into each, locally or over SSH |
| `vera diag` | Read-only diagnostics: `sync` inspects vera sync's cached canonical tuple against on-disk Unison archives per side; `profile` reports which baseline ignore patterns and preferences a profile is missing |
| `vera migrate-state` | Move each mounted container's Unison archives out of the plaintext Unison directory and into the container's own state directory; run once on every machine that syncs (see "Relocating Unison state into the container") |
| `vera selftest` | Live-Unison sync smoke: drive a real sync on a throwaway volume and assert the seeded ignores are honoured (isolated, idempotent, no sudo). `--full` runs the whole create/mount/sync/unmount pipeline over a real encrypted container (needs VeraCrypt + macFUSE + sudo) |

The flat names `vera-create`, `vera-mount`, `vera-unmount`, `vera-sync`,
`vera-diag`, and `vera-selftest` also work as thin compatibility shims
that route through `vera <subcommand>`. `vera migrate-state` is newer than
the shims and has no flat name.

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
vera diag profile                    # which baseline entries each profile is missing
```

The output groups by container and ends with a findings line. "No
findings" is the healthy state; surfaced findings name the specific
drift (empty cached hash with archives present on disk, cached hash
not matching any on-disk archive, mismatched local/remote
Unison-dirs, etc.) with enough context to act on.

`vera diag sync` also reports each container's placement: `relocated`,
`legacy` (not migrated yet, so `vera sync` warns), or migration in progress
(`vera sync` skips it). Placement is read from the archives themselves, so it
works on a machine that only ever receives syncs and so keeps no sync
records; there the cache comparisons are skipped. `vera diag profile` compares the global seed template and each mounted
container's `vera-sync.prf` against the current baseline and prints the
exact lines a profile is missing. It writes nothing and always exits 0, and
an unmounted container is reported as unreadable rather than clean.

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
#
# The BEGIN/END markers delimit what vera-sync considers its own baseline.
# Nothing rewrites them today; `vera diag profile` reads the baseline to
# report what a profile is missing, and never writes.

# BEGIN vera-sync managed section: baseline-prefs
log = false
# END vera-sync managed section: baseline-prefs

# BEGIN vera-sync managed section: baseline-ignores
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
ignore = Name .venv*
ignore = Name node_modules
ignore = Name __pycache__
ignore = Name *.pyc
ignore = Name .git
# END vera-sync managed section: baseline-ignores
```

`log = false` is there because Unison's logging defaults to **on** and
writes `unison.log` into your Unison directory -- a plaintext,
full-path record of everything it moved, sitting outside the encrypted
container and outliving the mount. The ignore patterns cover
regenerable machine-specific state: a virtualenv hardcodes absolute
paths and links a specific interpreter build, and bytecode carries an
interpreter-version magic number, so copying either produces something
that fails on the far side while looking intact. `__pycache__` and
`*.pyc` are both listed because neither covers the other --
`__pycache__` alone still copies a loose `.pyc` sitting beside its
source, and `*.pyc` alone still copies an empty `__pycache__`
directory.

This file is a **user extension point**. After it has been seeded, you
may add, remove, or change any Unison directives in it -- extra `ignore`
patterns, `ignorenot` exceptions, `perms`, `maxthreads`, or anything else
Unison's profile format accepts. `vera sync` only seeds the file when it
is missing or empty; any non-empty profile is preserved byte-for-byte on
every subsequent run, so your edits survive across syncs and across
upgrades. To reset to the seeded baseline, delete (or empty) the file and
run `vera sync` again.

The BEGIN/END comments mark the region `vera sync` seeded. Nothing reads
them back today -- they are there so a future version can update its own
baseline without having to guess which lines it wrote and which you did.
Editing inside the markers is fine; they are ordinary Unison comments.

#### If you already have a profile, the new baseline did NOT reach you

`vera sync` seeds this file **once** and then never touches it. That is
the guarantee that makes it a safe place for your own settings, but it
has a consequence worth stating plainly: when a new release adds to the
baseline, your existing profile does not get the addition. You have to
add it yourself.

To see exactly what your profiles are missing:

```bash
vera diag profile          # the seed template, plus every container's own profile
vera diag profile -r       # only the profiles that need attention
```

It prints the precise lines to paste. It is strictly read-only -- it
never edits a profile, never creates a directory, and always exits 0;
nothing in `vera sync` depends on it.

Two details it is careful about. It reports a pattern as missing rather
than guessing that something you wrote covers it, so an occasional
false alarm you can dismiss is possible -- but it will not tell you a
pattern is present when it is not. And it reports a container it cannot
read (because the container is not mounted) as unreadable rather than as
clean; mount it and re-run to check it.

**Which machines need the edit.** This is per *role*, not per machine
pair. The action log is written by the side that **initiates** the sync,
so every machine you ever run `vera sync` from needs the edit --
which in a hub topology is several machines, while a node that only ever
receives syncs needs nothing. The ignore patterns likewise take effect
from the initiating side's profile.

**The old log is not deleted for you.** `log = false` stops new writes;
it does not remove what is already there. On each initiating machine:

```bash
ls -l ~/.unison/unison.log          # see how much is there first
rm ~/.unison/unison.log
```

On macOS, deleting it does **not** immediately remove the plaintext from
local APFS snapshots -- those typically hold it for around 24 hours. If
that matters to you, either wait for the snapshots to rotate or remove
them explicitly with `tmutil deletelocalsnapshots <timestamp>`, noting
that doing so gives up your local undo window. Whether your Time Machine
destination also retains a copy is unestablished; if it does, the
retention is Time Machine's own policy rather than 24 hours.

### Syncing a directory derived from git

`.git` is in the baseline ignore list, which prevents the worst outcome
but does **not** make it safe to file-sync a repository. Read this
before pointing `vera sync` at anything derived from a git checkout.

**Why `.git` is excluded.** Letting Unison sync `.git` is wrong in every
topology, not just risky in some. The object store merges silently in
both directions while refs, the index and the reflogs conflict and never
converge -- so each side ends up holding the other's commit as an
unreachable dangling object, and `git fsck` still exits 0. There is no
configuration that makes it work.

**Limit 1: this prevents corruption, not data loss.** Excluding `.git`
stops the object store from being mangled. It does nothing about the
real hazard, which is syncing a working tree at all. If a directory
under `vera sync` is a git working tree and git is used on **both**
machines, each side has its own independent `.git` at its own HEAD, so
synced files show up as unexpected modifications or untracked files. The
two ways out are both bad. Commit on both sides and the histories
diverge permanently, with duplicated content that can never merge
because the duplicate commits share no ancestry. Or clean up on one side
with `git checkout .`, `git reset --hard`, or `git clean -fd` -- and
that reversion propagates to the other machine on the next sync, because
`vera sync` always runs Unison with `-auto`. The second is muscle memory;
it is what anyone does on seeing unexpected changes. In testing, a
single `git clean -fd` on one side deleted a *committed* file from the
other machine's working tree, with no prompt.

**Limit 2: bare repositories get no protection at all.** A bare repo has
no `.git` component for the pattern to match, so `bare.git/` -- and any
suffix-less equivalent -- syncs in full, with the same corruption
mechanism and no working tree to cushion it.

**The recommendation.** Do not file-sync repositories that are used on
more than one machine. Exclude the repository directory in your profile
and move changes through a git remote instead:

```
ignore = BelowPath projects/myrepo
```

Note the object of exclusion is the **repository directory**, not its
`.git`. Excluding only the `.git` is the hazardous case above, just
spelled differently.

**The one case that is genuinely fine, with two caveats.** Backing up a
directory for read-only use is safe: the destination is cold storage,
never edited, and git is never run there. But be clear about what you
are relying on.

1. **Read-only is a convention you maintain, not a mode `vera sync`
   provides.** Sync is bidirectional and always passes `-auto`, so an
   accidental edit or deletion at the "backup" propagates back and
   destroys the original. Unison has one-way primitives; `vera sync`
   does not currently expose them.
2. **This is not a backup of a repository.** With `.git` excluded, what
   reaches the destination is one checked-out state -- no history,
   branches, tags, stash, or reflog. If you need the repository backed
   up, use `git bundle`, a remote, or exclude the tree and back it up by
   other means.

### Relocating Unison state into the container

Unison keeps an *archive* per replica pair: a complete index of every path it
has seen, with filenames in the clear. By default it lives in your Unison
directory (`~/.unison`), which is outside the encrypted container and survives
unmounting -- so `strings` on one archive file recovers the entire file list of
a container that is otherwise sealed. The same directory holds Unison's backup
copies of replaced files, which are file *contents*, not just names.

Unison cannot run without archives. The fix is to move them inside the
container, which `vera sync` supports per container:

```
~/volume/mydata                        the container file
~/mount/mydata/mydata                  what gets synced (the replica root)
~/mount/mydata/.unison                 Unison's state for this container
~/mount/mydata/.unison/ar*, fp*            the archives
~/mount/mydata/.unison/backup/             replaced-file backups
~/mount/mydata/.unison/vera-sync.prf       this container's own profile
~/mydata -> ~/mount/mydata/mydata      the mount symlink vera already makes
```

The state directory is a **sibling** of the directory that gets synced, not
inside it, so Unison never walks into it: it cannot copy itself to the other
side, and `vera sync -F` cannot reach it either. It is reachable as
`~/<name>/../.unison` through the mount symlink, which means only the
container *name* has to match across your machines -- usernames, `/Users` vs
`/home`, and different mount directories do not have to.

**Every container has the directory; it is relocated once its archives are
in it.** `vera create` makes `.unison` for a new container, and `vera mount`
makes it for every container it mounts, so the directory itself is always
there and starts empty. `vera sync` decides placement **separately for each
side** of a sync: a side uses the container's state directory once that holds
an archive (`ar*`), and its usual Unison directory (`~/.unison`) otherwise. A
container's first sync -- no earlier sync on record -- goes straight into the
state directory, so a new container never touches `~/.unison` at all.

#### Migrating existing containers

An existing container's archives stay in `~/.unison` until you move them with
`vera migrate-state`. Run it once on **every machine that syncs**, with the
containers mounted:

```bash
vera migrate-state --dry-run     # show what would move; changes nothing
vera migrate-state               # move it, confirming per container
```

It walks every mounted container under `$HOME` (`-c <name>`, repeatable,
narrows the run; `--yes` skips the confirmations; a container that is not
mounted is skipped and named). It finds a container's archives by reading the
roots recorded at the top of each `ar*` file -- it never runs Unison -- so one
run moves all of a container's archive sets: both local archives of an SSD
pair, one per remote machine, and any left over from earlier pairings. Each
`fp*` moves with its `ar*`. An archive it cannot positively tie to a
container's current location is listed as `left in place` and not touched.
SSD mode needs no separate run: `vera sync mySSD` keeps both archives of the
pair in the home-side container, which is where the verb puts them.

One pairing is deliberately left where it is: a container on this machine
that another machine syncs into from a plain directory with `vera sync -d`
(say a cloud-storage folder on a laptop, synced into a container here). The
machine that starts those syncs only points this one at the container's state
directory when its own side is a container too, so moving that archive would
make the next sync from there fail with Unison's *"inconsistent state"*. Such
an archive is listed as `left in place`, naming the other machine's root, and
the container's other archives still move. This is temporary: a later release
lets `vera sync` handle that pairing, and `vera migrate-state` will then move
it.

It creates a missing state directory, and leaves `~/.unison/vera-sync.prf`
alone: `vera sync` seeds the container's own profile from it on the next run,
so your customizations come along. If you have set a `backupdir`, move its
contents yourself, or accept starting fresh.

The move is staged. Files are copied into `<state>/.migrate-staging`,
compared, renamed into place, and only then removed from `~/.unison`. If a run
is interrupted, run it again and it finishes. Until it does, `vera sync` skips
that container -- `skipped: migration in progress`, or
`skipped: remote migration in progress` when the unfinished run is on the far
machine -- so no sync ever sees half a pair.

**Order across machines.** Migrate the machine you sync from, then each
machine it syncs to, then sync:

1. On the initiator, `vera migrate-state`. Under `Peers still to migrate` it
   lists every remote machine that holds the other side of a pair it moved.
2. On each of those machines, `vera migrate-state`.
3. Sync as usual, and confirm the placement of both sides:

   ```bash
   vera diag sync -r user@host | grep placement
   # placement   relocated (in container, above the replica root)
   ```

Any other order is safe too. Each side's archive is independent, so a sync
where only one side has migrated still works. `vera sync` warns at the top of
that container's sync, naming each side still on its plaintext Unison
directory and `vera migrate-state`, and on a terminal asks
`Skip '<name>' until it is migrated? [y/N]` -- Enter syncs. Under `-i` the
question is folded into the usual prompt, and when input is not a terminal
there is no question. The end-of-run summary marks the container
`ok (needs migration: <sides>)`, for example
`ok (needs migration: local, user@host)`, and a skip is recorded as
`skipped: needs migration` without making the exit status non-zero. A future
major release will refuse a side that is not migrated instead of warning, so
migrate every machine before then.

**Clean up the residue.** `vera migrate-state` unlinks what it moved; it does
not overwrite the blocks, and FileVault is the control for that layer. On
macOS, deleting also does **not** immediately remove the plaintext from local
APFS snapshots -- those typically hold it for around 24 hours. Either wait for
them to rotate, or list them with `tmutil listlocalsnapshots /` and remove
them with `sudo tmutil deletelocalsnapshots <timestamp>`, noting that doing so
gives up your local undo window. Whether your Time Machine destination also
retains a copy is unestablished; if it does, the retention is Time Machine's
own policy rather than 24 hours.

Do not delete `~/.unison` wholesale afterwards: it still holds the archives
for `-d` directories, anything the verb listed as `left in place`, and your
seed template.

#### Three things that go wrong

1. **Pointing Unison at an empty archive directory is equivalent to deleting
   the archives.** With no archive, a file present on one side and absent on
   the other is indistinguishable from a new file, so deletions come back and
   conflicts appear across the whole tree. That is why `vera sync` never
   points a side at an empty state directory once the container has synced
   before -- it falls back to `~/.unison` and warns -- and why the move is
   `vera migrate-state`'s job rather than a hand `mv`.

   A related signal: if Unison greets the next run with *"No archive files
   were found for these roots"* on a container that has synced before, it did
   not find the archive for this pair -- typically because files were moved
   by hand, or the wrong ones. That warning is normal on a genuine first sync
   and is a red flag after a migration. Answer `q` and run
   `vera diag sync` before letting it proceed. `vera sync` cannot catch this
   one itself: it asks whether *any* archive is in the state directory, not
   whether *this pair's* is.

2. **Every machine has to be migrated, each by itself.** The side that starts
   the sync tells the other side where its state lives, inline on the Unison
   command, so there is nothing to configure on the far machine -- but it does
   so only once the far machine's archives are in its state directory, and
   only `vera migrate-state` run *on that machine* puts them there. In a hub
   topology this is per node, not per pair.

3. **An unmounted container's mount point is an ordinary writable
   directory.** Here that fails safe rather than silently: with the container
   unmounted, `~/<name>` is a dangling symlink, so the state path does not
   exist and cannot be created -- nothing is written in the clear, and
   `vera migrate-state` skips the container. It stays worth knowing if you
   point `backupdir` or `logfile` somewhere by hand.

#### The log and the backups are placed separately

Relocating the state directory moves the archives and -- because Unison's
default backup location is inside it -- the backups too. The log is a separate
setting. Logging is off in the seeded baseline (`log = false`); if you turn it
back on without also pointing `logfile` inside the container, you have
reinstated exactly the plaintext record the baseline exists to avoid.

`vera sync` warns, naming the path, when `UNISONBACKUPDIR`, `backupdir` or
`logfile` resolves outside the container. It is a warning, not a refusal --
they are your settings -- and relative values resolve against the state
directory, so `backupdir = backups` stays inside and does not warn.

#### Extra directories (`-d`) keep plaintext state

A `-d` directory is a plain directory in your home, not a container, so there
is nowhere inside encryption to put its state and it keeps using `~/.unison`.
A plaintext index of plaintext content is not a leak of encrypted content, but
it does mean the policy is per directory rather than global, and that Unison's
log -- if you re-enable it -- is in the clear for those runs.

### Verify your installation

`vera selftest` confirms a fresh install actually works before you trust
it with real data. It comes in two tiers.

**Default -- the sync smoke.** Drives a real `vera sync` run in SSD mode
against a throwaway disk image and asserts the seeded ignore patterns
(including `.worktrees`, `.git`, `.venv*`, `node_modules`, `__pycache__` and
`*.pyc`) are honoured while real content transfers, and that no `unison.log`
is written.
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

## What vera_unison leaves outside the containers

The encryption is VeraCrypt's and the transport is SSH; both are sound. What
this section is about is the sync machinery's own bookkeeping, which can
describe encrypted content in the clear and outlive the mount.

**The threat this addresses:** someone who can read a disk while your
containers are *unmounted* -- a lost or stolen laptop, an unencrypted backup,
a forensic image, a compromised account that can read your home directory.
**Not addressed:** anyone present while a container is mounted (the plaintext
is then just the plaintext), network observers (everything runs over SSH;
peer, timing and volume remain visible), and deleted-but-not-overwritten
blocks on disk. For that last one, use whole-disk encryption (FileVault); it
is the right control for that layer and this project is not.

### Think in roles, not "local and remote"

What a machine accumulates depends on the **role it plays in a given sync**,
and the same machine can play different roles for different peers:

- **Initiator** -- the machine where you run `vera sync`. In SSD mode and
  localhost mode this is the only machine involved.
- **Responder** -- the machine `vera sync -r user@host` reaches over SSH. It
  never runs vera itself during the sync.
- **Hub** -- a machine that is a responder for one peer and an initiator
  toward another. It carries the union of both, for every peer it has.

| Artifact | Initiator | Responder | What it reveals | With this version |
|---|---|---|---|---|
| Unison archives (`ar*`, `fp*`) | yes | yes | Every path, size and mtime in the container: a plaintext file index | Inside the container once that container is relocated |
| Unison backups (only if you set `backup`) | yes | yes | Contents of replaced files | Inside the container with the archives, unless `backupdir` points elsewhere (`vera sync` warns) |
| `unison.log` | yes | no | Every sync action, with full paths | Off in the seeded baseline (`log = false`) |
| `vera-sync.prf` | yes | no | Your ignore rules -- and any `ignore = Path {...}` line Unison appended when you pressed `I` at a prompt | Per-container copy inside the container once relocated |
| `~/.vera-sync/last-sync.*` | yes | no | Container names, the last target each synced with (SSD path or peer user/host/port), last-sync times | Unchanged, and not moved by `vera migrate-state` (used by `vera sync` and `vera diag sync`; see "What stays, by design") |
| `~/volume/<name>` | yes | yes | Container names, exact sizes, mtimes | Unchanged -- the file *is* the container |
| `~/mount/<name>`, `~/<name>` | yes | yes | Container names | Unchanged -- the layout contract |
| Shell history | yes | no | Your `vera` invocations | Not vera's to manage |

A row reading "yes" for a responder means *only* if that machine holds the
corresponding replica; a responder also holds whatever its own role as an
initiator adds, which is the hub case below.

### What to do, per role

**On every initiator:**

1. Make sure logging is off. A profile seeded by an older version does not
   have `log = false`; `vera diag profile` names what yours is missing. Then
   delete the old log -- see "If you already have a profile" above.
2. Relocate each container's Unison state into the container with
   `vera migrate-state` -- see "Relocating Unison state into the container"
   above.
3. Check the old plaintext `~/.unison/vera-sync.prf` for `ignore = Path {...}`
   lines. Unison writes one each time you press `I` (ignore this path) at a
   reconciliation prompt, and each names a real path inside a container.
   Relocation stops new ones landing there, because the append goes to the
   in-container profile from then on, but it does not remove lines already
   written. Moving them into the container's own profile and deleting them
   from the plaintext copy is manual:

   ```bash
   grep -n '^ignore = Path' ~/.unison/vera-sync.prf
   ```

**On every responder:** the archives are the residue. Run
`vera migrate-state` on the responder itself; that is the only thing that
moves its archives. A responder's Unison state is then placed **by whichever
machine initiates against it** -- the initiator checks the responder's state
directory and, once the archives are there, passes that location on the
Unison command line, whether or not the initiator has migrated its own side.
Until you migrate it, the responder keeps using its plaintext Unison directory
and `vera sync` on the initiator warns, naming the host. Its owner has no
setting on the responder that enforces this: an initiator running a version
older than v2.3.0 does not check, and dictates the in-container location only
when it has migrated itself.

**On a hub:** both of the above, once per peer relationship. A hub is usually
the machine with the most residue, and often not the one you think of as at
risk.

### A worked hub example

A laptop syncs to a desktop, and the desktop syncs on to an always-on mini:

```
laptop  --vera sync -r-->  desktop  --vera sync -r-->  mini
(initiator)               (hub)                        (responder)
```

- **Laptop (initiator):** log, profile, `~/.vera-sync` cache, and archives
  for the laptop-desktop pair. Needs `log = false`, relocation, and the
  `ignore = Path` check.
- **Desktop (hub):** responder archives for the laptop pair *and* initiator
  log, profile, cache and archives for the desktop-mini pair. Needs
  everything the laptop needs. One `vera migrate-state` run on the desktop
  moves both sets -- its responder archives for the laptop pair and its
  initiator archives for the mini pair -- because the verb works per
  container, not per pair.
- **Mini (responder):** archives only -- no log, no profile, no cache. Needs
  no logging change at all, but still needs its own `vera migrate-state`
  run; the desktop then tells it to use them.

Measured on a real deployment of this shape before relocation, the hub held
the largest archive footprint of the three, and the pure responder held
archives and nothing else -- which is the point: securing only the laptop
secures the least-affected machine.

### What stays, by design

- **Container files, mount points and mount symlinks** reveal container
  *names*. That is the layout every command depends on; choose names that are
  not topic-revealing if this matters to you.
- **`~/.vera-sync/last-sync.*`** names containers and the target each one
  last synced with. `vera migrate-state` does not move it. It is small, and
  `vera sync` uses it, together with the archives themselves, to tell a
  container that has never synced from one that has not been migrated yet.
  A container counts as previously synced if it has a record, or if an
  archive in the plaintext Unison directory names it, so losing the record
  does not send an un-migrated container to an empty state directory.
  Deleting it is still not useful: `vera diag sync` loses its history, and
  the container names are also in `~/volume`. It holds only the most recent target, so a container
  that alternates between an SSD and a remote machine reports "Sync target
  ... differs from the last recorded sync" on every switch; that is
  expected. A future release is planned to move it into the container, one
  record per target.
- **`-d` directories** are plain directories, not containers, so their Unison
  state stays in `~/.unison` (see "Extra directories" above).
- **Operating-system caches** -- macOS QuickLook thumbnails, Spotlight, APFS
  local snapshots, Time Machine -- can retain what you viewed or deleted from
  a mounted container. They are outside vera's control. Local snapshots
  typically hold deleted files for around 24 hours; whether a Time Machine
  destination does is down to Time Machine's own retention.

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
- **`Fatal error: exception Sys_blocked_io` on `vera sync -r` (before
  v2.2.0).** Before v2.2.0, a large change listing -- typically a
  first sync, or after a backlog -- could kill `vera sync -r` mid-listing with
  this error. The cause was ssh, not your data: OpenSSH switches a
  non-terminal stderr to non-blocking mode, and on the old wiring that stderr
  was the same pipe as Unison's output, so a fast burst of output failed
  instead of waiting. `vera sync -r` now gives ssh a stderr of its own. If you
  see the error on an older version, `vera sync -q` avoids it by suppressing
  the listing.
- **Un-migrated Unison state.** A container whose archives are still in the
  plaintext Unison directory, on either side, syncs as before against those
  archives. `vera sync` warns, naming the side and `vera migrate-state`, offers
  to skip it, and marks it `ok (needs migration: <sides>)` in the summary.
  It does not point a side at an empty state directory, because syncing
  against an empty archive would resurrect deletions across the whole tree.
  It skips the container, exiting non-zero, in two cases only: a
  `vera migrate-state` run on it is unfinished on either side
  (`skipped: migration in progress`, `skipped: remote migration in
  progress`) -- re-run `vera migrate-state -c <name>` there -- or it cannot
  read where the far machine keeps that container's archives
  (`skipped: remote state probe failed`), where guessing could point the far
  side at an empty archive. `-X` skips the far-side checks. See "Relocating
  Unison state into the container".
- **Forced recovery is explicit.** `vera sync -F <side>` overwrites the
  losing side unconditionally and makes you type the winning-side keyword
  at a per-volume prompt; it cannot run under `-q`. Use it only after one
  side has been wiped (see "Recovery" above).

## What's changed

See [CHANGELOG.md](CHANGELOG.md) for the release history.

## License

Released under the [MIT License](LICENSE). Copyright (c) 2026 dougtech.
