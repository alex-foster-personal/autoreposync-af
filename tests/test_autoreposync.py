"""Behaviour tests against throwaway git repositories. Standard library only.

Remote machines are played by a fake `ssh` on PATH that runs the command
locally with that host's own HOME.
"""

import json
import os
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "scripts" / "autoreposync.sh"

FAKE_SSH = """#!/bin/sh
while [ "$1" = "-o" ]; do shift 2; done
host="${1%%.*}"; shift
[ -d "$FAKE_HOSTS/$host" ] || exit 255
HOME="$FAKE_HOSTS/$host" XDG_STATE_HOME="$FAKE_HOSTS/$host/state" exec sh -c "${FAKE_LOGIN_PRELUDE-}$1"
"""


class SyncTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        (bin_dir / "ssh").write_text(FAKE_SSH)
        (bin_dir / "ssh").chmod(0o755)
        self.hosts = self.tmp / "hosts"
        self.home = self.hosts / "laptop"
        self.home.mkdir(parents=True)
        self.env = {
            "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
            "HOME": str(self.home),
            "XDG_STATE_HOME": str(self.home / "state"),
            "TMPDIR": str(self.tmp),
            "FAKE_HOSTS": str(self.hosts),
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "Example Person",
            "GIT_AUTHOR_EMAIL": "person@example.com",
            "GIT_COMMITTER_NAME": "Example Person",
            "GIT_COMMITTER_EMAIL": "person@example.com",
            "AUTOREPOSYNC_HOST": "laptop",
            "AUTOREPOSYNC_CONFIG": str(self.tmp / "test.conf"),
        }
        self.origin = self.tmp / "origin.git"
        self.git(self.tmp, "init", "-q", "--bare", str(self.origin))
        self.git(self.origin, "symbolic-ref", "HEAD", "refs/heads/main")
        self.author = self.tmp / "author"
        self.git(self.tmp, "clone", "-q", str(self.origin), str(self.author))
        self.git(self.author, "symbolic-ref", "HEAD", "refs/heads/main")
        self.commit("readme.txt", "one")
        self.local = self.clone(self.home / "project")
        self.config()

    def git(self, cwd, *args):
        done = subprocess.run(["git", *args], cwd=cwd, env=self.env, check=True,
                              capture_output=True, text=True)
        return done.stdout.strip()

    def clone(self, path):
        self.git(self.tmp, "clone", "-q", str(self.origin), str(path))
        return path

    def commit(self, name, text):
        (self.author / name).write_text(text)
        self.git(self.author, "add", name)
        self.git(self.author, "commit", "-q", "-m", f"change {name}")
        self.git(self.author, "push", "-q", "origin", "HEAD:main")
        return self.head(self.author)

    def head(self, repo):
        return self.git(repo, "rev-parse", "HEAD")

    def config(self, extra="", targets="laptop", runners="laptop"):
        (self.tmp / "test.conf").write_text(
            f'TARGETS="{targets}"\nRUNNERS="{runners}"\n'
            "LAPTOP_CHECKOUT='$HOME/project'\nLAPTOP_SSH=laptop.example.com\n"
            "DESKTOP_CHECKOUT='$HOME/project'\nDESKTOP_SSH=desktop.example.com\n"
            + extra)

    def run_tool(self, *args, **env):
        return subprocess.run(["bash", str(SCRIPT), *args], env={**self.env, **env},
                              capture_output=True, text=True, timeout=90)

    def once(self):
        done = self.run_tool("--once")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return done.stdout

    def status(self):
        path = self.home / "state" / "autoreposync-af" / "default" / "status.json"
        return json.loads(path.read_text())["targets"]

    def test_fast_forwards_a_clean_checkout(self):
        new = self.commit("readme.txt", "two")
        self.once()
        self.assertEqual(self.head(self.local), new)
        self.assertEqual(self.status()["laptop"]["reachable"], "ok")
        self.assertIn("behind_ge=0", self.status()["laptop"]["status"])

    def test_leaves_a_dirty_checkout_alone_but_fetches(self):
        old = self.head(self.local)
        (self.local / "notes.txt").write_text("work in progress")
        new = self.commit("readme.txt", "two")
        out = self.once()
        self.assertEqual(self.head(self.local), old)
        self.assertEqual(self.git(self.local, "rev-parse", "origin/main"), new)
        self.assertIn("working tree is dirty", out)

    def test_leaves_a_feature_branch_alone(self):
        self.git(self.local, "checkout", "-q", "-b", "feature")
        old = self.head(self.local)
        self.commit("readme.txt", "two")
        self.assertIn("not on main", self.once())
        self.assertEqual(self.head(self.local), old)

    def test_detached_head_needs_opt_in(self):
        self.git(self.local, "checkout", "-q", "--detach")
        old = self.head(self.local)
        new = self.commit("readme.txt", "two")
        self.once()
        self.assertEqual(self.head(self.local), old)
        self.config("LAPTOP_SYNC_DETACHED=1\n")
        self.once()
        self.assertEqual(self.head(self.local), new)

    def test_syncs_a_remote_target_and_reports_an_unreachable_one(self):
        remote = self.hosts / "desktop"
        remote.mkdir()
        self.clone(remote / "project")
        new = self.commit("readme.txt", "two")
        self.config('BOX_CHECKOUT=/srv/example\nBOX_SSH=absent.example.com\n',
                    targets="laptop desktop box")
        self.once()
        self.assertEqual(self.head(remote / "project"), new)
        self.assertTrue(self.status()["box"]["reachable"].startswith("unreachable"))

    def test_env_command_runs_only_when_a_listed_path_changes(self):
        # Quotes in the command check that it reaches the target intact.
        self.config("ENV_PATHS='deps.txt'\n"
                    "ENV_COMMAND=\"echo 'it ran' >> \\\"$HOME/ran.log\\\"\"\n")
        log = self.home / "ran.log"
        self.commit("readme.txt", "two")
        self.once()
        self.assertFalse(log.exists())
        self.commit("deps.txt", "example-package")
        self.once()
        self.once()
        self.assertEqual(log.read_text(), "it ran\n")

    def test_env_paths_work_when_the_remote_login_shell_does_not_split_words(self):
        # zsh does not split unquoted variables; an empty IFS behaves the same.
        remote = self.hosts / "desktop"
        remote.mkdir()
        self.clone(remote / "project")
        self.config("ENV_PATHS='deps.txt lock.txt'\nENV_COMMAND='touch \"$HOME/ran\"'\n",
                    targets="laptop desktop")
        self.commit("lock.txt", "example-package")
        done = self.run_tool("--once", FAKE_LOGIN_PRELUDE="IFS=; ")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertTrue((remote / "ran").exists(), done.stdout)

    def test_checkout_paths_are_never_run_as_shell_code(self):
        name = "it's $(touch pwned) `touch pwned` \"x"
        remote = self.hosts / "desktop"
        remote.mkdir()
        self.clone(remote / name)
        new = self.commit("readme.txt", "two")
        quoted = "'$HOME/" + name.replace("'", "'\\''") + "'"
        self.config(f"DESKTOP_CHECKOUT={quoted}\n", targets="laptop desktop")
        self.once()
        self.assertEqual(self.head(remote / name), new)
        self.assertEqual(list(self.tmp.rglob("pwned")), [])

    def test_command_over_the_deadline_is_killed_and_retried(self):
        flag = self.home / "slow"
        flag.write_text("")
        self.config("ENV_PATHS=deps.txt\nRS_TARGET_DEADLINE_S=5\n"
                    "ENV_COMMAND='if [ -e \"$HOME/slow\" ]; then sleep 60; fi; touch \"$HOME/done\"'\n")
        new = self.commit("deps.txt", "example-package")
        self.assertIn("deadline", self.once())
        self.assertEqual(self.head(self.local), new)
        self.assertFalse((self.home / "done").exists())
        flag.unlink()
        self.once()
        self.assertTrue((self.home / "done").exists())

    def test_refuses_to_start_beside_a_peer_daemon(self):
        state = self.hosts / "desktop" / "state" / "autoreposync-af" / "default"
        state.mkdir(parents=True)
        # This test process stands in for the peer's live daemon.
        (state / "autoreposync.pid").write_text(str(os.getpid()))
        self.config(targets="laptop desktop", runners="laptop desktop")
        done = self.run_tool()
        self.assertEqual(done.returncode, 1)
        self.assertIn("already runs on desktop", done.stderr)
        self.assertEqual(self.run_tool(AUTOREPOSYNC_SUPERVISED="1").returncode, 0)
        self.assertIn("desktop: RUNNING", self.run_tool("status").stdout)

    def test_daemon_starts_syncs_and_stops(self):
        new = self.commit("readme.txt", "two")
        daemon = subprocess.Popen(["bash", str(SCRIPT)], env=self.env,
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(daemon.kill)
        status = self.home / "state" / "autoreposync-af" / "default" / "status.json"
        for _ in range(60):
            if status.exists():
                break
            time.sleep(0.5)
        self.assertEqual(self.head(self.local), new)
        self.assertIn("RUNNING", self.run_tool("status").stdout)
        self.assertIn("stopped local instance",
                      self.run_tool("stop", RS_STOP_PUBLISH_DEADLINE_S="1").stdout)
        daemon.wait(timeout=30)

    def test_configuration_errors_are_clear(self):
        missing = self.run_tool("--once", AUTOREPOSYNC_CONFIG=str(self.tmp / "none.conf"))
        self.assertIn("no config file", missing.stderr)
        self.config("ENV_COMMAND=true\n")
        self.assertIn("ENV_PATHS", self.run_tool("--once").stderr)
        self.config(targets="laptop box")
        self.assertIn("BOX_CHECKOUT", self.run_tool("--once").stderr)
        self.assertEqual(self.run_tool("--help").returncode, 0)

    def test_the_example_config_loads(self):
        example = SCRIPT.parent.parent / "examples" / "example.conf"
        done = self.run_tool("print-snippet", "/srv/example",
                             AUTOREPOSYNC_CONFIG=str(example))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("git fetch", done.stdout)


if __name__ == "__main__":
    unittest.main()
