"""Optional latency injection between the synthetic SSH client and marlin _pipe.

Delay each direction by half a round trip. Queue by arrival time so a large
replay pays one delay per flight of bytes, not one delay per read.
"""
from collections import deque
import os
import select
import subprocess
import time


def relay(child, delay):
    client, server = 0, child.stdout.fileno()
    outgoing = {client: child.stdin.fileno(), server: 1}
    pending = {fd: deque() for fd in outgoing.values()}
    for fd in pending:
        os.set_blocking(fd, False)
    while True:
        now = time.monotonic()
        ready = [fd for fd, q in pending.items() if q and q[0][0] <= now]
        future = [q[0][0] - now for q in pending.values() if q and q[0][0] > now]
        readable, writable, _ = select.select(list(outgoing), ready, [], min(future, default=None))
        for fd in readable:
            chunk = os.read(fd, 65536)
            if not chunk:
                return
            pending[outgoing[fd]].append((time.monotonic() + delay, chunk))
        for fd in writable:
            deadline, chunk = pending[fd][0]
            sent = os.write(fd, chunk)
            if sent == len(chunk):
                pending[fd].popleft()
            else:
                pending[fd][0] = (deadline, chunk[sent:])


if __name__ == "__main__":
    with subprocess.Popen([os.environ["BENCH_MARLIN"], "_pipe"],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
        try:
            relay(proc, float(os.environ["BENCH_RTT_MS"]) / 2000)
        except BrokenPipeError:
            pass
        finally:
            proc.stdin.close()
            proc.stdout.close()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                raise
