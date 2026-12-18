"""Talk to the release build the same way Unison does."""

import os
import select
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from urllib.parse import quote, unquote


class Helper(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.root = self.temp / "my root %"
        self.root.mkdir()
        self.proc = self.enterContext(subprocess.Popen(
            [".build/release/unison-fsmonitor"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, bufsize=0,
        ))
        self.addCleanup(self.stop)
        self.buffer = b""
        self.assertEqual(self.read(), "VERSION 1")
        self.send("VERSION 1")

    def stop(self) -> None:
        if self.proc.poll() is None:
            self.proc.stdin.close()
            try:
                self.assertEqual(self.proc.wait(timeout=2), 0)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                raise

    def send(self, command: str) -> None:
        self.proc.stdin.write((command + "\n").encode())

    def read(self) -> str:
        while b"\n" not in self.buffer:
            self.assertTrue(select.select([self.proc.stdout], [], [], 3)[0], "monitor stalled")
            data = os.read(self.proc.stdout.fileno(), 65536)
            self.assertTrue(data, "unexpected EOF")
            self.buffer += data
        line, self.buffer = self.buffer.split(b"\n", 1)
        return line.decode()

    def ack(self, command: str) -> None:
        self.send(command)
        self.assertEqual(self.read(), "OK")

    def start(self, name: str = "a", path: str = "") -> None:
        self.ack(f"START {name} {quote(str(self.root))} {quote(path)}")

    def changes(self, name: str = "a") -> set[str]:
        self.send(f"CHANGES {name}")
        paths = set()
        while (line := self.read()) != "DONE":
            self.assertTrue(line.startswith("RECURSIVE "), line)
            paths.add(unquote(line.split(" ", 1)[1]))
        return paths

    def settle(self, name: str = "a") -> set[str]:
        time.sleep(0.35)
        return self.changes(name)

    def test_wait_scan_overlap_and_reset(self) -> None:
        sub = self.root / "sub"
        sub.mkdir()
        time.sleep(0.35)  # Let the mkdir event through before we start.
        self.start()
        self.send("DONE")
        self.send("WAIT a")
        self.start("b", "sub")  # START should cancel the wait and get an OK straight away.
        (sub / "during").touch()
        time.sleep(0.35)
        self.ack("DIR ")
        self.send("DONE")
        self.start("a", "sub/during")
        self.send("DONE")
        self.assertIn("sub/during", self.changes("a"))
        self.send("WAIT b")
        self.assertEqual(self.read(), "CHANGES b")
        self.assertIn("sub/during", self.changes("b"))
        self.send("WAIT a")
        self.send("WAIT b")
        name = "hash# +% \t\n🎵"
        (sub / name).touch()
        self.assertIn(self.read(), ["CHANGES a", "CHANGES b", "CHANGES a b"])
        self.assertEqual(self.settle("b"), {"sub/" + name})
        self.send("RESET a")
        self.assertEqual(self.changes("a"), set())
        self.send("WAIT b")
        (sub / "next").touch()
        self.assertEqual(self.read(), "CHANGES b")
        self.assertEqual(self.changes("b"), {"sub/next"})
        self.send("WAIT b")  # Closing stdin should still stop the helper.

    def test_missing_and_replaced_root(self) -> None:
        self.start(path="one/two")
        self.send("DONE")
        self.settle()
        self.send("WAIT a")
        (self.root / "one-more").mkdir()
        self.assertEqual(self.settle(), set())
        watched = self.root / "one/two"
        watched.mkdir(parents=True)
        self.assertEqual(self.settle(), {"one/two"})
        old = self.temp / "old"
        self.send("WAIT a")
        self.root.rename(old)
        self.assertEqual(self.read(), "CHANGES a")
        self.assertEqual(self.settle(), {"one/two"})
        watched.mkdir(parents=True)
        self.assertEqual(self.settle(), {"one/two"})
        shutil.rmtree(watched)
        self.assertEqual(self.settle(), {"one/two"})
        (old / "one/two").rename(watched)
        self.assertEqual(self.settle(), {"one/two"})
        (watched / "later").touch()
        self.assertEqual(self.settle(), {"one/two/later"})

    def test_link_chain_retarget_and_retirement(self) -> None:
        first, second = self.temp / "first", self.temp / "second"
        first.mkdir()
        hop = self.temp / "hop"
        hop.symlink_to("first")
        (self.root / "link").symlink_to("../hop")
        self.start()
        self.ack("LINK link")
        self.send("DONE")
        self.settle()
        (first / "x").touch()
        self.assertEqual(self.settle(), {"link/x"})
        new = self.temp / "new"
        new.symlink_to("second")
        new.replace(hop)
        self.assertEqual(self.settle(), {"link"})
        second.mkdir()
        self.assertEqual(self.settle(), {"link"})
        (second / "y").touch()
        self.assertEqual(self.settle(), {"link/y"})
        self.start(path="link")
        self.send("DONE")  # Unison didn't ask us to follow the link this time.
        self.assertEqual(self.changes(), set())
        (second / "stale").touch()
        self.assertEqual(self.settle(), set())

    def test_link_replacement(self) -> None:
        link = self.root / "current"
        targets = [self.temp / name for name in ("first", "second")]
        for target in targets:
            target.mkdir()
        link.symlink_to(targets[0])
        self.start()
        self.ack("LINK current")
        self.send("DONE")
        self.settle()
        for count, interval in [(15, 0.1), (100, 0)]:
            for i in range(count):
                link.unlink()
                link.symlink_to(targets[i % 2])
                if interval:
                    time.sleep(interval)
            self.assertIn("current", self.settle())
            # The last replacement may be the last event we get on the link itself.
            name = f"after-{count}"
            (targets[(count - 1) % 2] / name).touch()
            self.assertEqual(self.settle(), {f"current/{name}"})

    def test_overlapping_start_through_link(self) -> None:
        external = self.temp / "external"
        (external / "part").mkdir(parents=True)
        (self.root / "bridge").symlink_to(external)
        self.start()
        self.send("DONE")
        # START can take us through a symlink before we've seen a LINK.
        # Unison only sends LINK once it's scanning.
        self.start(path="bridge/part")
        self.send("DONE")
        self.settle()
        (external / "part/file").touch()
        self.assertEqual(self.settle(), {"bridge/part/file"})

    def test_change_during_output(self) -> None:
        self.start()
        self.send("DONE")
        self.settle()
        # Send enough to fill the pipe so we can make another edit mid-reply.
        for i in range(1800):
            (self.root / f"{i:0100}").touch()
        time.sleep(0.5)
        self.send("CHANGES a")
        self.assertTrue(self.read().startswith("RECURSIVE "))
        (self.root / "later").touch()
        time.sleep(0.3)
        count = 1
        while self.read() != "DONE":
            count += 1
        self.assertEqual(count, 1800)
        self.send("WAIT a")
        self.assertEqual(self.read(), "CHANGES a")
        self.assertEqual(self.changes(), {"later"})

    def test_root_replacement_burst(self) -> None:
        changing, stage, old, stable = (self.root / x for x in ("changing", "stage", "old", "stable"))
        for d in (changing, stage, stable):
            d.mkdir()
            (d / "file").touch()
        for name in ("changing", "stable"):
            self.start(path=name)
            self.send("DONE")
        self.settle()
        self.send("WAIT a")
        for _ in range(100):
            changing.rename(old)
            stage.rename(changing)
            old.rename(stage)
        self.assertEqual(self.read(), "CHANGES a")
        self.assertEqual(self.settle(), {"changing"})
        # Make a fresh edit under each path once things have settled down.
        self.start(path="changing")
        self.send("DONE")
        self.settle()
        (changing / "new").touch()
        (stable / "other").touch()
        self.assertEqual(self.settle(), {"changing/new", "stable/other"})

    def test_root_spelling(self) -> None:
        path = self.root / "example"
        path.mkdir()
        sensitive = not (self.root / "Example").exists()
        for name in ("example", "Example", "EXAMPLE", "eXample"):
            if sensitive:
                path = self.root / name
                path.mkdir(exist_ok=True)
            else:
                path = path.rename(self.root / name)
            self.start(path=name)
            self.send("DONE")
            self.settle()
        (path / "file").touch()
        self.assertEqual(self.settle(), {"eXample/file"})
        if sensitive:
            (self.root / "example/other").touch()
            self.assertEqual(self.settle(), {"example/other"})

    def test_edit_immediately_after_ack(self) -> None:
        time.sleep(0.35)
        self.start()
        (self.root / "during").touch()
        self.ack("DIR ")
        self.send("DONE")
        self.start("b", "elsewhere")
        self.send("DONE")
        self.send("RESET b")
        self.send("WAIT a")
        self.assertEqual(self.read(), "CHANGES a")
        self.assertEqual(self.settle(), {"during"})

    def test_registration_failure(self) -> None:
        self.send(f"START a {quote(str(self.root))} " + "a" * 300)
        self.assertTrue(self.read().startswith("ERROR "))
        self.assertEqual(self.proc.wait(timeout=2), 1)
        self.assertIn(str(self.root), self.proc.stderr.read().decode())

    def test_link_failure_between_commands(self) -> None:
        link = self.root / "current"
        link.symlink_to("target")
        self.start()
        self.ack("LINK current")
        self.send("DONE")
        self.settle()
        replacement = self.temp / "replacement"
        replacement.symlink_to("current")
        replacement.replace(link)
        reason = f"Too many links at {link}"
        self.assertEqual(unquote(self.read()), f"ERROR {reason}")
        self.assertEqual(self.proc.wait(timeout=2), 1)
        self.assertEqual(self.proc.stderr.read().decode(), f"unison-fsmonitor: {reason}\n")


if __name__ == "__main__":
    unittest.main()
