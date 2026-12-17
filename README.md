# vera_unison

## What it is

vera_unison is a set of macOS shell tools for keeping encrypted
home-directory data in sync between machines without trusting a cloud
service. A single `vera` command creates VeraCrypt containers (empty,
filled from an existing directory, or copied from another Mac running
vera), mounts and retires them, syncs directories into them with Unison, and diagnoses or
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
# 1. Create a 5G encrypted container named 'mydata' (lands in ~/volume/);
#    --unmount leaves it dismounted, so the file can be copied
vera create -s 5G mydata --unmount

# 2. Copy the container file to your SSD's volume/ directory, checked
#    by sha256 and marked as a copy
vera create --clone mydata --on mySSD

# 3. Mount the local copy, then the SSD copy (its first mount resets
#    the sync state the copy carried over)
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
name dismounts it. To act on one container only, name it with `-c`
(repeatable): `vera mount -c mydata mySSD` mounts just that one without the
y/n prompt, `vera sync -c mydata mySSD` syncs only it, and
`vera unmount -c mydata mySSD` dismounts only it, ejecting the SSD once none
of its containers is left mounted. Another Mac joins the same way: copy the container file
from the SSD into that Mac's `~/volume/`, then mount both copies there. Or,
if both Macs run vera and reach each other over ssh, copy it directly with
`vera create --clone mydata --on <host>:` (see "Clone a container to or from
another Mac").

To confirm your install works before you trust it with real data, see
"Verify your installation" just below. `vera --help` lists the subcommands;
`vera <subcommand> --help` shows each one's flags.

**Upgrading from an earlier version?** Your Unison archives -- a plaintext
index of every synced path -- may still be in `~/.unison`, outside
encryption, and `vera sync` refuses any pair whose state is still there.
Upgrade every machine first. Then, on each machine that syncs, create a
state vault once if you sync plain directories with `-d`
(`vera create --vault`, then `vera mount`), and with everything mounted run
`vera clean --dry-run` and `vera clean`. Each pair whose state was in
plaintext starts fresh on its next sync. See "Upgrading from plaintext
Unison state" and "Cleaning up: `vera clean`" below.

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
(password supplied via `--stdin`), then remounts it and retires it with
`vera delete` (typed confirmation on stdin), and finally makes a second
container from a small synthetic tree with `vera create --from`, checks the
copy with native tools, and deletes it. This is the tier that actually
exercises the Quickstart's create, mount, sync and unmount, not just `sync`:

```bash
sudo -v                   # cache sudo credentials first
vera selftest --full      # real create/mount/sync/unmount/delete cycle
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
appears in `ps` output or the `--debug`/`--dry-run` echo. `$VERA_PASSWORD` is an
environment fallback. These are what let `--full` run unattended; the
default for both commands remains an interactive prompt.

## Commands

| Subcommand | Description |
|---|---|
| `vera create` | Create a new VeraCrypt container of a given size, initialize its top-level directory and `.unison` state directory, and leave it mounted and linked at `~/<name>` (`--unmount` to dismount it instead). `--from <path>` sizes the container from a local directory tree, copies the tree in and leaves it mounted (see "Create a container from an existing directory"). `--clone` copies a container to or from another Mac running vera (see "Clone a container to or from another Mac"). `--vault` creates this machine's state vault instead (see "The state vault") |
| `vera mount` | Walk a `volume/` directory, prompt per container, mount each, link `<base>/<name>` into the container, and make sure the container has its `.unison` state directory. It never links over something already at `<base>/<name>` (a real folder or file, or a link to somewhere else): it leaves that alone with a warning, keeps the container mounted, and exits 1 listing every container it could not link. Move the entry aside and run `vera mount` again. A clone's first mount also resets its copied pair state. `-c <name>` (repeatable) mounts only the named containers, without the y/n prompt (the state vault still goes first on this machine) |
| `vera unmount` | Unmount all containers under a base directory and optionally eject the SSD. `-c <name>` (repeatable) unmounts only the named containers (the vault only when named, and then last); the SSD is ejected only when none of its containers is left mounted |
| `vera sync` | Discover mounted containers and sync `$HOME/<name>` into each, locally or over SSH. `-c <name>` (repeatable) limits the run to the named containers; `-d` directories are still added |
| `vera diag` | Read-only diagnostics: `sync` compares vera sync's last-sync record for each target against on-disk Unison archives per side; `profile` reports which baseline ignore patterns and preferences a profile is missing |
| `vera clean` | Remove vera's own dead residue on this machine, plaintext or in the state vault: deletes the state vera never reads again and what a container or `-d` directory removed by hand left behind, after one confirmation, and never moves state anywhere (see "Cleaning up: `vera clean`") |
| `vera delete` | Retire containers on this machine: dismount each named container, delete its container file, its mount directory, its `~/<name>` link and its archives in the state vault, and report what the other side of each pairing still holds. Every name is checked first, and you must type every name to confirm; `-i` offers one at a time, `--dry-run` shows what would happen (see "Retiring a container: `vera delete`") |
| `vera selftest` | Live-Unison sync smoke: drive a real sync on a throwaway volume and assert the seeded ignores are honoured (isolated, idempotent, no sudo). `--full` runs the whole create/mount/sync/unmount/delete pipeline over a real encrypted container (needs VeraCrypt + macFUSE + sudo) |

`vera <subcommand>` is the only command form. The pre-v2.0.0 flat names
(`vera-create`, `vera-mount`, `vera-unmount`, `vera-sync`, `vera-diag`,
`vera-selftest`) were removed in v3.0.0: replace each `vera-<name>` with
`vera <name>` in scripts and shell aliases.

`vera create`, `mount`, `unmount`, `sync` and `delete` take `--debug` (print each
command, then run it) and `--dry-run` (print each command, run nothing).
The two cannot be combined. They replace `-D` and `-E`,
which were removed in v3.0.0 and now exit 1 naming the replacement.

Options go before the SSD or container name: `vera unmount -n mySSD`, not
`vera unmount mySSD -n`. An option after the name is refused (it used to be
ignored silently); long options such as `--dry-run` still work in either
place.

## Usage

### Create a container

```bash
vera create -s 5G mydata
```

Creates a 5G VeraCrypt container named `mydata` in `~/volume/`,
initializes a `mydata/` top-level directory inside, and leaves it
mounted at `~/mount/mydata` with `~/mydata` linked to that directory,
ready to use. By default the container uses AES encryption, the `sha512`
hash, and an HFS+ filesystem (VeraCrypt's `--encryption`, `--hash`, and
`--filesystem` defaults for this tool).

`~/mydata` must be free: when it already exists (a directory, a file or
any symlink), `vera create` refuses before creating anything. A leftover
link from a container that is gone is removed by `vera clean`. The name
must not contain `.`, `/` or whitespace.

To copy the container file elsewhere -- the `volume/` directory of a
portable SSD for the SSD workflow, or a remote host for the SSH
workflow -- it must not be mounted. Create it with `--unmount`, which
dismounts it at the end and leaves `~/mydata` for the next `vera mount`
to link, or run `vera unmount` before copying:

```bash
vera create -s 5G mydata --unmount
vera create --clone mydata --on mySSD     # onto an attached SSD
```

If the final dismount fails, `vera create` says the container is still
mounted, names the mount point and exits 1; the container file is fine,
and `vera unmount` dismounts it.

### Create a container from an existing directory

```bash
vera create --from ~/projects/notes --dry-run   # measure and show the plan
vera create --from ~/projects/notes             # container 'notes', mounted
vera create --from ~/notes --replace            # convert ~/notes in place
```

`--from <path>` turns a directory tree on this machine into a container in
one step: it measures the tree, creates a container big enough to hold it,
copies the tree in with `ditto`, checks the copy, and leaves the container
mounted with `~/<name>` linked into it, ready to sync. The name defaults to
the tree's last path component; give one after the options to choose
another. The source may be a plain directory or a mounted container's
`~/<name>`.

**Size.** No `-s` is needed. The tree's need is the apparent size of every
file rounded up to 4K (a hard-linked file counted once, a sparse file at its
full length, because the container's HFS+ filesystem does not keep files
sparse), plus 1K per entry, plus extended attribute bytes. The container is
the larger of need x 1.25 and need + 64M, rounded up to a whole M. `-s`
still works as an override, and is refused when it is smaller than that.
After the new container is mounted, its free space is checked against the
need before the copy starts.

**Refused before anything is created.** The source is not a readable
directory, or contains `~/volume` or `~/mount`; the name is empty, contains
`/`, `.` or whitespace, is `vera-state`, or is already a container; `~/<name>`
is already in use (see `--replace`); `~/mount/<name>` exists and is not
empty; `-s` is smaller than the rule; there is not enough free space for the
container file. A pre-scan also refuses, listing each entry, when the tree
holds FIFOs, sockets, devices, unreadable entries, or files whose own ACL
denies delete: `ditto` either hangs on these or silently drops them. Move or
remove them and run again. `--from` with `--vault` is an error, and the
cross-machine forms (`--from <host>:<name>`, `--from ... --on`) are refused
as not supported yet; copying an existing container to another machine is
`--clone` (next section).

**What the copy keeps.** The copy is complete (the sync ignores such as
`.git` and `node_modules` do not apply) and carries modes, BSD flags,
modification times (to the whole second: HFS+ has no finer times), extended
attributes, resource forks, ACLs, hard links and symlinks. It cannot carry
setuid, setgid and sticky bits, or ACL entries a file inherited from its
parent; those are listed as "not carried" when the copy finishes, and the
command still succeeds. Owners are not kept: containers are mounted without
ownership.

**Verification.** Before reporting success, every source path is looked up
on the copy and compared for type, size, mode, flags, modification time,
link target, hard-link grouping, extended attributes and ACLs.
`--checksum` also compares every file's content (slower: on a 30,000-entry
tree about 24 seconds against about 5).

**The original tree is never touched** unless you ask. When the tree is
`~/<name>` itself, the container's link has nowhere to go, so the command
refuses unless you add `--replace`: once the copy is verified, the tree is
renamed to `~/<name>.pre-vera` and the link put in its place. Nothing is
ever deleted; remove `~/<name>.pre-vera` yourself when you are satisfied --
until then it is a plaintext copy outside any container.

**On failure or interrupt** (a copy error, a verification mismatch, Ctrl-C)
the new container is dismounted and left in `~/volume`, unlinked; the
message names it and the remedy, `vera delete <name>`. The source tree is
unchanged.

**Sync history.** The new container starts with no sync history. If the
tree was a plain (`-d`) side of a pairing, or a container's root, that
pairing does not carry over: the next sync of the new container starts
fresh, as a new pair.

`--dry-run` measures the tree for real and prints the entry count, the
need, the container size, the free-space result and the plan, and changes
nothing.

### Clone a container to or from another Mac

```bash
vera create --clone mini:notes --dry-run   # check both ends, show the plan
vera create --clone mini:notes             # pull: copy 'notes' from mini to here
vera create --clone notes --on mini:       # push: copy 'notes' from here to mini
vera create --clone notes --on mySSD       # copy 'notes' onto the SSD at /Volumes/mySSD
```

`--clone` copies an existing container file, block for block, between two
Macs that both run vera, over ssh. The copy keeps the source's name, because
`vera sync` pairs containers by name. Use it to start a pairing with a
machine that does not have the container yet, without copying the files
inside it one by one.

**Pull** (`--clone <host>:<name>`) copies `~/volume/<name>` from `<host>`
into `~/volume` here, then mounts it, resets its pair state (below) and
links `~/<name>`, so it ends ready to sync like `--from`. Mounting needs the
source's password and sudo. **Push** (`--clone <name> --on <host>:`) copies
a container from here into `~/volume` on `<host>` and stops there: run
`vera mount` on `<host>` next, then `vera sync -r <host>` from here. A push
needs no password, since nothing is mounted.

**Onto an SSD** (`--clone <name> --on <SSD_NAME>`, no `:`) copies a
container from here into `/Volumes/<SSD_NAME>/volume` and, like a push,
stops there: run `vera mount <SSD_NAME>` next (it resets the copy's pair
state, below), then `vera sync <SSD_NAME>`. It runs the same checks
against the SSD (no container of that name, no non-empty `mount/<name>`,
nothing at `<SSD>/<name>`, enough free space) and refuses an SSD that is
not attached or that macOS mounted under a suffixed name (`mySSD 1`).
Needs neither ssh nor a password.

**Same key.** The copy is the same encrypted volume: it shares the source's
master key and password, so one captured key unlocks both. `vera create
--from` makes a container with a new key instead.

**Pair state.** A container carries the state Unison keeps for its pairings
(`~/mount/<name>/.unison`), and that state belongs to the source. The copy's
state is emptied on its first mount: a pull does it straight away; a push
leaves a marker file, `~/volume/.<name>.vera-clone`, on `<host>`, and the
first `vera mount` there empties the state and removes the marker. Until
then `vera sync` refuses the name on either end
(`refused: clone not reset ...`). The first sync between the two copies
then starts fresh and finds nothing to transfer. `vera delete` removes a
marker with its container, and `vera clean` deletes a marker whose
container is gone.

**Refused before anything is copied.** The source is mounted (dismount it
with `vera unmount` on its machine); there is no such container; the
destination already has a container of that name, a non-empty
`~/mount/<name>`, or anything at `~/<name>`; the destination has too little
free space; the other machine is not macOS, cannot be reached with ssh key
authentication, or runs a vera older than v3.4.0; the name is `vera-state`
(the state vault is never cloned) or holds anything but letters, digits,
`_` and `-`; a name after the options differs from the source's. `-s`,
`--from` and `--vault` do not combine with `--clone`.

**The copy is checked.** Onto an SSD it is a local `cp` to a hidden temp
name, compared by sha256 and renamed into place only on a match. To or
from another Mac it goes over `rsync --partial` to a hidden temp
name at the destination, resumes up to three times if the connection
drops, and is compared by sha256 on both ends; only a match is renamed into
place. On a failure or Ctrl-C the temp copy is removed (or named, if the
other machine cannot be reached) and the source is never changed. A pull
whose mount step fails keeps the verified copy with its marker and says so:
`vera mount` finishes it.

If `vera` is not on the PATH a non-interactive ssh session sees on the
other machine, set `VERA_REMOTE_VERA` to its full path, for example
`VERA_REMOTE_VERA=/opt/homebrew/bin/vera`.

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
vera mount -c mydata mySSD    # mount only 'mydata' from the SSD (repeatable)
vera sync -c mydata mySSD     # sync only 'mydata'
vera unmount -c mydata mySSD  # unmount only 'mydata'
vera create --clone mydata --on mySSD   # put a copy of a local container on the SSD
```

The SSD is ejected only when every container mounted from it came down: if a
dismount fails, you decline one under `-i`, or `-c` leaves others mounted,
the SSD is left mounted (`vera unmount` says which).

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
`veracrypt` is not on the PATH of the remote's non-interactive ssh shell,
`vera sync` prints one info line and treats the remote as having no
containers mounted: every container is skipped as not mounted there, and
`-d` directories still sync. The run does not abort.

In remote mode, only containers whose container path is under
`/Users/`, `/home/`, or `/Volumes/Macintosh HD/` are synced by default;
pass `-a` to include all discovered containers regardless of container
path. If client and server Unison versions differ, pass `--addversionno` so Unison
invokes the version-matched binary on the remote.

```bash
vera sync -a -r user@host                       # include all containers
vera sync --addversionno -r user@host           # mismatched unison versions
vera sync -r user@host -d box --plain-peer box  # container 'box' into a plain directory on the remote
vera sync -r user@host -d notes --allow-unvaulted-peer
                                                # plain dir to a remote with no state vault
```

`--plain-peer <name>` (also `--plain-peer=<name>`, repeatable) says that
`<name>` is a plain directory on the other side (the remote host, or the
SSD), not a container. It marks a name already in the run -- a discovered
container or a `-d` directory -- and never adds one. It is required to sync
a local container into a plain directory, because that writes decrypted
content to an unencrypted directory; without it such a name is skipped.
With it, the plain directory is created if it does not exist yet. On a name
that is plain on this side it only asserts what the other side is.
`vera sync` verifies the claim: if the other side's path is a symlink (a
container mount point, mounted or not), the name is skipped as
`skipped: peer not plain`.

A plain directory on the remote keeps its Unison state in the remote's
state vault. If the remote has no vault, the name is refused
(`refused: no state vault on <host>`), whether or not the remote runs
VeraCrypt, and the message names `--allow-unvaulted-peer`. With that flag
the remote's side keeps its state in its plaintext unison directory, with
one warning per run. It is never inferred from the remote: a `command -v
veracrypt` over ssh sees only the non-interactive PATH, so "not found" is
not proof that the remote cannot have a vault.

Flags that do not apply in the current mode are errors, not ignored: `-a`,
`--addversionno` and `--allow-unvaulted-peer` need `-r`, and an `SSD_NAME`
argument is an error with `-r`. `-X` and `-p` were removed in v3.0.0;
passing either exits 1 and names `--plain-peer`.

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

A plain directory's Unison state is a plaintext index of its files, so it
is kept inside the machine's state vault, not in `~/.unison`. Since v3.0.0
a plain directory on a machine with no vault is refused
(`refused: no state vault`), naming `vera create --vault`; on the remote
side only, `--allow-unvaulted-peer` accepts plaintext state there instead.
See "The state vault" below.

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
vera mount -c mydata      # mount only 'mydata' (and the state vault first, if not mounted)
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

**Every container has the directory.** `vera create` makes `.unison` for a
new container, and `vera mount` makes it for every container it mounts, so
the directory is always there and starts empty. `vera sync` decides placement
**separately for each side** of a sync and always uses the state directory: a
container's first sync goes straight into it, so a new container never
touches `~/.unison` at all. A container whose state directory is missing is
refused as not fully initialized -- unmount it and mount it again with
`vera mount`, which creates the directory. A container that still has an
archive in the plaintext Unison directory is refused until `vera clean`
removes it (see "Upgrading from plaintext Unison state").

### The state vault

A plain directory synced with `-d` has no container to keep its state in. Its
archive is still worth hiding: besides every file name in the directory, it
names the peer machine and the peer's root, and it outlives the directory.
The state vault is a small container, one per machine, that holds the Unison
state of every plain directory that machine syncs.

```bash
vera create --vault        # once per machine; ~/volume/vera-state, 256M (-s to change)
vera mount                 # mounts the vault first, with your other containers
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
  still in `~/.unison` is refused (`refused: plaintext unison state (local)`)
  until `vera clean` removes that archive; the pair then starts fresh.
- **Vault exists but is not mounted:** that directory is skipped
  (`skipped: state vault not mounted`). Its archive may be inside the vault,
  and syncing without it would start from an empty archive, which brings
  deleted files back. Mount the vault and sync again.
- **No vault on this machine:** the directory is refused
  (`refused: no state vault`), naming `vera create --vault`. Before v3.0.0 its
  state stayed in plaintext `~/.unison` with a warning; that is no longer
  possible.

The same rule applies to an SSH remote's plain side: the machine running
`vera sync` checks whether the remote has a vault and tells the remote's
Unison where its state is, as it does for a remote container. A remote with
no vault is refused (`refused: no state vault on <host>`), naming the host
and `--allow-unvaulted-peer`, which keeps that remote side's state in its
plaintext `~/.unison` instead (one warning per run).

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
| SSH host | P + vault | P, no vault on the remote | `-d <dir> --allow-unvaulted-peer` | In the local vault | Plaintext `~/.unison` on the remote |

The C-to-C row with `-d <dir>` puts its state in exactly the same places as
the standard C-to-C row: the flag is accepted and changes nothing.

#### Refused since v3.0.0

Each side is judged on its own, in any row above. In v2.x these synced
against plaintext `~/.unison` with a warning; since v3.0.0 the repository is
refused, its outcome says why, and the run exits non-zero.

| A side whose root is... | Outcome | Fix |
|---|---|---|
| P on a node with no vault | `refused: no state vault` (`... on <host>` for the remote) | `vera create --vault`, then `vera mount`, on that node |
| C, or P + vault, whose state is still in a plaintext Unison directory | `refused: plaintext unison state (<sides>)`, naming every such side | `vera clean` on each listed node; the pair starts fresh on its next sync |
| C, or a mounted vault, with no state directory | `refused: no state directory` (`... on <host>` for the remote) | Unmount it and mount it again with `vera mount` on that node, which creates the directory |

There is no flag that turns this off on the local side. On the remote, the one
exception is `--allow-unvaulted-peer`: a plain remote side with no vault keeps
its state in the remote's plaintext `~/.unison`, with one warning per run. It
is never implied, whether or not the remote runs VeraCrypt; every
`refused: no state vault on <host>` names it.

#### Made difficult on purpose

| Remote | Local root | Remote root | Flag | Local state | Remote state | Why |
|---|---|---|---|---|---|---|
| SSH host | C | P | `--plain-peer <name>`, otherwise skipped | Inside the local container | In the remote vault; refused if the remote has none | Writes decrypted content to a plaintext directory on the remote |
| SSD | C | P | `--plain-peer <name>`, otherwise skipped | Both archives inside the local container | None; the SSD holds no state | Writes decrypted content to a plaintext directory on the SSD |
| SSH host | C | P, no vault on the remote | `--plain-peer <name> --allow-unvaulted-peer` | Inside the local container | Plaintext `~/.unison` on the remote | Writes decrypted content to a plaintext directory on the remote, and its Unison index of that content stays in plaintext there |

- C to P needs `--plain-peer <name>`, which says exactly that: `<name>` is
  a plain directory on the other side. `-d` alone is not enough (since
  v3.0.0): it only adds a name to the run, whatever each side's root turns
  out to be, so typing it doesn't confirm that decrypted content will be
  written to a plaintext directory. Without `--plain-peer`, the name is
  skipped as `skipped: container to plain needs --plain-peer` with a message
  naming the flag; with it, `vera sync` prints one line saying what it is
  doing, then syncs, creating the plain directory if it is missing.
- `--plain-peer` declares the other side plain and is checked: it never
  sends the remote's Unison to a container's state directory, and a remote
  vault is used for the remote's side when it is mounted there.

#### Excluded

| Situation | What happens | Why |
|---|---|---|
| A container is not mounted on the local node | Without `-d` it is not part of the run, since `vera sync` only finds mounted containers. With `-d <dir>` it is skipped. | There is nothing to sync from |
| The container for `<name>` is not mounted on the SSH host | Skipped | An unmounted container's mount point is an empty directory. Syncing to it would delete local files, or write files that disappear from view once the container is mounted. |
| A `<name>` synced without `-d` is not the `vera mount` symlink on the local node or the SSH host | Skipped | Without `-d`, `<name>` must be a container on both sides. Anything else risks writing decrypted content into a plaintext directory. Add `--plain-peer <name>` if the remote side is meant to be a plain directory. |
| A `<name>` declared plain on the other side (`--plain-peer <name>`) is a symlink there | Skipped (`skipped: peer not plain`) | A symlink there is a container mount point. Mounted, the pair is C to C and needs no `--plain-peer`; unmounted, files written there disappear from view once the container is mounted. |
| The local and remote names differ only in upper or lower case | Skipped | The pair cannot be matched reliably |
| The SSD is mounted as `/Volumes/<SSD> 1` | The whole run is refused | macOS adds that suffix when two drives share a name, so vera cannot be sure it has the right drive |
| A node has a vault but it is not mounted (local node or SSH host) | Each `<dir>` whose state belongs in that vault is skipped | The state is inside the unmounted vault. Syncing without it would make Unison treat every file as new and bring deleted files back. |
| `-d vera-state` | Refused | The vault holds state; it is never synced itself |
| A vault file is on an SSD | `vera mount` skips it | An SSD sync keeps all state on the local node, so a vault on the SSD would never be used |
| The local and remote directories have different names | Not supported; cannot be expressed | vera pairs directories by name |
| Linux | Not supported | vera relies on macOS-only tools |
| `vera sync` with no SSD and no `-r` | Refused | There is nothing to sync to |
| An option after the SSD or container name (`vera unmount mySSD -c alpha`, `vera create box -s 5G`) | Refused before anything happens, on every subcommand | Options are read only up to the first name. An option after it used to be dropped silently, so `vera unmount mySSD -c alpha` dismounted every container and ejected the SSD. Put options first: `vera unmount -c alpha mySSD` |
| A flag that does not apply in the mode: `-a`, `--addversionno` or `--allow-unvaulted-peer` without `-r`; an `SSD_NAME` with `-r` | Refused, exit 1, before any sync | A flag that would be silently ignored hides a mistake |
| `-X` or `-p` (removed in v3.0.0) | Refused, exit 1, naming `--plain-peer` | Kind is detected per name; the remaining consent is per name |
| A local `vera` older than v2.4.0 syncs with an SSH host whose state is already in a container or vault | **Not prevented:** the sync fails with "inconsistent state" | The older version does not tell the remote's Unison where its state is. Upgrade every node. |
| The SSH host's own setup tries to control where its state goes | **Not prevented:** has no effect | The local `vera` starts the remote's Unison over SSH and tells it where to keep its state. Nothing configured on the SSH host overrides that. |

### Upgrading from plaintext Unison state

Archives written by a version before v3.0.0 may still be in `~/.unison`, and
`vera sync` does not sync against them: a pair whose state is still there,
on either side, is refused as `refused: plaintext unison state (<sides>)`
(for example `refused: plaintext unison state (local, user@host)`) and the run
exits non-zero. The remedy is to remove that plaintext state, not to move
it. On **every machine that syncs**, with its containers (and its vault, if
it has one) mounted:

```bash
vera clean --dry-run     # list what would be deleted; changes nothing
vera clean               # delete it after one confirmation
```

The next sync of each such pair starts fresh, with its new archive created
inside the container (or the state vault, for a `-d` directory). Starting
fresh means Unison compares the two sides as if they had never been synced:
files that are the same on both sides are left alone, a file that exists on
only one side is copied to the other -- including one you deleted on the
other side since the last sync, which comes back -- and a file that differs
between the sides is a conflict for you to resolve. So sync each pair one
last time with the version you are upgrading from, then upgrade and clean.

Upgrade every machine first: an older `vera sync` started against a machine
that keeps its state in a container does not tell that machine where its
state is (see the last rows of "Excluded"). Then check both sides of each
pair:

```bash
vera diag sync -r user@host | grep placement
# placement   relocated (in container, above the replica root)
```

### Three things that go wrong

1. **Pointing Unison at an empty archive directory is equivalent to deleting
   the archives.** With no archive, a file present on one side and absent on
   the other is indistinguishable from a new file, so deletions come back and
   conflicts appear across the whole tree. That is why `vera sync` never
   points a side at an empty state directory while an archive naming that
   container is still in `~/.unison` -- it refuses the sync until
   `vera clean` removes the archive, so the fresh start is a decision you
   made rather than an accident.

   A related signal: if Unison greets the next run with *"No archive files
   were found for these roots"* on a container that has synced before, it did
   not find the archive for this pair -- typically because files were moved
   by hand, or the wrong ones. That warning is normal on a genuine first sync
   and on the first sync after `vera clean`, and a red flag otherwise. Answer `q` and run
   `vera diag sync` before letting it proceed. `vera sync` cannot catch this
   one itself: it asks whether *any* archive is in the state directory, not
   whether *this pair's* is.

2. **Every machine has to be cleaned, each by itself.** The side that starts
   the sync tells the other side where its state lives, inline on the Unison
   command, so there is nothing to configure on the far machine -- but it
   refuses the pair while the far machine still has a plaintext archive of
   it, and only `vera clean` run *on that machine* removes it. In a hub
   topology this is per node, not per pair.

3. **An unmounted container's mount point is an ordinary writable
   directory.** Here that fails safe rather than silently: with the container
   unmounted, `~/<name>` is a dangling symlink, so the state path does not
   exist and cannot be created -- nothing is written in the clear. It stays
   worth knowing if you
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
| Unison archives for a `-d` plain directory | yes | yes | Every path in the directory, the peer host and the peer's root | In the state vault (since v3.0.0 a machine with no vault does not sync plain directories) |
| Unison backups (only if you set `backup`) | yes | yes | Contents of replaced files | Inside the container with the archives, unless `backupdir` points elsewhere (`vera sync` warns) |
| `unison.log` | yes | no | Every sync action, with full paths | Off in the seeded baseline (`log = false`); an old one, in the Unison directory or `$HOME`, is removed by `vera clean` |
| A dormant Unison directory (`~/Library/Application Support/Unison` while `~/.unison` exists) | yes | yes | Archives and logs from before `~/.unison` took over; Unison never reads it again | Removed by `vera clean` |
| Archives whose own directory is gone | yes | yes | The old pairing and its file index | Removed by `vera clean` |
| `vera-sync.prf` | yes | no | Your ignore rules -- and any `ignore = Path {...}` line Unison appended when you pressed `I` at a prompt | Per-container copy inside the container once relocated |
| Sync records (one per container and target) | yes | no | Container names, each target synced with (SSD path or peer user/host/port), last-sync times | Inside the container's state directory, or the state vault for a `-d` directory; never written while that side is in plaintext. An old `~/.vera-sync` from an earlier version is removed by `vera clean` |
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
2. Remove its plaintext Unison state with `vera clean` -- see "Upgrading
   from plaintext Unison state" above and "Cleaning up: `vera clean`" below.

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

**On every responder:** the archives are the residue. Run `vera clean` on
the responder itself; that is the only thing that removes its plaintext
archives. A responder's Unison state is placed **by whichever machine
initiates against it** -- the initiator checks the responder's state
directory and passes that location on the Unison command line. While the
responder still has a plaintext archive of a pair, `vera sync` on the
initiator refuses that pair, naming the host. Its owner has no setting on the
responder that enforces this: an initiator running an older version does not
check.

**On a hub:** both of the above, once per peer relationship. A hub is usually
the machine with the most residue, and often not the one you think of as at
risk.

### A worked hub example

A laptop syncs to a desktop, and the desktop syncs on to an always-on mini:

```
laptop  --vera sync -r-->  desktop  --vera sync -r-->  mini
(initiator)               (hub)                        (responder)
```

- **Laptop (initiator):** log, profile, sync records, and archives
  for the laptop-desktop pair. Needs `log = false`, relocation, and the
  `ignore = Path` check.
- **Desktop (hub):** responder archives for the laptop pair *and* initiator
  log, profile, cache and archives for the desktop-mini pair. Needs
  everything the laptop needs. One `vera clean` run on the desktop removes
  both plaintext sets -- its responder archives for the laptop pair and its
  initiator archives for the mini pair -- because it works per machine, not
  per pair.
- **Mini (responder):** archives only -- no log, no profile, no cache. Needs
  no logging change at all, but still needs its own `vera clean` run; the
  desktop then tells it where its new state lives.

Measured on a real deployment of this shape before relocation, the hub held
the largest archive footprint of the three, and the pure responder held
archives and nothing else -- which is the point: securing only the laptop
secures the least-affected machine.

### Retiring a container: `vera delete`

```bash
vera delete --dry-run oldproj        # list what would be deleted; changes nothing
vera delete oldproj scratch          # delete both after you type both names
vera delete -i                       # offer each container in ~/volume/ in turn
```

`vera delete` works on this machine only (`~/volume`, `~/mount`, `~/<name>`)
and never touches another machine or an SSD. Every name must have a
container file in `~/volume/`; if any does not, nothing happens. You see one
listing of everything that will go, then type every name (any order) to
confirm; anything else aborts with nothing changed, and there is no flag to
skip this. For each name, in order: the container is dismounted if mounted,
then its container file, its `~/mount/<name>` directory, and `~/<name>`
(only if that is the link into the mount; anything else there is reported
and left) are deleted. If a container cannot be dismounted (files held
open), that name is skipped with nothing of it removed, the others go
ahead, and the command exits 1.

With `-i`, containers are offered one at a time, each with its own listing:
type its name to delete it, or press Enter to skip it (a skip is not a
failure). With no names, `-i` offers every container in `~/volume/` except
the state vault, which is offered only when named.

For a mounted container the listing also shows what the other side of each
of its pairings still holds, read from the container's own Unison archives:
a container peer keeps its archive in that container, a plain peer in its
state vault. When both sides are on this machine (a container synced to a
local SSD or plain directory), both sides' state is in the container, so the
listing says that side's state goes with it. `vera delete` does not touch the
peer; it starts fresh if the same name is ever synced again.

`vera delete vera-state` retires the state vault, and with it every plain
(`-d`) directory's Unison state on this machine at once: each of those pairs
starts fresh, the vault's `kept/` area goes too, and `vera sync` refuses
plain directories here until you run `vera create --vault` again. Container
state is unaffected, and other mounted containers stay mounted. The listing
says all this before you type `vera-state`. Named with other containers, the
vault always goes last, even if an earlier name failed.

### Cleaning up: `vera clean`

`vera clean` removes vera's own dead residue on this machine, plaintext or
in the state vault: plaintext Unison files that vera or an earlier version
of it left behind, and what a container or `-d` directory you removed by
hand left behind. Plaintext state is removed, never moved:
a pair whose archive is removed starts fresh on its next sync. It never runs
Unison and reads each archive's recorded roots from its header.

```bash
vera clean --dry-run                         # list everything, classified; change nothing
vera clean                                   # delete dead residue after one confirmation
vera clean --retire notes                    # delete a kept directory's plaintext archives
vera clean --retire ~/home/.unison           # delete one listed stray directory
vera clean --retire ~/.unison/ar0123abcd     # delete one listed stray archive (with its fp/sc)
```

It sorts what it finds into five groups:

- **Dead** -- state vera never reads again: a dormant Unison directory
  (normally `~/Library/Application Support/Unison` once `~/.unison` exists),
  `unison.log*` in the Unison directory or `$HOME`, `fp*`/`sc*` files with no
  archive, stale `lk*` locks, `~/.vera-sync` (sync records from before
  v3.0.0, which named containers and their peers in plaintext), and every
  plaintext archive vera no longer uses: a container's (on any machine), a
  plain directory's on a machine that has a state vault (mounted or not),
  and any whose own directory no longer exists. Deleted after one
  confirmation (`--yes` skips it). With `--keep`, moved into the vault under
  `kept/<timestamp>/` instead.
- **Orphaned** -- what a container or `-d` directory removed by hand leaves
  behind: a dangling `~/<name>` link into `~/mount/<name>`, an empty
  `~/mount/<name>`, and archives in the state vault whose directory no
  longer exists. Deleted with the dead residue, under the same confirmation,
  `--yes`, `--dry-run` and `--keep`. The vault is read only while it is
  mounted; otherwise the listing says it was not inspected. An archive whose
  directory may come back (for example on a detached SSD) is listed and
  never deleted. To retire a `-d` directory you no longer sync, delete or
  move the directory, then run `vera clean`.
- **Kept** -- a plain directory's archive on a machine with no state vault.
  It may be what `vera sync --allow-unvaulted-peer` uses when another machine
  syncs into this one, so it is listed, not deleted. `--retire <name>`
  deletes every plaintext archive of that directory. If you later create a
  vault on this machine, these archives become dead, and those pairs start
  fresh on their next sync.
- **Stray** -- `.unison` directories elsewhere under your home directory than
  the one Unison uses (for example a copy that was synced into a
  subdirectory), `unison.log*` files below the top level of your home
  directory, and archives whose directories vera does not manage (for
  example a pair you sync with Unison yourself). vera never reads them, but a
  Unison setup of your own looks exactly the same, so they are listed, never
  deleted by default. Each is shown with what you need to decide, and
  `--retire <path>`, with the path as listed, deletes exactly that item (an
  archive with its `fp*`/`sc*`). The search covers all of your home
  directory except `~/Library` and the Trash, does not follow symlinks and
  does not enter mounted volumes, so on a large home directory it can take a
  while.
- **Report-only** -- outside vera's hands, printed with the commands to deal
  with them yourself (below).

`--retire <item>` takes exactly what this run's listing prints: a kept
directory's name or a stray path. It must match exactly one listed item, or
nothing changes and the run exits 1; it is repeatable, deletes only the named
items (not the dead residue), and follows the same confirmation, `--yes`,
`--dry-run` and `--keep` rules. A Unison directory inside a mounted container
is never scanned or touched.

Deleting unlinks a file; it does not overwrite the blocks, and FileVault is
the control for that layer. On macOS, deleting also does **not** immediately
remove the plaintext from local APFS snapshots, which typically keep it for
around 24 hours. Either wait for them to rotate, or list them with
`tmutil listlocalsnapshots /` and remove them with
`sudo tmutil deletelocalsnapshots <date>`, which is machine-wide and gives up
your local undo window. Whether a Time Machine destination also keeps a copy
depends on Time Machine's own retention; `vera clean` prints the
`tmutil isexcluded` check for each Unison directory.

`vera diag sync` also reports a dormant Unison directory, stray
`unison.log` files and stray Unison state (with the `vera clean --retire`
command for each), so a machine cannot look clean while keeping them.

### What stays, by design

- **Container files, mount points and mount symlinks** reveal container
  *names*. That is the layout every command depends on; choose names that are
  not topic-revealing if this matters to you.
- **`-d` directories** keep their Unison state in the state vault; since
  v3.0.0 a machine with no vault refuses to sync them (see "The state vault"
  above). Nothing of theirs stays outside it.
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
  mirror "empty" back and delete your local copy. If the remote's
  non-interactive ssh shell has no `veracrypt` on its PATH, the remote is
  treated as having nothing mounted: an info line, every container skipped,
  `-d` directories still synced. Name a remote plain directory with
  `--plain-peer <name>`; a remote with no state vault also needs
  `--allow-unvaulted-peer` to keep its side's Unison state in plaintext,
  and without it each such name is refused.
- **`-d` into an unmounted remote mount layer.** `vera sync -d <name>`
  skips the directory when remote `$HOME/<name>` is a symlink and `<name>` is
  not in the remote's currently-mounted container list -- writing there would
  land bytes in the mount-point host directory that get shadowed once the
  container is mounted. The probe does not inspect the link target, so it
  also fires on unrelated or stale symlinks (a hand-made
  `ln -s ~/Documents/notes ~/notes`, or one left by a container you have
  since retired). Mount the container there, or replace the remote symlink
  with a plain directory. `--plain-peer <name>` does not get past it: it
  declares the remote side plain, and a symlink is not (since v3.0.0). When
  the container *is* mounted, `-d <name>` proceeds and merges into the
  decrypted layer.
- **Container into a plain directory needs `--plain-peer`.** A name that is
  a mounted container here, synced with `-d` into a plain directory on the
  remote or the SSD, is skipped as
  `skipped: container to plain needs --plain-peer`: the sync would write
  decrypted content to an unencrypted directory. Add `--plain-peer <name>`
  if that is what you want.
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
- **Plaintext Unison state is refused (since v3.0.0).** A container or plain
  directory whose archives are still in the plaintext Unison directory, on
  either side, is not synced: `vera sync` records
  `refused: plaintext unison state (<sides>)`, names each side and
  `vera clean`, and exits non-zero. Run `vera clean` on each listed machine;
  the pair starts fresh on its next sync. A plain side on a machine with no
  state vault is refused as `refused: no state vault`, and a container or
  vault with no state directory as `refused: no state directory` (it was not
  fully initialized: unmount it and mount it again with `vera mount`), with
  `on <host>` for the far machine. There is no way to keep a container on
  plaintext Unison state. A brand-new container, or a new pairing with no
  archive anywhere, still syncs: its first archive is created in the state
  directory. Separately, `vera sync` skips the container, exiting non-zero,
  when it cannot read where the far machine keeps that container's archives
  (`skipped: remote state probe failed`), where guessing could point the far
  side at an empty archive. Under `--plain-peer <name>` the far side is a
  plain directory, so there is no container state to probe; its vault is
  probed instead. See "Where Unison keeps its state".
- **Forced recovery is explicit.** `vera sync -F <side>` overwrites the
  losing side unconditionally and makes you type the winning-side keyword
  at a per-volume prompt; it cannot run under `-q`. Use it only after one
  side has been wiped (see "Recovery" below).

### Diagnostics: inspect cache vs on-disk state

`vera diag` reads what vera sync recorded after each successful sync
and compares it against the actual `ar*` archive files in each side's
resolved Unison archive-dir. The record sits beside the side's Unison
state -- in the container, or the state vault for a `-d` directory --
one per target, so with `-r user@host` it compares against that peer's
record, and otherwise against the most recent one (listing the other
targets). It is read-only -- it never invokes Unison or vera sync
-- and is safe to run at any time.

```bash
vera diag sync                       # all locally-mounted containers, local side only
vera diag sync personal              # one container
vera diag sync -r user@host          # add remote-side probe over SSH
vera diag sync --all -r user@host    # every name with a sync record, both sides
vera diag profile                    # which baseline entries each profile is missing
```

The output groups by container and ends with a findings line. "No
findings" is the healthy state; surfaced findings name the specific
drift (empty cached hash with archives present on disk, cached hash
not matching any on-disk archive, mismatched local/remote
Unison-dirs, etc.) with enough context to act on.

`vera diag sync` also reports each side's placement: `relocated` (in the
container), `vault` (a plain directory whose state is in the state vault),
`legacy` (still in the plaintext Unison directory, so `vera sync` refuses it
until `vera clean` runs there), or `none` (no state directory: unmount and
mount again). Placement is read from the
archives themselves, so it works on a machine that only ever receives syncs
and so keeps no sync records; there the cache comparisons are skipped. It
also lists residue: a dormant Unison directory and stray `unison.log` files,
which `vera clean` removes, and stray Unison state elsewhere under your home
directory, which it only reports (each with the `vera clean --retire`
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
