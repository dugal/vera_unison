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

Syncing a container with a copy of it on an SSD, end to end:

```bash
# 1. Create a 5G encrypted container named 'mydata' (lands in ~/volume/)
vera create -s 5G mydata

# 2. Copy the container file to your SSD's volume/ directory
mkdir -p /Volumes/mySSD/volume
cp ~/volume/mydata /Volumes/mySSD/volume/

# 3. Mount the local copy, then the SSD copy
vera mount
vera mount mySSD

# 4. Put a file into the local container
echo hello > ~/mydata/hello.txt

# 5. Sync the local container with the SSD copy
#    (Unison lists the new file, then asks "Proceed with propagating
#    updates?"; answer y)
vera sync mySSD

# 6. Check that the file reached the SSD copy
cat /Volumes/mySSD/mydata/hello.txt     # prints: hello

# 7. Unmount the SSD's containers and eject the SSD
vera unmount mySSD
```

Both copies open with the same password: a copied container keeps its
header. `vera unmount mySSD` dismounts every container mounted from the SSD
and then ejects it, unless a dismount fails, you declined one under `-i`, or
you passed `-n`; the local copy stays mounted, and `vera unmount` with no SSD
name dismounts it. Another Mac joins the same way: copy the container file
from the SSD into that Mac's `~/volume/`, then mount both copies there.

To confirm your install works before you trust it with real data, see
"Verify your installation" just below. `vera --help` lists the subcommands;
`vera <subcommand> --help` shows each one's flags.

**Upgrading from an earlier version?** Your Unison archives -- a plaintext
index of every synced path -- may still be in `~/.unison`, outside
encryption. Upgrade every machine first. Then, on each machine that syncs,
create a state vault once if you sync plain directories with `-d`
(`vera create --vault`, then `vera mount`), and with everything mounted run
`vera migrate-state --dry-run`, `vera migrate-state`, and `vera clean`.
Until you do, `vera sync` keeps working and warns. See "Where Unison keeps
its state" and "Cleaning up: `vera clean`" below.

## Verify your installation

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

## Commands

| Subcommand | Description |
|---|---|
| `vera create` | Create a new VeraCrypt container of a given size and initialize its top-level directory and `.unison` state directory. `--vault` creates this machine's state vault instead (see "The state vault") |
| `vera mount` | Walk a `volume/` directory, prompt per container, mount each, link `<base>/<name>` into the container, and make sure the container has its `.unison` state directory |
| `vera unmount` | Unmount all containers under a base directory and optionally eject the SSD |
| `vera sync` | Discover mounted containers and sync `$HOME/<name>` into each, locally or over SSH |
| `vera diag` | Read-only diagnostics: `sync` inspects vera sync's cached canonical tuple against on-disk Unison archives per side; `profile` reports which baseline ignore patterns and preferences a profile is missing |
| `vera migrate-state` | Move Unison archives out of the plaintext Unison directory: each mounted container's into its own state directory, and plain (`-d`) directories' into the state vault; run once on every machine that syncs (see "Upgrading: `vera migrate-state`") |
| `vera clean` | Remove vera's own leftover plaintext Unison files on this machine: deletes only state Unison will never read again, after one confirmation, and moves live `-d` archives into the state vault (see "Cleaning up: `vera clean`") |
| `vera selftest` | Live-Unison sync smoke: drive a real sync on a throwaway volume and assert the seeded ignores are honoured (isolated, idempotent, no sudo). `--full` runs the whole create/mount/sync/unmount pipeline over a real encrypted container (needs VeraCrypt + macFUSE + sudo) |

The flat names `vera-create`, `vera-mount`, `vera-unmount`, `vera-sync`,
`vera-diag`, and `vera-selftest` also work as thin compatibility shims
that route through `vera <subcommand>`. `vera migrate-state` and
`vera clean` are newer than the shims and have no flat names.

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

`vera sync` syncs with one of two kinds of remote: an SSD attached to this
Mac, or another machine over SSH. Pick the one that matches how you want your
encrypted data to live.

### Syncing with an SSD

Each container exists twice: a copy on this Mac (in `~/volume/`) and a copy
on the SSD (in its `volume/`). You plug the SSD in, mount both copies, sync
each local container with its SSD copy, then unmount the SSD's containers
and unplug it. The SSD travels between machines and carries the shared
replica; every Mac that syncs with it has its own copy of each container.

The SSD must have a `volume/` directory at its root holding the
container files. After `vera mount` runs, each container is mounted at
`/Volumes/<SSD>/mount/<name>` and a convenience symlink is created at
`/Volumes/<SSD>/<name>` pointing into the container's top-level
directory. `vera sync` expects this layout.

```bash
vera mount mySSD          # walk /Volumes/mySSD/volume/, prompt per container
vera sync mySSD           # sync $HOME/<name> <-> /Volumes/mySSD/<name> per container
vera unmount mySSD        # unmount the SSD's containers and eject
```

Variants:

```bash
vera unmount -i mySSD     # prompt before each unmount
vera unmount -n mySSD     # unmount but do not eject
```

The SSD is ejected only when every container mounted from it came down: if a
dismount fails, or you decline one under `-i`, the SSD is left mounted.

**Keep the SSD name stable.** `vera` addresses the drive at
`/Volumes/<SSD>`, which macOS derives from the drive's volume name. Give
the SSD a unique, consistent name (Finder -> right-click -> Rename) and
avoid plugging in two drives with the same name at once -- otherwise macOS
appends an ordinal (`/Volumes/mySSD 1`), which `vera sync` refuses to sync
against. For a mount point that does not depend on the volume name, mount
by UUID (`diskutil info /Volumes/<SSD> | grep "Volume UUID"`).

### Syncing with another machine over SSH

Each container exists on both machines. Mount it on the other machine
yourself, with `vera mount` run there (`vera sync` never mounts anything on
the remote). With the same container names on both ends, `vera sync -r`
syncs `$HOME/<name>` with the remote's `$HOME/<name>` for each container
that is currently mounted locally.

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

`-d <name>` may name a plain directory or a mounted container on either
side; what is actually at `$HOME/<name>` on each side decides how it is
treated. A plain directory into a mounted container on the remote is the
intended way to sync a machine without VeraCrypt (a dev environment, a
cloud-storage folder) into one that has it.

A plain directory's Unison state is a plaintext index of its files. With a
state vault on the machine, that index is kept inside the vault instead of
in `~/.unison`; without one, `vera sync` warns and carries on. See "The
state vault" below.

Which combinations sync, which are skipped, and why, is in "Supported
pairings" below. The refusal you are most likely to meet: on an SSH remote,
`-d <name>` is skipped when the remote's `$HOME/<name>` is a symlink but no
container of that name is mounted there (see "Troubleshooting").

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

**The old log is not deleted by `log = false`.** That setting stops new
writes; it does not remove what is already there. `vera clean` does: see
"Cleaning up: `vera clean`".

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

## Where Unison keeps its state

Unison keeps an *archive* per replica pair: a complete index of every path it
has seen, with filenames in the clear, plus the peer it pairs with. By default
it lives in your Unison directory (`~/.unison`), which is outside the
encrypted container and survives unmounting -- so `strings` on one archive
file recovers the entire file list of a container that is otherwise sealed.
The same directory holds Unison's backup copies of replaced files, which are
file *contents*, not just names.

Unison cannot run without archives, so vera keeps them in encrypted storage
instead: a container's inside that container, and a plain directory's inside
the machine's state vault. Each side of a sync is placed on its own, by what
its root is.

### Containers

A container's state lives inside it:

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

### The state vault

A plain directory synced with `-d` has no container to keep its state in. Its
archive is still worth hiding: besides every file name in the directory, it
names the peer machine and the peer's root, and it outlives the directory.
The state vault is a small container, one per machine, that holds the Unison
state of every plain directory that machine syncs.

```bash
vera create --vault        # once per machine; ~/volume/vera-state, 256M (-s to change)
vera mount                 # mounts the vault first, with your other containers
vera migrate-state         # moves existing -d archives from ~/.unison into it
```

```
~/volume/vera-state                    the vault file
~/mount/vera-state/.unison             shared state for every plain directory
~/vera-state -> ~/mount/vera-state/vera-state   its mount symlink
```

The vault is an ordinary VeraCrypt container that vera treats specially by
name: `vera mount` mounts it first and `vera unmount` dismounts it last, it is
never synced itself (`-d vera-state` is refused), and the name cannot be used
for any other container. It lives under your home only; a vault file on an
SSD is skipped, because an SSD sync keeps all state on the home side. If you
create it outside `~/volume` with `-v`, mount it with its own
`vera mount -v <dir>` before anything else: plain directories are skipped
while it is unmounted.

For each plain side of a sync, `vera sync` decides:

- **Vault mounted:** the state goes in the vault. A directory whose archive is
  still in `~/.unison` keeps using it, with a warning naming
  `vera migrate-state`, until you move it.
- **Vault exists but is not mounted:** that directory is skipped
  (`skipped: state vault not mounted`). Its archive may be inside the vault,
  and syncing without it would start from an empty archive, which brings
  deleted files back. Mount the vault and sync again.
- **No vault on this machine:** the state stays in plaintext `~/.unison`, with
  a warning naming `vera create --vault`. This still works in v2.x; a future
  major release will refuse it.

The same rule applies to an SSH remote's plain side: the machine running
`vera sync` checks whether the remote has a vault and tells the remote's
Unison where its state is, as it does for a remote container. A remote with
no vault keeps plaintext state there, and the warning names the host.

As for containers, only the *name* `vera-state` has to match across machines.

### Supported pairings

Every synced directory is a pair of roots, one on the local node and one on
the remote. What each root is -- a mounted container or a plain directory --
decides whether the pair is synced and where Unison keeps its state for it.
The tables below list every pairing by tier: the standard ones, the ones that
work but are not the expected shape, the ones made difficult on purpose, and
the ones that are excluded.

#### Terms

- **Local:** the node where you run `vera sync`.
- **Remote:** the other end of the sync: an SSH host (`-r`), or an SSD
  attached to the local node.
- **`<name>`:** the one name that identifies a synced directory on both
  sides. Its root is `$HOME/<name>` on the local node, `$HOME/<name>` on an
  SSH host, and `/Volumes/<SSD>/<name>` on an SSD. The name must be the same
  on both sides; nothing else has to match.
- **`<dir>`:** the `<name>` given to `-d`. Without `-d`, `vera sync` syncs
  every mounted container, each under its own `<name>`; `-d <dir>` adds one
  more name to the run. Whether a root is C or P is decided by what is at
  that path on each side, never by `-d`, so `-d <dir>` can name a plain
  directory or a mounted container.
- **C (container):** a mounted VeraCrypt container. Its root `<name>` is the
  symlink `vera mount` creates, pointing into the container's top-level
  directory.
- **P (plain directory):** an ordinary, unencrypted directory, not inside
  any container.
- **Vault:** the node's state vault, an encrypted VeraCrypt container named
  `vera-state`, one per node, created with `vera create --vault`. It holds
  the Unison state of plain directories so that state is not left in
  plaintext. "P + vault" means that node has its vault mounted.
- **State:** where Unison's archive files for the pair are kept. They are a
  plaintext index of every synced file name, which is why their location
  matters. Unison keeps one archive per root; in an SSD sync one Unison
  process on the local node handles both roots, so both archives are on the
  local side.

#### Standard

| Remote | Local root | Remote root | Flag | Local state | Remote state |
|---|---|---|---|---|---|
| SSH host | C | C | - | Inside the local container | Inside the remote container |
| SSD | C | C | - | Both archives inside the local container | None; the SSD holds no state |
| SSH host | P + vault | P + vault | `-d <dir>` | In the local vault | In the remote vault |

#### Supported, not the expected shape

| Remote | Local root | Remote root | Flag | Local state | Remote state |
|---|---|---|---|---|---|
| SSH host | P + vault | C | `-d <dir>` | In the local vault | Inside the remote container |
| SSD | P + vault | C | `-d <dir>` | Both archives in the local vault | None; the SSD holds no state |
| SSD | P + vault | P | `-d <dir>` | Both archives in the local vault | None; the SSD holds no state |
| SSH host | C | C | `-d <dir>` | Inside the local container | Inside the remote container |
| SSH host | P + vault | P, no VeraCrypt on the remote | `-X` | In the local vault | Plaintext `~/.unison` on the remote |

The C-to-C row with `-d <dir>` puts its state in exactly the same places as
the standard C-to-C row: the flag is accepted and changes nothing.

#### Transitional (v2.x only; refused from v3.0.0)

Each side is judged on its
own, in any row above.

| A side whose root is... | Keeps its state in... |
|---|---|
| P on a node with no vault | Plaintext `~/.unison` on that node, with a warning |
| C whose state has not been moved into the container yet | Plaintext `~/.unison` on that node, with a warning naming `vera migrate-state` |

#### Made difficult on purpose

| Remote | Local root | Remote root | Flag | Local state | Remote state | Why |
|---|---|---|---|---|---|---|
| SSH host | C | P | `-d <dir>`, otherwise skipped | Inside the local container | In the remote vault, or plaintext `~/.unison` on the remote if it has no vault | Writes decrypted content to a plaintext directory on the remote |
| SSD | C | P | `-d <dir>`, otherwise skipped | Both archives inside the local container | None; the SSD holds no state | Writes decrypted content to a plaintext directory on the SSD |
| SSH host | C | P, no VeraCrypt on the remote | `-X` | Inside the local container | Plaintext `~/.unison` on the remote | Writes decrypted content to a plaintext directory on the remote, for every container in the run, with no warning |
| SSH host | C, or P + vault | C, remote runs VeraCrypt | `-X` | Inside the local container (C) or in the local vault (P) | Inside the remote container when the local root is a migrated C given without `-d`; otherwise plaintext `~/.unison` on the remote. Neither is checked. | Turns off all remote checks for the whole run |

- The only safeguard for C to P is that it is skipped unless you add
  `-d <dir>` (or `-X`). `-d` is the same flag used for P to P and P to C
  syncs, which don't expose encrypted content, so typing it doesn't confirm
  that decrypted content will be written to a plaintext directory. With
  `-d <dir>`, `vera sync` prints a warning naming the directory and the
  remote, then syncs; with `-X` it prints nothing.
- `-X` is meant for a remote that does not run VeraCrypt. Used against one
  that does, it sends the remote's Unison to a state location without
  checking that the remote's archive is there. If it is not, Unison finds no
  archive for the pair and the sync fails with "inconsistent state".

#### Excluded

| Situation | What happens | Why |
|---|---|---|
| A container is not mounted on the local node | Without `-d` it is not part of the run, since `vera sync` only finds mounted containers. With `-d <dir>` it is skipped. | There is nothing to sync from |
| The container for `<name>` is not mounted on the SSH host | Skipped | An unmounted container's mount point is an empty directory. Syncing to it would delete local files, or write files that disappear from view once the container is mounted. |
| A `<name>` synced without `-d` is not the `vera mount` symlink on the local node or the SSH host | Skipped | Without `-d`, `<name>` must be a container on both sides. Anything else risks writing decrypted content into a plaintext directory. |
| The local and remote names differ only in upper or lower case | Skipped | The pair cannot be matched reliably |
| The SSD is mounted as `/Volumes/<SSD> 1` | The whole run is refused | macOS adds that suffix when two drives share a name, so vera cannot be sure it has the right drive |
| A node has a vault but it is not mounted (local node or SSH host) | Each `<dir>` whose state belongs in that vault is skipped | The state is inside the unmounted vault. Syncing without it would make Unison treat every file as new and bring deleted files back. |
| A `vera migrate-state` run is unfinished on the local node or the SSH host | That `<name>` is skipped | The state may be half moved |
| `-d vera-state` | Refused | The vault holds state; it is never synced itself |
| A vault file is on an SSD | `vera mount` skips it | An SSD sync keeps all state on the local node, so a vault on the SSD would never be used |
| The local and remote directories have different names | Not supported; cannot be expressed | vera pairs directories by name |
| Linux | Not supported | vera relies on macOS-only tools |
| `vera sync` with no SSD and no `-r` | Refused | There is nothing to sync to |
| A local `vera` older than v2.4.0 syncs with an SSH host whose state is already in a container or vault | **Not prevented:** the sync fails with "inconsistent state" | The older version does not tell the remote's Unison where its state is. Upgrade every node before migrating any. |
| The SSH host's own setup tries to control where its state goes | **Not prevented:** has no effect | The local `vera` starts the remote's Unison over SSH and tells it where to keep its state. Nothing configured on the SSH host overrides that. |

### Upgrading: `vera migrate-state`

Archives written before you upgraded stay in `~/.unison` until you move them
with `vera migrate-state`. Run it once on **every machine that syncs**, with
the containers (and the vault, if you made one) mounted:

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

After the containers, it moves the archives of plain (`-d`) directories on
this machine into the state vault, the same way. With no vault mounted they
are listed and left where they are, and the verb names `vera create --vault`.
An archive whose directory no longer exists is not moved; `vera clean`
removes it.

That includes a container on this machine that another machine syncs into
from a plain directory with `vera sync -d` (say a cloud-storage folder on a
laptop, synced into a container here): since v2.4.0 the machine that starts
those syncs checks where this one keeps its archive and points it there, as
it does for a container pair. The verb names such a machine separately: it
must run v2.4.0 or later before its next sync, because an older version does
not point this machine at the container's state directory and that sync
fails with Unison's *"inconsistent state"*. Upgrade every machine first, then
migrate. The same holds on this machine: if you run `vera sync -d <name>`
where `<name>` is one of its own mounted containers, an older `vera sync`
would keep looking in `~/.unison` after the verb has moved that archive.

The verb acts only on a container whose `$HOME/<name>` is the symlink
`vera mount` creates, resolving into the mount. Any other symlink there is
reported as `fail: ... is not the mount symlink` and nothing moves, since its
"state directory" would sit beside the symlink's target, outside the
container.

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

**Then clean up.** Run `vera clean` afterwards rather than deleting
`~/.unison` by hand: that directory can still hold archives Unison needs
(anything the verb listed as `left in place`, and `-d` archives on a machine
with no vault) and your seed template. `vera clean` tells those apart from
what is safe to remove. See "Cleaning up: `vera clean`".

### Three things that go wrong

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

### The log and the backups are placed separately

Relocating the state directory moves the archives and -- because Unison's
default backup location is inside it -- the backups too. The log is a separate
setting. Logging is off in the seeded baseline (`log = false`); if you turn it
back on without also pointing `logfile` inside the container, you have
reinstated exactly the plaintext record the baseline exists to avoid.

`vera sync` warns, naming the path, when `UNISONBACKUPDIR`, `backupdir` or
`logfile` resolves outside the container. It is a warning, not a refusal --
they are your settings -- and relative values resolve against the state
directory, so `backupdir = backups` stays inside and does not warn.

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
| Unison archives (`ar*`, `fp*`) for a container | yes | yes | Every path, size and mtime in the container: a plaintext file index, plus the peer | Inside the container once that container is relocated |
| Unison archives for a `-d` plain directory | yes | yes | Every path in the directory, the peer host and the peer's root | In the state vault once moved there; plaintext `~/.unison` on a machine with no vault |
| Unison backups (only if you set `backup`) | yes | yes | Contents of replaced files | Inside the container with the archives, unless `backupdir` points elsewhere (`vera sync` warns) |
| `unison.log` | yes | no | Every sync action, with full paths | Off in the seeded baseline (`log = false`); an old one, in the Unison directory or `$HOME`, is removed by `vera clean` |
| A dormant Unison directory (`~/Library/Application Support/Unison` while `~/.unison` exists) | yes | yes | Archives and logs from before `~/.unison` took over; Unison never reads it again | Removed by `vera clean` |
| Archives whose own directory is gone | yes | yes | The old pairing and its file index | Removed by `vera clean` |
| `vera-sync.prf` | yes | no | Your ignore rules -- and any `ignore = Path {...}` line Unison appended when you pressed `I` at a prompt | Per-container copy inside the container once relocated |
| `~/.vera-sync/last-sync.*` | yes | no | Container names, the last target each synced with (SSD path or peer user/host/port), last-sync times | Unchanged, and not moved by `vera migrate-state` (used by `vera sync` and `vera diag sync`; see "What stays, by design") |
| `~/volume/<name>` | yes | yes | Container names, exact sizes, mtimes | Unchanged -- the file *is* the container |
| `~/mount/<name>`, `~/<name>` | yes | yes | Container names | Unchanged -- the layout contract |
| Shell history | yes | no | Your `vera` invocations | Not vera's to manage |

A row reading "yes" for a responder means *only* if that machine holds the
corresponding replica; a responder also holds whatever its own role as an
initiator adds, which is the hub case below.

### What to do, per role

**On every machine, whatever its role:**

1. If it syncs plain directories with `-d`, create and mount its state vault
   (`vera create --vault`, `vera mount`).
2. Move its existing state into encryption with `vera migrate-state` -- see
   "Upgrading: `vera migrate-state`" above.
3. Remove what is left with `vera clean` -- see "Cleaning up: `vera clean`"
   below.

**On every initiator, in addition:**

1. Make sure logging is off. A profile seeded by an older version does not
   have `log = false`; `vera diag profile` names what yours is missing.
   `vera clean` removes the old log.
2. Check the old plaintext `~/.unison/vera-sync.prf` for `ignore = Path {...}`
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

### Cleaning up: `vera clean`

`vera migrate-state` moves the state Unison still uses. `vera clean` deals
with the rest: plaintext Unison files on this machine that vera or an earlier
version of it left behind. It never runs Unison and reads each archive's
recorded roots from its header.

```bash
vera clean --dry-run             # list everything, classified; change nothing
vera clean                       # delete dead residue after one confirmation
vera clean --retire 0123abcd     # delete one archive whose peer is gone
vera clean --retire-dir ~/home/.unison   # delete one listed stray directory
```

It sorts what it finds into five groups:

- **Dead** -- state Unison will never read again: a dormant Unison directory
  (normally `~/Library/Application Support/Unison` once `~/.unison` exists),
  `unison.log*` in the Unison directory or `$HOME`, archives whose own
  directory no longer exists, `fp*`/`sc*` files with no archive, and stale
  `lk*` locks. Deleted after one confirmation (`--yes` skips it). With
  `--keep`, moved into the vault under `kept/<timestamp>/` instead.
- **Live** -- archives a sync still uses. Never deleted. A plain (`-d`)
  directory's archive moves into the state vault if the vault is mounted;
  otherwise it stays, and the vault command is named.
- **Not synced in 90+ days** -- kept, because vera cannot tell whether the
  peer is gone. If you know it is, `--retire <hash>` deletes exactly that
  archive and its companions. If the peer does sync it again, Unison starts
  over as on a first sync.
- **Stray Unison state** -- `.unison` directories elsewhere under your home
  directory than the one Unison uses (for example a copy that was synced
  into a subdirectory), and `unison.log*` files below the top level of your
  home directory. vera never reads them, but a Unison setup of your own
  looks exactly the same, so they are listed, never deleted by default.
  Each is shown with its size, newest change, how many Unison state files it
  holds and which directories its archives name, so you can decide.
  `--retire-dir <path>` deletes exactly that path, and only if this run
  lists it as stray; any other path is refused with nothing changed. It
  follows the same confirmation, `--yes`, `--dry-run` and `--keep` rules as
  dead residue, and cannot be combined with `--retire` in one run. The
  search covers all of your home directory except `~/Library` and the
  Trash, does not follow symlinks and does not enter mounted volumes, so on
  a large home directory it can take a while.
- **Report-only** -- outside vera's hands, printed with the commands to deal
  with them yourself (below).

Deleting unlinks a file; it does not overwrite the blocks, and FileVault is
the control for that layer. On macOS, deleting also does **not** immediately
remove the plaintext from local APFS snapshots, which typically keep it for
around 24 hours. Either wait for them to rotate, or list them with
`tmutil listlocalsnapshots /` and remove them with
`sudo tmutil deletelocalsnapshots <date>`, which is machine-wide and gives up
your local undo window. Whether a Time Machine destination also keeps a copy
depends on Time Machine's own retention; `vera clean` prints the
`tmutil isexcluded` check for each Unison directory and `~/.vera-sync`.

`vera diag sync` also reports a dormant Unison directory, stray
`unison.log` files and stray Unison state (with the `vera clean --retire-dir`
command for each), so a machine cannot look clean while keeping them.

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
- **`-d` directories on a machine with no state vault** keep their Unison
  state in plaintext `~/.unison`, with a warning on every sync (see "The
  state vault" above). With a vault, nothing of theirs stays outside it
  except `~/.vera-sync/last-sync.<name>`, as above.
- **The vault's own file and symlink** (`~/volume/vera-state`,
  `~/vera-state`) show that the machine has a vault, nothing more.
- **Operating-system caches** -- macOS QuickLook thumbnails, Spotlight, APFS
  local snapshots, Time Machine -- can retain what you viewed or deleted from
  a mounted container. They are outside vera's control; `vera clean` prints
  the commands for snapshots and Time Machine (see above).

## Troubleshooting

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
  skips the directory when remote `$HOME/<name>` is a symlink and `<name>` is
  not in the remote's currently-mounted container list -- writing there would
  land bytes in the mount-point host directory that get shadowed once the
  container is mounted. The probe does not inspect the link target, so it
  also fires on unrelated or stale symlinks (a hand-made
  `ln -s ~/Documents/notes ~/notes`, or one left by a container you have
  since retired). Mount the container there, replace the remote symlink with
  a plain directory, or pass `-X`. When the container *is* mounted,
  `-d <name>` proceeds and merges into the decrypted layer.
- **State vault not mounted.** A plain (`-d`) directory is skipped with
  `skipped: state vault not mounted` (or `skipped: remote state vault not
  mounted`) when that machine has a vault but it is not mounted: its archive
  may be inside, and syncing without it would bring deleted files back. Run
  `vera mount` there and sync again. See "The state vault".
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
  side at an empty archive. `-X` skips the far-side checks. See "Where
  Unison keeps its state".
- **Forced recovery is explicit.** `vera sync -F <side>` overwrites the
  losing side unconditionally and makes you type the winning-side keyword
  at a per-volume prompt; it cannot run under `-q`. Use it only after one
  side has been wiped (see "Recovery" below).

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

`vera diag sync` also reports each side's placement: `relocated` (in the
container), `vault` (a plain directory whose state is in the state vault),
`legacy` (still in the plaintext Unison directory, so `vera sync` warns), or
migration in progress (`vera sync` skips it). Placement is read from the
archives themselves, so it works on a machine that only ever receives syncs
and so keeps no sync records; there the cache comparisons are skipped. It
also lists residue: a dormant Unison directory and stray `unison.log` files,
which `vera clean` removes, and stray Unison state elsewhere under your home
directory, which it only reports (each with the `vera clean --retire-dir`
command that deletes it).

`vera diag profile` compares the global seed template and each mounted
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

## What's changed

See [CHANGELOG.md](CHANGELOG.md) for the release history.

## License

Released under the [MIT License](LICENSE). Copyright (c) 2026 dougtech.
