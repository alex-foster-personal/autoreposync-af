# autoreposync-af

A small bash daemon that keeps the checkouts of a git repository fast-forwarded to one branch, on your own machine and on others it reaches over ssh. It is for people who work across several machines and want idle clones kept current without anything touching work in progress.

Started Mon 31 Aug 2026 as a private tool. This public copy was cleaned up and published, with a fresh history, on Wed 23 Dec 2026.

![One pass updates the idle copies of a repository on three machines, leaves the one with unfinished work alone, and updates it once it is tidy.](docs/demo.svg)

## Requirements

- macOS or Linux, with bash (3.2 or newer), git, ssh, awk and the usual POSIX tools.
- Each checkout already cloned, with a remote called `origin` that it can fetch without a password prompt.
- For other machines: key-based ssh from the machine running the daemon, and a POSIX-compatible login shell (sh, bash, zsh) on the far side.
- Python 3, only to run the tests.

## Install

Nothing is copied or registered. Clone and run it from the clone:

```sh
git clone https://github.com/alex-foster-personal/autoreposync-af.git
cd autoreposync-af
mkdir -p ~/.config/autoreposync-af
cp examples/example.conf ~/.config/autoreposync-af/default.conf
```

Edit that file. The example is made up and will not run unchanged. The config is a bash file that gets executed, so only use one you trust.

The smallest useful config, one machine only:

```sh
TARGETS="laptop"
RUNNERS="laptop"
LAPTOP_HOSTNAME="example-laptop*"   # match: hostname (macOS: scutil --get ComputerName)
LAPTOP_CHECKOUT='$HOME/code/example-project'
```

## Use

```sh
scripts/autoreposync.sh --once       # one pass, then exit
scripts/autoreposync.sh              # run in the foreground, a pass every TICK_SECONDS
nohup scripts/autoreposync.sh >/dev/null 2>&1 &   # run in the background
scripts/autoreposync.sh status       # where it is running, and recent log lines
scripts/autoreposync.sh stop         # stop the daemon on this machine
scripts/autoreposync.sh --takeover   # stop it on the other runners and run it here
```

A second repository gets its own config file and its own daemon:

```sh
AUTOREPOSYNC_PROFILE=notes scripts/autoreposync.sh --once
# reads ~/.config/autoreposync-af/notes.conf
```

To run a command after a pull that changes certain files, add to the config:

```sh
ENV_PATHS="package.json package-lock.json"
ENV_COMMAND='npm ci'
```

`ENV_COMMAND` runs with `sh -c` at the top of the checkout, on every target where it is not turned off with `<TARGET>_ENV_WORK=0`.

Environment variables:

| Variable | Meaning |
| --- | --- |
| `AUTOREPOSYNC_PROFILE` | which config and state directory to use, default `default` |
| `AUTOREPOSYNC_CONFIG` | path to a config file, instead of the profile path |
| `AUTOREPOSYNC_HOST` | say which runner this machine is, instead of matching its name |
| `AUTOREPOSYNC_SUPERVISED=1` | exit 0, not 1, when refusing to start because a daemon already runs; for a supervisor that restarts on failure |

## How it works

Each tick, for every target, the daemon sends a shell program to that machine (or runs it locally). The program:

1. fetches the branch, which changes refs only;
2. records the branch, HEAD, number of changed files and how far behind it is;
3. stops there unless the checkout is clean and on the branch (or a clean detached HEAD, with `<TARGET>_SYNC_DETACHED=1`). The one exception: `ENV_COMMAND` work left unfinished by an earlier pull is still run;
4. otherwise runs `git merge --ff-only`. It never creates merge commits, rebases, stashes or resets.

If `ENV_COMMAND` is set, the pulled range is noted in the git directory before the merge, so a run cut off part way is tried again on a later tick.

Every target gets a deadline (`RS_TARGET_DEADLINE_S`, 300 seconds by default), so a stalled fetch cannot hold up the daemon for ever.

Before starting, the daemon asks the other runners whether one is already running there, and refuses to start if so.

State lives in `${XDG_STATE_HOME:-~/.local/state}/autoreposync-af/<profile>/`: `status.json`, the log, the pid file and a copy of the last measurements.

## Test

```sh
python3 -m unittest discover -s tests -v
```

The tests use temporary repositories and a stand-in for `ssh`. They take about a minute.

## Uninstall

Run `scripts/autoreposync.sh stop` (once per profile, with `AUTOREPOSYNC_PROFILE` set, on each machine that runs the daemon), then delete the clone, `~/.config/autoreposync-af` and `~/.local/state/autoreposync-af`. Targets keep a few `autoreposync-pending-env*` files inside their git directory if `ENV_COMMAND` was used; they can be deleted.

## Known gaps

- No service file is included. Starting it at login is up to you.
- The deadline ends the local `ssh` process. A command already running on a remote machine may carry on.
- A failing `ENV_COMMAND` is logged and not retried until the listed files change again. One that always overruns the deadline is retried every tick.
- The single-daemon check is not a real distributed lock. Two runners started at the same moment, or while one is unreachable, can both run.
- The other runners must use the same profile name, and their remote sessions must see the same `XDG_STATE_HOME` as their daemon.
- The pid file check can be fooled if the system reuses the pid.
- The log is never rotated.
- Tests never connect to a real server; `ssh` is faked.
- Windows is not supported outside WSL.

## Licence

Apache-2.0, see [LICENSE](LICENSE). Copyright 2026 Alex Foster.
