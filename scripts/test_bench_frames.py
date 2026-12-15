import contextlib
import io
import json
from pathlib import Path
import tempfile
import unittest

from bench_frames import TARGET_MS, describe, environment, history, load_baseline, percentile


class FrameBenchTest(unittest.TestCase):
    def test_nearest_rank_keeps_small_runs_honest(self):
        samples = [i * 1_000_000 for i in range(20, 0, -1)]
        self.assertEqual(percentile(samples, 50), 10)
        self.assertEqual(percentile(samples, 95), 19)
        self.assertEqual(percentile(samples[:2], 95), 20)

    def test_gate_checks_local_and_cached_interactions_on_both_routes(self):
        times = dict.fromkeys(TARGET_MS, 1_000_000)
        times.update(key=8_000_000, attach=120_000_000, search=55_000_000)
        data = dict(samples_ns=[times], client=dict(rss_kib=1), daemon=dict(rss_kib=1),
                    idle_ns=1, idle_output_chunks=0, idle_client_cpu_ns=0, idle_daemon_cpu_ns=0)
        routes = dict(local=data, pipe=data)
        with contextlib.redirect_stdout(io.StringIO()):
            missed = describe(routes, [1], dict(results=routes, starts_ns=[1]))
        self.assertEqual(missed, [("local", "attach"), ("local", "key"),
                                  ("local", "search"), ("pipe", "key")])

    def test_different_workloads_cannot_be_compared(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "baseline.json"
            path.write_text(json.dumps(dict(workload=dict(roots=250))))
            self.assertEqual(load_baseline(path, dict(roots=250))["workload"]["roots"], 250)
            with self.assertRaises(ValueError):
                load_baseline(path, dict(roots=1000))

    def test_search_cannot_match_the_attached_tail(self):
        rows = list(history(128))
        self.assertEqual(len({row[0] for row in rows}), 256)
        for sid, marker in ((1, "ALPHATAIL"), (2, "BRAVOTAIL")):
            messages = [json.loads(body)[kind]["text"]
                        for _, session, _, _, kind, _, body in rows if session == sid]
            self.assertEqual(sum(marker in msg for msg in messages), 1)
            self.assertIn(marker, messages[-1])
            self.assertIn("MATCHFOUND frameprobe", messages[1])
            self.assertNotIn("MATCHFOUND", "".join(messages[-96:]))

    def test_private_environment(self):
        env = environment("/tmp/synthetic")
        self.assertNotIn("MARLIN_BRIDGE_TOKEN", env)
        self.assertNotIn("MARLIN_REMOTE", env)
        self.assertEqual(env["MARLIN_SOCKET"], "/tmp/synthetic/s")


if __name__ == "__main__":
    unittest.main()
