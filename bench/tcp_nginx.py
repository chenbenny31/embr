#!/usr/bin/env python3
"""One Linux loopback TCP download at a time. See docs/experiments.md."""

import argparse
from contextlib import contextmanager
import csv
import ctypes
import hashlib
import json
import os
from pathlib import Path
import random
import re
import resource
import signal
import socket
import subprocess
import sys
import tempfile
import time


PORT = 18452
IP = "127.0.0.1"
FIELDS = ("block case bytes wall_s sender_s receiver_s prepare_s "
          "worker_cpu placed_ms worker_sample_s sndbuf_steps verified").split()


def digest(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").digest()


def spawn(command, cpus, log):
    old = os.sched_getaffinity(0)
    try:
        os.sched_setaffinity(0, cpus)
        with log.open("w") as out:
            return subprocess.Popen(command, stdout=out, stderr=subprocess.STDOUT)
    finally:
        os.sched_setaffinity(0, old)


def cpu(pid):
    # Linux process clock includes all threads, even on a busy loopback host.
    clock = ctypes.c_int()
    err = ctypes.CDLL(None).clock_getcpuclockid(pid, ctypes.byref(clock))
    if err:
        raise OSError(err, os.strerror(err))
    return time.clock_gettime(clock.value)


def reaped_cpu():
    # Only one child is reaped per interval, client first and sender second.
    r = resource.getrusage(resource.RUSAGE_CHILDREN)
    return r.ru_utime + r.ru_stime


def check(ok, message):
    if not ok:
        raise RuntimeError(message)


@contextmanager
def listening(command, sender):
    log = Path("server.log")
    with spawn(command, {sender}, log) as proc:
        try:
            for _ in range(500):
                if proc.poll() is not None:
                    raise RuntimeError(log.read_text()[-1000:])
                # Avoid consuming the only connection accepted by embr push.
                if any(line.split()[1].endswith(f":{PORT:04X}") and line.split()[3] == "0A"
                       for line in Path("/proc/net/tcp").read_text().splitlines()[1:]):
                    break
                time.sleep(0.01)
            else:
                raise TimeoutError("listener did not start")
            yield proc
        finally:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=5)


def preparation(status):
    text = Path("server.log").read_text()
    m = re.search(rf"phase=prepare status={status} .*cpu_us=(\d+)", text)
    check(m, f"expected {status} source hashes")
    return int(m[1]) / 1e6


def observe_worker(client, core, start):
    tasks = Path(f"/proc/{client.pid}/task")
    worker, placed, sample = None, None, 0
    while client.poll() is None:
        try:
            tids = {int(p.name) for p in tasks.iterdir()} - {client.pid}
            if tids:
                check(len(tids) == 1, "expected exactly one verification worker")
                tid = tids.pop()
                if worker is None:
                    os.sched_setaffinity(tid, {core})
                    check(os.sched_getaffinity(tid) == {core}, "affinity did not stick")
                    placed = (time.monotonic() - start) * 1000
                    worker = tid
                check(worker == tid, "unexpected worker replacement")
                # Lower bound. The thread can finish between observations.
                sample = int((tasks / str(tid) / "schedstat").read_text().split()[0])
        except (FileNotFoundError, ProcessLookupError):
            pass
        time.sleep(0.001)
    check(placed is not None and sample, "worker was not observed")
    return dict(worker_cpu=core, placed_ms=round(placed, 3), worker_sample_s=sample / 1e9)


def run_download(args, name, worker, expected):
    out = Path("download")
    out.unlink(missing_ok=True)
    client_log = Path("client.log")
    http = name == "nginx"
    if http:
        server = ["nginx", "-p", str(Path.cwd()), "-c", "nginx.conf", "-e", "stderr"]
        client = ["curl", "-q", "--noproxy", "*", "--http1.1", "-fsS", "-o", str(out),
                  "-w", "%{response_code} %{num_connects}", f"http://{IP}:{PORT}/blob"]
    else:
        server = args.push
        client = [args.embr, "pull", IP, "--port", str(PORT), "--out", str(out)]
    cpus = {args.receiver} if worker is not None else {args.receiver, args.other}
    with listening(server, args.sender) as tx:
        prep = "" if http else preparation("cached")
        before = cpu(tx.pid)
        prev = reaped_cpu()
        start = time.monotonic()
        with spawn(client, cpus, client_log) as rx:
            try:
                observed = observe_worker(rx, worker, start) if worker is not None else {}
                status = rx.wait()
                elapsed = time.monotonic() - start
            finally:
                if rx.poll() is None:
                    rx.kill()
        after = reaped_cpu()
        if http:
            sender = cpu(tx.pid) - before
        else:
            check(tx.wait(timeout=5) == 0, "push failed")
            sender = reaped_cpu() - after - before
            tx_text = Path("server.log").read_text()
            check("phase=push status=sent" in tx_text, "push incomplete")
            observed["sndbuf_steps"] = tx_text.count("[tcp] phase=send_buffer ")
    text = client_log.read_text()
    check(status == 0, text[-600:])
    if http:
        check(text.strip() == "200 1", "expected one HTTP connection and status 200")
    else:
        check("phase=pull status=verified" in text and "workers=1" in text, "verification failed")
    check(sender > 0 and after > prev, "invalid CPU measurement")
    check(out.stat().st_size == args.size and digest(out) == expected, "independent SHA-256 mismatch")
    return dict(bytes=args.size, wall_s=round(elapsed, 9), sender_s=round(sender, 9),
                receiver_s=round(after - prev, 9), prepare_s=prep, verified="yes", **observed)


def transport_reference(args):
    with listening(["iperf3", "-s", "-1", "-B", IP, "-p", str(PORT)], args.receiver) as server:
        with spawn(["iperf3", "-c", IP, "-p", str(PORT), "-t", "3",
                    "-P", "1", "-J"], {args.sender}, Path("iperf.json")) as client:
            check(client.wait(timeout=10) == 0 and server.wait(timeout=5) == 0, "iperf3 failed")
        received = json.loads(Path("iperf.json").read_text())["end"]["sum_received"]
        check(received["bytes"] > 0 and received["seconds"] > 0, "empty iperf3 result")
        return dict(bytes=received["bytes"], wall_s=received["seconds"], verified="n/a")


def run(args):
    Path("nginx.conf").write_text(f"""
daemon off;
master_process off;
pid nginx.pid;
error_log stderr;
events {{ worker_connections 64; }}
http {{
    access_log off;
    sendfile on;
    client_body_temp_path body;
    proxy_temp_path proxy;
    fastcgi_temp_path fastcgi;
    uwsgi_temp_path uwsgi;
    scgi_temp_path scgi;
    server {{
        listen {IP}:{PORT};
        location = /blob {{ root .; }}
        location / {{ return 404; }}
    }}
}}
""")
    with Path("blob").open("wb") as f:
        for _ in range(args.mib):
            f.write(os.urandom(1024 * 1024))
    expected = digest(Path("blob"))
    rng = random.Random(args.seed)
    rows = csv.DictWriter(sys.stdout, FIELDS, lineterminator="\n")
    rows.writeheader()
    for block in range(1 - args.warmup, args.runs + 1):
        Path(".blob.embr.hash").unlink(missing_ok=True)
        with listening(args.push, args.sender):
            rows.writerow(dict(block=block, case="prepare", bytes=args.size,
                               prepare_s=preparation("hashed"), verified="n/a"))
        cases = [("tcp", None), ("nginx", None), ("iperf3", None),
                 ("same", args.receiver), ("sibling", args.sibling), ("separate", args.other)]
        rng.shuffle(cases)
        for name, worker in cases:
            print(f"block {block} {name}", file=sys.stderr, flush=True)
            signal.alarm(60)
            try:
                result = (transport_reference(args) if name == "iperf3"
                          else run_download(args, name, worker, expected))
            except Exception:
                rows.writerow(dict(block=block, case=name, verified="failed"))
                raise
            finally:
                signal.alarm(0)
            rows.writerow(dict(block=block, case=name, **result))
            sys.stdout.flush()


def timeout_handler(*_):
    raise TimeoutError("trial timed out")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--embr", type=Path, default=Path("build/embr"))
    for arg in ("sender", "receiver", "sibling", "other"):
        parser.add_argument("--" + arg, type=int, required=True)
    parser.add_argument("--mib", type=int, default=1024)
    parser.add_argument("--warmup", type=int, default=2)
    parser.add_argument("--runs", type=int, default=10)
    parser.add_argument("--seed", type=int, default=20261230)
    args = parser.parse_args()
    args.embr = str(args.embr.resolve(strict=True))
    args.push = [args.embr, "push", "blob", "--port", str(PORT)]
    args.size = args.mib * 1024 * 1024
    check(args.size > 0 and args.runs > 0 and args.warmup >= 0, "invalid size or trial count")
    topology = Path("/sys/devices/system/cpu")
    def core(n):
        return (topology / f"cpu{n}/topology/thread_siblings_list").read_text()

    check(args.receiver != args.sibling and core(args.receiver) == core(args.sibling),
          "the receiver and its SMT sibling must share one physical core")
    check(len({core(n) for n in (args.sender, args.receiver, args.other)}) == 3,
          "sender, receiver and other must be on three different physical cores")
    check({n for _, n in socket.if_nameindex()} == {"lo"}, "run inside a loopback-only network namespace")
    for key in list(os.environ):
        if key.startswith("EMBR_"):
            del os.environ[key]
    signal.signal(signal.SIGALRM, timeout_handler)
    cwd = Path.cwd()
    with tempfile.TemporaryDirectory(prefix="embr-nginx-") as work:
        os.environ.update(HOME=work, EMBR_STATS="1", EMBR_VERIFY_THREADS="1")
        os.chdir(work)
        try:
            run(args)
        finally:
            os.chdir(cwd)


if __name__ == "__main__":
    main()
