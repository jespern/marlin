"""Measure Marlin from launch or input to visible text in a real PTY."""
import argparse
import contextlib
import hashlib
import json
import math
from pathlib import Path
import platform
import selectors
import sqlite3
import subprocess
import sys
import tempfile
import time


TARGET_MS = dict(attach=100, ready=None, key=8, tab=8, page=8, picker=16, tree=16, search=50)


def environment(root):
    return dict(HOME=root, TMPDIR=root, XDG_STATE_HOME=root, XDG_CONFIG_HOME=root,
                MARLIN_SOCKET=root + "/s", MARLIN_DISCOVERY="0",
                MARLIN_NETWORK_BLOCKLISTS="", MARLIN_PERMISSIONS="0",
                TERM="xterm-256color", COLORTERM="truecolor",
                PATH=root + ":/usr/bin:/bin", SHELL="/bin/sh")


@contextlib.contextmanager
def daemon(binary, env, starts=None):
    root = env["HOME"]
    log = Path(root) / "daemon.log"
    with log.open("wb") as errors:
        start = time.monotonic_ns()
        proc = subprocess.Popen([binary, "daemon", "--ready-stdout"],
                                cwd=root, env=env, stdout=subprocess.PIPE, stderr=errors)
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(proc.stdout, selectors.EVENT_READ)
            if not selector.select(60) or not proc.stdout.read(1):
                raise RuntimeError("no daemon readiness byte")
            if starts is not None:
                starts.append(time.monotonic_ns() - start)
        yield proc
        subprocess.run([binary, "shutdown"], cwd=root, env=env, check=True,
                       stdout=subprocess.DEVNULL, timeout=10)
        if proc.wait(timeout=10):
            raise RuntimeError("daemon shutdown failed")
    except BaseException:
        print(log.read_text(errors="replace")[-2000:], file=sys.stderr)
        raise
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        proc.stdout.close()


def history(blocks):
    for sid, name in enumerate(("ALPHA", "BRAVO"), 1):
        for seq in range(1, blocks + 1):
            ident = (sid - 1) * blocks + seq
            kind = "user_msg" if seq % 2 else "assistant_msg"
            text = f"historyline {name} {seq} · check the current workspace"
            if seq == 2:
                text = "MATCHFOUND frameprobe " + text
            if seq == blocks:
                text += f" {name}TAIL"
            yield (ident, sid, (seq + 1) // 2, seq, kind, ident,
                   json.dumps({kind: dict(text=text)}))


def seed(root, roots, blocks):
    path = Path(root) / "marlin" / "marlin.db"
    with contextlib.closing(sqlite3.connect(path)) as db, db:
        db.executemany("INSERT INTO sessions(id,title,created_at,cwd,model,tab_order,title_locked)"
                       " VALUES(?,?,?,?,?,?,1)",
                       ((i, {1: "alpha", 2: "bravo"}.get(i, f"tab-{i}"), i, root,
                         "local/testing", i) for i in range(1, roots + 1)))
        db.executemany("INSERT INTO blocks(id,session_id,turn_id,seq,kind,ts,body_json)"
                       " VALUES(?,?,?,?,?,?,?)", history(blocks))
        # Ask the candidate daemon to rebuild its own search index on startup.
        db.execute("DELETE FROM kv WHERE key IN ('search_docs_version','search_fts_version')")


def fresh_starts(binary, samples):
    # All OS caches can be warm. Only the daemon process and its store are fresh.
    times = []
    for _ in range(samples + 1):
        with tempfile.TemporaryDirectory(prefix="ml-start-", dir="/tmp") as root:
            with daemon(binary, environment(root), times):
                pass
    return times[1:]


def measure(runner, binary, args):
    with tempfile.TemporaryDirectory(prefix="ml-frame-", dir="/tmp") as root:
        # The TUI compares the real working directory to the saved session.
        root = str(Path(root).resolve())
        env = environment(root)
        config = Path(root) / "marlin"
        config.mkdir()
        (config / "config.toml").write_text('setup_completed = true\n[model]\ndefault = "local/testing"\n')
        with daemon(binary, env):
            pass
        seed(root, args.roots, args.blocks)
        with daemon(binary, env) as server:
            # Exercise the real remote client and _pipe bridge, with no external host.
            ssh = Path(root) / "ssh"
            command = 'exec "$BENCH_MARLIN" _pipe'
            if args.rtt_ms:
                env.update(BENCH_PY=sys.executable, BENCH_RTT_MS=str(args.rtt_ms),
                           BENCH_LINK=str(Path(__file__).resolve().with_name("bench_link.py")))
                command = 'exec "$BENCH_PY" -I -S "$BENCH_LINK"'
            ssh.write_text('#!/bin/sh\nunset MARLIN_REMOTE\necho bridge >> "$HOME/bridges"\n' +
                           command + "\n")
            ssh.chmod(0o700)
            env["BENCH_MARLIN"] = str(binary)
            handle = hashlib.sha256(b"marlin/session-handle/v1\0" + (1).to_bytes(8, "big")).hexdigest()
            report = {}
            for route in ("local", "pipe"):
                cmd = [runner, "--frames", binary, str(args.samples), str(server.pid),
                       handle, route, str(args.idle_ms), str(args.roots),
                       "resume" if args.resume else "explicit"]
                report[route] = json.loads(subprocess.check_output(cmd, cwd=root, env=env))
            bridges = (Path(root) / "bridges").read_text().splitlines()
            if len(bridges) != args.samples + 1:
                raise RuntimeError("expected one bridge per remote attach, including warmup")
            return report


def percentile(values, pct):
    return sorted(values)[math.ceil(len(values) * pct / 100) - 1] / 1e6


def metrics(data, key):
    values = [sample[key] for sample in data["samples_ns"]]
    return tuple(percentile(values, p) for p in (50, 95, 100))


def goal_for(route, key):
    # Remote launch and search need the transport. Other interactions,
    # including a cached tab switch, should stay responsive regardless.
    if route == "pipe" and key in ("attach", "search"):
        return None
    return TARGET_MS[key]


def describe(results, starts, baseline=None):
    missed = []
    print(f"{'route':6} {'action':8} {'p50 ms':>9} {'p95 ms':>9} {'max ms':>9} {'goal ms':>9}" +
          ("   Δp95 ms" if baseline else ""))
    delta = ""
    if baseline:
        delta = f"{percentile(starts, 95) - percentile(baseline['starts_ns'], 95):+10.2f}"
    print(f"local  startup  {percentile(starts, 50):9.2f} {percentile(starts, 95):9.2f} "
          f"{percentile(starts, 100):9.2f} {'-':>9}" + delta)
    for route, data in results.items():
        for key in TARGET_MS:
            goal = goal_for(route, key)
            median, p95, peak = metrics(data, key)
            late = goal is not None and p95 >= goal
            if late:
                missed.append((route, key))
            delta = ""
            if baseline:
                prior = metrics(baseline["results"][route], key)[1]
                delta = f"{p95 - prior:+10.2f}"
            print(f"{route:6} {key:8} {median:9.2f} {p95:9.2f} {peak:9.2f} {goal or '-':>9}" +
                  delta + ("  over" if late else ""))
        print(f"       RSS client {data['client']['rss_kib']/1024:.1f} MiB · "
              f"daemon {data['daemon']['rss_kib']/1024:.1f} MiB · "
              f"{data['idle_output_chunks']} idle output chunks in {data['idle_ns']/1e9:.2f}s")
        print(f"       Idle CPU client {data['idle_client_cpu_ns']/1e6:.2f} ms · "
              f"daemon {data['idle_daemon_cpu_ns']/1e6:.2f} ms")
    return missed


def load_baseline(path, workload):
    data = json.loads(path.read_text())
    if data.get("workload") != workload:
        raise ValueError("baseline must use the same workload, platform and benchmark version")
    return data


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runner", type=Path)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--roots", type=int, default=250)
    parser.add_argument("--blocks", type=int, default=10000)
    parser.add_argument("--samples", type=int, default=50)
    parser.add_argument("--rtt-ms", type=int, default=0, help="add this round trip to the pipe in ms")
    parser.add_argument("--resume", action="store_true", help="reopen the last focused tab without a handle")
    parser.add_argument("--idle-ms", type=int, default=1000)
    parser.add_argument("--json", type=Path, help="save raw samples and workload")
    parser.add_argument("--baseline", type=Path, help="compare against a saved run")
    parser.add_argument("--check", action="store_true", help="fail on a p95 target miss")
    args = parser.parse_args()
    if args.rtt_ms < 0:
        parser.error("negative round trip")
    if args.roots < 2 or args.blocks < 128 or args.blocks % 2 or args.samples < 1 or args.idle_ms < 1:
        parser.error("need ≥2 roots, an even ≥128 blocks, positive samples and idle time")
    binary = args.binary.resolve()
    workload = dict(version=2, resume=args.resume, roots=args.roots, blocks=args.blocks, samples=args.samples,
                    idle_ms=args.idle_ms, rtt_ms=args.rtt_ms, system=platform.system(), machine=platform.machine())
    baseline = load_baseline(args.baseline, workload) if args.baseline else None
    size = binary.stat().st_size
    print(f"{args.roots} tabs · {args.blocks} blocks in each of two tabs · "
          f"{args.samples} samples · {size:,} bytes · 120×36 · pipe +{args.rtt_ms} ms RTT", flush=True)
    starts = fresh_starts(binary, args.samples)
    results = measure(args.runner.resolve(), binary, args)
    if baseline:
        print(f"Binary change {size - baseline['binary_bytes']:+,} bytes")
    missed = describe(results, starts, baseline)
    if args.json:
        report = dict(workload=workload, platform=platform.platform(),
                      binary_sha256=hashlib.sha256(binary.read_bytes()).hexdigest(),
                      binary_bytes=size, starts_ns=starts, results=results,
                      targets_ms={route: {k: goal_for(route, k) for k in TARGET_MS} for route in results})
        args.json.write_text(json.dumps(report, indent=2) + "\n")
    return int(bool(missed) and args.check)


if __name__ == "__main__":
    raise SystemExit(main())
