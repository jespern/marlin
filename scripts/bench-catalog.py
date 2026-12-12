"""Measure process-to-exit catalog latency against an isolated, warm daemon."""
import argparse
import math
from pathlib import Path
import sqlite3
import statistics
import subprocess
import tempfile
import time


def measure(binary, count, repeats):
    with tempfile.TemporaryDirectory(prefix="ml-", dir="/tmp") as root:
        env = dict(HOME=root, XDG_STATE_HOME=root, MARLIN_SOCKET=root + "/s",
                   MARLIN_DISCOVERY="0", MARLIN_NETWORK_BLOCKLISTS="",
                   PATH="/usr/bin:/bin", SHELL="/bin/sh")

        def run(*args):
            return subprocess.run([binary, *args], env=env, cwd=root,
                                  check=True, stdout=subprocess.PIPE, timeout=30).stdout

        def daemon():
            proc = subprocess.Popen([binary, "daemon", "--ready-stdout"],
                                    cwd=root, env=env, stdout=subprocess.PIPE)
            try:
                if not proc.stdout.read(1):
                    raise RuntimeError("no daemon readiness byte")
                return proc
            except BaseException:
                proc.kill()
                proc.wait()
                raise

        proc = daemon()
        try:
            run("shutdown")
        finally:
            proc.wait(timeout=10)
        db = sqlite3.connect(Path(root) / "marlin" / "marlin.db")
        with db:
            db.executemany("INSERT INTO sessions(id,title,created_at,cwd,model) VALUES(?,?,?,?,?)",
                           ((i, f"tab-{i}", i, root, "local/testing") for i in range(1, count+1)))
        db.close()
        proc = daemon()
        try:
            expected = run("ls")
            if len(expected.splitlines()) != count:
                raise RuntimeError("missing catalog entries")
            times = []
            for _ in range(repeats):
                start = time.monotonic_ns()
                result = run("ls")
                times.append((time.monotonic_ns() - start) / 1e6)
                if result != expected:
                    raise RuntimeError("catalog changed")
            p95 = sorted(times)[math.ceil(repeats * .95)-1]
            print(f"{count} roots · {repeats} samples · median {statistics.median(times):.2f}ms · p95 {p95:.2f}ms")
        finally:
            try:
                run("shutdown")
            finally:
                proc.wait(timeout=10)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--roots", type=int, default=1000)
    parser.add_argument("--samples", type=int, default=50)
    args = parser.parse_args()
    measure(args.binary.resolve(), args.roots, args.samples)
