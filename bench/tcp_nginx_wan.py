#!/usr/bin/env python3
"""Compare embr TCP against nginx or pair two send-buffer policies on isolated hosts."""

import argparse
from contextlib import contextmanager
from datetime import datetime, timezone
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import platform
import random
import re
import socket
import subprocess
import tempfile
import time


PORTS = {"tcp": 10007, "nginx": 18080, "iperf3": 5201}
CONTROL = 18453
MIB = 1 << 20


def record(**fields):
    print(json.dumps(fields, separators=(",", ":")), flush=True)


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(MIB), b""):
            h.update(chunk)
    return h.hexdigest()


def snapshot():
    # Same whole-host accounting as cpu_snap in bench.sh.
    fields = Path("/proc/stat").read_text().splitlines()[0].split()
    return sum(int(fields[i]) for i in (1, 2, 3, 6, 7))


def listen(command, trace, policy):
    if trace:
        Path("trace").unlink(missing_ok=True)
        command = ["strace", "-D", "-f", "-qq", "-e", "trace=sendfile,setsockopt", "-o", "trace", *command]
    env = dict(os.environ, EMBR_TCP_SNDBUF=policy) if policy else None
    with open("server.log", "w") as log:
        proc = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT, env=env)
    return proc


@contextmanager
def server(command, port, trace=False, policy=None):
    with listen(command, trace, policy) as proc:
        try:
            for _ in range(1000):
                require(proc.poll() is None, "server exited during startup")
                # Connecting here would consume the only connection accepted by push.
                rows = Path("/proc/net/tcp").read_text().splitlines()[1:]
                if any(row.split()[1].endswith(f":{port:04X}") and row.split()[3] == "0A"
                       for row in rows):
                    break
                time.sleep(0.01)
            else:
                raise TimeoutError("listener did not start")
            yield proc
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(5)
                except subprocess.TimeoutExpired:
                    proc.kill()


def preparation(status):
    log = Path("server.log").read_text()
    match = re.search(rf"phase=prepare status={status} .*cpu_us=(\d+)", log)
    require(match, f"expected {status} hashes")
    return int(match[1])


@contextmanager
def connect(peer):
    # Use only between dedicated hosts with the ports restricted to the other host.
    if peer:
        for _ in range(90):
            try:
                sock = socket.create_connection((peer, CONTROL), timeout=5)
                break
            except ConnectionRefusedError:
                time.sleep(1)
        else:
            raise TimeoutError("sender did not start")
    else:
        with socket.create_server(("", CONTROL)) as listener:
            listener.settimeout(120)
            sock, _ = listener.accept()
    with sock, sock.makefile("rb") as stream:
        sock.settimeout(90)
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

        def send(line):
            sock.sendall((line + "\n").encode())

        def read():
            line = stream.readline(256)
            require(line.endswith(b"\n"), "lost control connection")
            return line.decode().rstrip()

        yield send, read


def order(block):
    if block % 2:
        return ("iperf3", "tcp", "nginx")
    return ("nginx", "tcp", "iperf3")


def schedule(blocks, seed):
    if seed is None:
        return {block: order(block) for block in blocks}
    rng = random.Random(seed)
    pairs = {}
    for warmup in (True, False):
        group = [b for b in blocks if (b <= 0) == warmup]
        rng.shuffle(group)
        for i, block in enumerate(group):
            pair = ("tcp-linux", "tcp-grow")
            pairs[block] = pair if i % 2 == 0 else pair[::-1]
    return {block: pairs[block] for block in blocks}


def check_policy(log, policy):
    observed = re.findall(r"^\[tcp\] phase=accept sndbuf_policy=(\w+)$", log, re.MULTILINE)
    require(observed == [policy], f"expected {policy} sender, observed {observed}")
    changes = [dict((k, int(v)) for k, v in re.findall(r"(\w+)=(\d+)", line))
               for line in log.splitlines() if line.startswith("[tcp] phase=send_buffer ")]
    require(policy != "linux" or not changes, "Linux control changed its send buffer")
    return changes


def sender(args, send, read):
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
        listen {PORTS['nginx']};
        location = /blob {{ root .; }}
        location / {{ return 404; }}
    }}
}}
""")
    commands = {
        "tcp": [args.embr, "push", "blob", "--port", str(PORTS["tcp"])],
        "nginx": ["nginx", "-p", str(Path.cwd()), "-c", "nginx.conf", "-e", "stderr"],
        "iperf3": ["iperf3", "-s", "-4", "-1", "-p", str(PORTS["iperf3"])],
    }
    with Path("blob").open("wb") as out:
        for _ in range(args.mib):
            out.write(os.urandom(MIB))
    expected = digest(Path("blob"))
    record(source=expected)
    send(expected)
    for block, labels in args.schedule.items():
        require(read() == "ping", "control mismatch")
        send("pong")
        require(read() == args.start, "plan or verification mode mismatch")
        Path(".blob.embr.hash").unlink(missing_ok=True)
        with server(commands["tcp"], PORTS["tcp"]):
            record(block=block, case="prepare", hash_us=preparation("hashed"))
        for label in labels:
            case, _, policy = label.partition("-")
            extra = {}
            trace = args.smoke and case != "iperf3"
            with server(commands[case], PORTS[case], trace, policy) as proc:
                if case == "tcp":
                    extra["cached_us"] = preparation("cached")
                before = snapshot()
                send(f"{block} {label}")
                require(read() == "done", "client failed")
                after = snapshot()
                if case != "nginx":
                    require(proc.wait(5) == 0, "server returned an error")
                if case == "tcp":
                    log = Path("server.log").read_text()
                    require("phase=push status=sent" in log, "incomplete push")
                    extra["sndbuf_steps"] = log.count("[tcp] phase=send_buffer ")
                    if policy:
                        extra["growth"] = check_policy(log, policy)
                    for line in log.splitlines():
                        if line.startswith("[tcp] phase=close "):
                            extra["close"] = {k: int(v) for k, v in re.findall(r"(\w+)=(\d+)", line)}
            if trace:
                calls_log = Path("trace").read_text()
                require(policy != "linux" or "SO_SNDBUF" not in calls_log,
                        "Linux control attempted SO_SNDBUF")
                calls = re.findall(r"sendfile\(.*\)\s+= (\d+)", calls_log)
                extra["sendfile_bytes"] = sum(map(int, calls))
                require(extra["sendfile_bytes"] == args.mib * MIB, "unexpected sendfile total")
            record(block=block, case=label, busy=[before, after], **extra)
            require(read() == "checked", "receiver check failed")


def receiver(args, send, read):
    expected = read()
    require(re.fullmatch("[0-9a-f]{64}", expected), "invalid source digest")
    record(source=expected)
    path = Path("download")
    commands = {
        "tcp": [args.embr, "pull", args.peer, "--port", str(PORTS["tcp"]), "--out", str(path)],
        "nginx": ["curl", "-q", "--noproxy", "*", "--http1.1", "-fsS", "-o", str(path),
                  "-w", "%{response_code} %{num_connects}",
                  f"http://{args.peer}:{PORTS['nginx']}/blob"],
        "iperf3": ["iperf3", "-c", args.peer, "-p", str(PORTS["iperf3"]), "-R",
                   "-P", "1", "-t", "3", "-J"],
    }
    for block, labels in args.schedule.items():
        start = time.monotonic_ns()
        send("ping")
        require(read() == "pong", "control mismatch")
        record(block=block, rtt_us=(time.monotonic_ns() - start) // 1000)
        send(args.start)
        for label in labels:
            case = label.partition("-")[0]
            path.unlink(missing_ok=True)
            require(read() == f"{block} {label}", "trial order mismatch")
            external = case == "tcp" and args.receive_only
            env = dict(os.environ, EMBR_VERIFY="receive-only") if external else None
            before = snapshot()
            start = time.monotonic_ns()
            result = subprocess.run(commands[case], capture_output=True, text=True, timeout=60, env=env)
            elapsed = time.monotonic_ns() - start
            after = snapshot()
            send("done")
            require(result.returncode == 0, f"{case} client failed")
            if case == "iperf3":
                received = json.loads(result.stdout)["end"]["sum_received"]
                require(received["bytes"] > 0 and received["seconds"] > 0, "empty iperf3 run")
                record(block=block, case=case, bytes=received["bytes"], seconds=received["seconds"])
            else:
                extra = {}
                if external:
                    require("phase=pull status=received " in result.stderr,
                            "expected a fresh receive-only pull")
                    extra["verification"] = "external"
                elif case == "tcp":
                    log = result.stdout + result.stderr
                    verify = re.search(r"resume=0 lanes=(\d+) workers=(\d+)", log)
                    require(verify and "phase=pull status=verified" in log, "pull did not verify")
                    extra.update(verification="internal", lanes=int(verify[1]), workers=int(verify[2]))
                else:
                    require(result.stdout == "200 1", "expected one connection and HTTP 200")
                    extra["http"] = result.stdout
                require(path.stat().st_size == args.mib * MIB and digest(path) == expected,
                        "independent size or SHA-256 check failed")
                record(block=block, case=label, bytes=path.stat().st_size, ns=elapsed,
                       busy=[before, after], sha256=expected, **extra)
            send("checked")


def counters(nic):
    stats = subprocess.check_output(["ethtool", "-S", nic], text=True)
    result = {k: int(v) for k, v in re.findall(r"(\w+_allowance_exceeded): (\d+)", stats)}
    result["tx_bytes"] = int((Path("/sys/class/net") / nic / "statistics/tx_bytes").read_text())
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("role", choices=["sender", "receiver"])
    parser.add_argument("--peer", type=ipaddress.IPv4Address, help="sender IP, required on receiver")
    parser.add_argument("--smoke", action="store_true", help="one small block with sendfile tracing")
    parser.add_argument("--sndbuf-seed", type=int,
                        help="pair Linux and embr TCP buffer policies in seeded, balanced order")
    parser.add_argument("--receive-only", action="store_true",
                        help="both hosts must opt in to checking embr output only after timing")
    parser.add_argument("--embr", type=Path, default=Path("build/embr"))
    parser.add_argument("--nic", default="ens5")
    parser.add_argument("--revision", required=True)
    args = parser.parse_args()
    if bool(args.peer) != (args.role == "receiver"):
        parser.error("only the receiver needs --peer")
    args.peer = str(args.peer) if args.peer else None
    args.embr = args.embr.resolve(strict=True)
    args.mib = 64 if args.smoke else 1024
    args.schedule = schedule([1] if args.smoke else range(-1, 11), args.sndbuf_seed)
    args.start = "start receive-only" if args.receive_only else "start"
    if args.sndbuf_seed is not None:
        args.start += f" sndbuf {args.sndbuf_seed} {args.mib}"
    for key in tuple(os.environ):
        if key.startswith("EMBR_"):
            del os.environ[key]
    record(date=datetime.now(timezone.utc).isoformat(), kernel=platform.release(),
           revision=args.revision, role=args.role, mib=args.mib, smoke=args.smoke,
           receive_only=args.receive_only, sndbuf_seed=args.sndbuf_seed,
           tick_hz=os.sysconf("SC_CLK_TCK"), binary=digest(args.embr),
           script=digest(Path(__file__)), before=counters(args.nic))
    cwd = Path.cwd()
    with tempfile.TemporaryDirectory(dir="/dev/shm") as work:
        os.environ.update(HOME=work, EMBR_STATS="1")
        os.chdir(work)
        try:
            with connect(args.peer) as (send, read):
                (receiver if args.peer else sender)(args, send, read)
        finally:
            os.chdir(cwd)
    record(finished=datetime.now(timezone.utc).isoformat(), after=counters(args.nic))


if __name__ == "__main__":
    main()
