"""Measure CPU, memory, wakeups and how long it takes the helper to report a change."""

import ctypes
import select
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from urllib.parse import quote


def measure(executable: Path, root: Path) -> None:
    lib = ctypes.CDLL(None, use_errno=True)
    timebase = (ctypes.c_uint32 * 2)()
    lib.mach_timebase_info(ctypes.byref(timebase))
    millis = timebase[0] / timebase[1] / 1e6
    proc = subprocess.Popen([executable], stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    def usage() -> tuple[float, int, int, float, float]:
        # rusage_info_v2 in sys/resource.h, beginning with a 16-byte UUID.
        r = (ctypes.c_uint64 * 20)()
        if lib.proc_pid_rusage(proc.pid, 2, ctypes.byref(r)) != 0:
            raise OSError(ctypes.get_errno(), "proc_pid_rusage")
        return (r[2] + r[3]) * millis, r[4], r[5], r[8] / 2**20, r[9] / 2**20

    def sample(label: str) -> None:
        cpu, package, interrupts, resident, footprint = usage()
        print(f"{label} {time.monotonic() - start:.3f} s, CPU {cpu - before[0]:.3f} ms, "
              f"package/interrupt wakeups {package - before[1]}/{interrupts - before[2]}, "
              f"RSS {resident:.2f} MiB, footprint {footprint:.2f} MiB")

    def send(line: str) -> None:
        proc.stdin.write((line + "\n").encode())
        proc.stdin.flush()

    def expect(line: str) -> None:
        if not select.select([proc.stdout], [], [], 5)[0] or proc.stdout.readline() != (line + "\n").encode():
            raise RuntimeError(f"expected {line}")

    def drain() -> list[bytes]:
        send("CHANGES a")
        paths = []
        notifications = 0
        while (line := proc.stdout.readline()) != b"DONE\n":
            if line.startswith(b"CHANGES "):
                notifications += 1
                continue
            if not line.startswith(b"RECURSIVE "):
                raise RuntimeError(line)
            paths.append(line)
        if notifications:
            print(f"{notifications} additional wakeups")
        return paths

    try:
        print(executable)
        send("VERSION 1")
        expect("VERSION 1")
        send(f"START a {quote(str(root))} ")
        expect("OK")
        send("DONE")
        time.sleep(0.5)
        drain()
        send("WAIT a")
        start, before = time.monotonic(), usage()
        time.sleep(15)
        sample("idle")

        latency = []
        for i in range(20):
            if i:
                send("WAIT a")
            t = time.monotonic()
            (root / str(i)).touch()
            expect("CHANGES a")
            latency.append((time.monotonic() - t) * 1000)
            time.sleep(0.2)
            if f"RECURSIVE {i}\n".encode() not in drain():
                raise RuntimeError("missing change")
        print(f"touch to wake ms, median {statistics.median(latency):.2f}, "
              f"p95 {sorted(latency)[18]:.2f}, max {max(latency):.2f}")

        start, before = time.monotonic(), usage()
        send("WAIT a")
        for i in range(10_000):
            (root / f"burst-{i}").touch()
        expect("CHANGES a")
        time.sleep(0.5)
        paths = drain()
        sample(f"10k creates + 0.5 s settle + drain ({len(paths)} reports)")
        if len(paths) == 1:
            print(paths[0].decode().rstrip("\n"))
    finally:
        proc.terminate()
        proc.wait(timeout=5)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as folder:
        measure(Path(sys.argv[1]).resolve(), Path(folder).resolve())
