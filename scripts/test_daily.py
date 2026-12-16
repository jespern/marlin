"""Drive a single Marlin client across many tabs and daemon generations."""
import argparse
import contextlib
import hashlib
import json
from pathlib import Path
import sqlite3
import subprocess
import tempfile

from bench_frames import daemon, environment, seed


def populate(root, roots):
    seed(root, roots, 0)
    with contextlib.closing(sqlite3.connect(Path(root) / "marlin" / "marlin.db")) as db, db:
        for sid in range(1, roots + 1):
            lines = [f"history {sid} line {i}" for i in range(75)]
            lines.append(f"END_{sid}_")
            body = json.dumps(dict(assistant_msg=dict(text="\n".join(lines))))
            db.execute("INSERT INTO blocks(id,session_id,turn_id,seq,kind,ts,body_json)"
                       " VALUES(?,?,1,1,'assistant_msg',?,?)", (sid, sid, sid, body))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runner", type=Path)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--steps", type=int, default=2000)
    parser.add_argument("--roots", type=int, default=250)
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--restarts", type=int, default=3)
    args = parser.parse_args()
    if not (2 <= args.roots <= args.steps and 0 <= args.restarts < args.steps and
            0 <= args.seed < 2**64):
        parser.error("need 2 <= roots <= steps, 0 <= restarts < steps and an unsigned 64-bit seed")
    binary = args.binary.resolve()
    with tempfile.TemporaryDirectory(prefix="ml-day-", dir="/tmp") as tmp:
        root = str(Path(tmp).resolve())
        env = environment(root)
        config = Path(root) / "marlin"
        config.mkdir()
        (config / "config.toml").write_text('setup_completed = true\n[model]\ndefault = "local/testing"\n')
        with daemon(binary, env):
            pass
        populate(root, args.roots)
        first = hashlib.sha256(b"marlin/session-handle/v1\0" + (1).to_bytes(8, "big")).hexdigest()
        try:
            subprocess.run([args.runner.resolve(), "--daily", binary, first, str(args.steps),
                            str(args.roots), str(args.seed), str(args.restarts)],
                           cwd=root, env=env, check=True)
        finally:
            subprocess.run([binary, "shutdown"], cwd=root, env=env, timeout=15, check=True)


if __name__ == "__main__":
    main()
