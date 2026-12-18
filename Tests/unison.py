"""Run the installed copy of Unison with two temporary replicas and our helper."""

import os
import re
import shutil
import subprocess
import tempfile
import time
import unittest
from collections.abc import Callable
from pathlib import Path
from urllib.parse import unquote


class WatchSync(unittest.TestCase):
    def launch(self, *, cycle: bool = False) -> None:
        unison = shutil.which("unison")
        self.assertIsNotNone(unison)
        self.assertIn("unison version 2.54.0 ", subprocess.check_output([unison, "-version"], text=True))
        work = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.left, self.right, state = (work / name for name in ("left", "right", "state"))
        for folder in (self.left, self.right, state):
            folder.mkdir()
        # Unison looks for the versioned name first, even if there's a plain one next to it.
        helper = work / "unison-fsmonitor-2.54"
        helper.symlink_to(Path(".build/release/unison-fsmonitor").resolve(strict=True))
        self.log = work / "trace"
        self.branch = "missing/intermediate/tree"
        (self.left / "seed").mkdir()
        (self.left / "seed/file").write_text("initial")
        for replica in (self.left, self.right):
            target = work / (replica.name + "-external")
            (target / "stage").mkdir(parents=True)
            (target / "data").mkdir()
            route = f"../{target.name}/stage/../data"
            (replica / "link").symlink_to("link" if cycle else route)
        self.proc = subprocess.Popen(
            [unison, str(self.left), str(self.right), "-ui", "text", "-batch", "-repeat", "watch",
             "-log=false", "-confirmbigdel=false", "-debug", "fswatch+",
             "-path", self.branch, "-path", "seed/file", "-path", "link", "-follow", "Path link"],
            cwd=work, env=dict(HOME=str(work), UNISON=str(state), TMPDIR=str(work),
                               PATH=f"{work}:/usr/bin:/bin", LANG="en_US.UTF-8"),
            stdout=self.enterContext(self.log.open("w")), stderr=subprocess.STDOUT,
        )
        self.addCleanup(self.stop)
        if cycle:
            self.assertEqual(self.proc.wait(timeout=5), 3)
            trace = self.log.read_text()
            self.assertIn(f"'{helper}' ...found", trace)
            self.assertIn(">> ERROR Too%20many%20links", trace)
            self.assertIn("Filesystem watcher error", trace)
            return
        self.idle()
        child = subprocess.check_output(["pgrep", "-P", str(self.proc.pid)], text=True).strip()
        command = subprocess.check_output(["ps", "-p", child, "-o", "command="], text=True).strip()
        self.assertEqual(Path(command).resolve(), helper.resolve())
        self.assertEqual((self.right / "seed/file").read_text(), "initial")
        self.assertTrue(list(state.glob("ar*")))
        self.hashes = {Path(unquote(root)): key for key, root in
                       re.findall(r"<< START (\w+) (\S+) ", self.log.read_text())}
        self.assertEqual(set(self.hashes), {self.left, self.right})

    def stop(self) -> None:
        self.proc.terminate()
        self.proc.wait(timeout=5)

    def idle(self, offset: int = 0) -> str:
        # Unison's own writes can wake it up again. Wait for both replicas to settle.
        until = time.monotonic() + 12
        while time.monotonic() < until and self.proc.poll() is None:
            data = self.log.read_text()[offset:]
            wire = [s for s in data.splitlines() if s.startswith("[fswatch+]")]
            if len(wire) >= 2 and all("<< WAIT " in s for s in wire[-2:]):
                time.sleep(0.35)
                if self.log.read_text()[offset:] == data:
                    return data
            time.sleep(0.03)
        self.fail(self.log.read_text()[-3000:])

    def sync(self, source: Path, path: str, change: Callable[[], object]) -> None:
        offset = len(self.log.read_text())
        change()
        report = self.idle(offset)
        key = self.hashes[source]
        # An unrelated scan could pick this up later. Check the very first report.
        self.assertEqual(re.findall(r">> CHANGES (.+)", report)[0], key, report)
        block = report.split(f"<< CHANGES {key}\n", 1)[1].split(">> DONE", 1)[0]
        paths = [unquote(s) for s in re.findall(r">> RECURSIVE (.*)", block)]
        self.assertIn(path, paths, report)
        self.assertNotIn("", paths, report)
        self.assertNotIn("<< RESET", report)

    def test_link_registration_failure(self) -> None:
        self.launch(cycle=True)

    def test_data_volume_link(self) -> None:
        self.launch()
        target = self.left.parent / "left-external/data"
        alias = Path("/System/Volumes/Data" + str(target))
        if not alias.exists() or not alias.samefile(target):
            self.skipTest("The temporary directory isn't on the macOS Data volume")
        replacement = self.left.parent / "replacement"
        replacement.symlink_to(alias)
        self.sync(self.left, "link", lambda: replacement.replace(self.left / "link"))
        self.sync(self.left, "link/event", lambda: (target / "event").write_text("new"))
        self.assertEqual((self.right / "link/event").read_text(), "new")

    def test_redirect_before_dotdot(self) -> None:
        self.launch()
        base = self.left.parent / "left-external"
        alt = self.left.parent / "alt"
        (alt / "stage").mkdir(parents=True)
        (alt / "data").mkdir()

        def redirect() -> None:
            (base / "stage").rename(base / "old")
            (base / "stage").symlink_to("../alt/stage")

        self.sync(self.left, "link", redirect)
        self.assertEqual((self.left / "link").resolve(), alt / "data")
        self.sync(self.left, "link/new", lambda: (alt / "data/new").write_text("new route"))
        self.assertEqual((self.right / "link/new").read_text(), "new route")

    def test_watch(self) -> None:
        self.launch()
        a, b = self.left / self.branch, self.right / self.branch
        # Neither side has the directory or any of its parents yet.
        self.sync(self.left, self.branch, lambda: a.mkdir(parents=True))
        self.assertTrue(b.is_dir())
        for source, here, there in [(self.left, a, b), (self.right, b, a)]:
            other = self.right if source == self.left else self.left
            name = "café % +.txt"
            path = self.branch + "/" + name
            self.sync(source, path, lambda: (here / name).write_text("one"))
            self.assertEqual((there / name).read_text(), "one")
            self.sync(other, path, lambda: (there / name).write_text("longer contents"))
            self.assertEqual((here / name).read_text(), "longer contents")
            self.sync(source, self.branch + "/new", lambda: (here / name).rename(here / "new"))
            self.assertFalse((there / name).exists())
            self.assertEqual((there / "new").read_text(), "longer contents")
            self.sync(other, self.branch + "/new", (there / "new").unlink)
            self.assertFalse((here / "new").exists())

        # Once the directory's back, a separate edit should still wake Unison up.
        away = self.left.parent / "away"
        self.sync(self.left, self.branch, lambda: (self.left / "missing").rename(away))
        self.assertFalse(b.exists())
        self.sync(self.left, self.branch, lambda: away.rename(self.left / "missing"))
        self.assertTrue(b.is_dir())
        self.sync(self.left, self.branch + "/after", lambda: (a / "after").write_text("back"))
        self.assertEqual((b / "after").read_text(), "back")

        replacement = self.left.parent / "replacement"
        replacement.write_text("atomic replacement")
        self.sync(self.right, "seed/file", lambda: os.replace(replacement, self.right / "seed/file"))
        self.assertEqual((self.left / "seed/file").read_text(), "atomic replacement")
        self.sync(self.right, "seed/file", lambda: (self.right / "seed/file").write_text("again"))
        self.assertEqual((self.left / "seed/file").read_text(), "again")
        self.sync(self.left, "link/outside", lambda: (self.left / "link/outside").write_text("external"))
        self.assertEqual((self.right / "link/outside").read_text(), "external")


if __name__ == "__main__":
    unittest.main()
