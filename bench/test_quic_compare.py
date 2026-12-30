"""Check QUIC file transfers on loopback. No performance numbers.

Put embr, quiche-client and the selected servers on PATH. Defaults include
quiche-server (0.30.2), picoquicdemo (v2026.12.28.92b81e0) and
quicinteropserver (MsQuic v2.6.5 with QuicTLS).
The MsQuic interop server runs with QUIC Retry enabled. Use --servers only
for a targeted check. Use --receive-only with a benchmark build to check
an additional fresh embr pull with external verification.
From the repo root on Linux, run

    unshare --user --map-current-user --keep-caps --net -- \
        bash -ec 'ip link set lo mtu 1500 up; python3 -B bench/test_quic_compare.py'
"""

import argparse
import hashlib
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile

from quic_compare import HQ_SERVERS, client_command, server


def digest(path):
    sha = hashlib.sha256()
    with path.open("rb") as stream:
        while chunk := stream.read(1 << 20):
            sha.update(chunk)
    return sha.digest()


def check_stats(log, phase, status, size):
    lines = [line for line in log.splitlines() if line.startswith(f"[transfer] phase={phase} ")]
    if len(lines) != 1:
        raise RuntimeError(f"expected one {phase} record with EMBR_STATS=1")
    fields = dict(item.split("=", 1) for item in lines[0].split()[1:])
    if fields["status"] != status or int(fields["bytes"]) != size:
        raise RuntimeError(f"incomplete {phase}")
    if status == "received":
        if "rx_hash_cpu_us" in fields or "cpu_excl_rx_hash_us" in fields or "[verify]" in log:
            raise RuntimeError("receive-only pull reported internal verification")
    elif phase == "pull":
        hashed = int(fields["rx_hash_cpu_us"])
        other = int(fields["cpu_excl_rx_hash_us"])
        if hashed <= 0 or other < 0 or hashed + other != int(fields["cpu_us"]):
            raise RuntimeError("invalid receiver CPU breakdown")


def run(work, servers, receive_only=False):
    address, port = "127.0.0.1", 4443
    cert, key = work / "cert.pem", work / "key.pem"
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                    "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost",
                    "-keyout", key, "-out", cert], check=True, stderr=subprocess.DEVNULL)
    public = work / "public"
    public.mkdir()
    source = public / "blob"
    with source.open("wb") as out:
        for _ in range(64):
            out.write(os.urandom(1 << 20))
        out.write(b"tail")  # exercise a short final chunk
    size, expected = source.stat().st_size, digest(source)
    os.link(source, work / "blob")  # keep embr's hash cache outside the HTTP root

    rows = ["embr", *servers]
    if receive_only:
        rows.append("embr-receive-only")
    for row in rows:
        external = row == "embr-receive-only"
        case = "embr" if external else row
        root = work if case == "embr" else public
        output = work / row
        output.mkdir()
        log = work / "server.log"
        with server(case, address, port, root, cert, key, log) as token:
            command = client_command(case, address, port, output, cert, token)
            env = dict(os.environ, EMBR_VERIFY="receive-only") if external else None
            result = subprocess.run(command, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                                    text=True, timeout=30, env=env)
            if result.returncode:
                raise RuntimeError(f"{row} client failed ({result.returncode}): {result.stderr}")
        if case == "embr":
            check_stats(log.read_text(), "push", "sent", size)
            check_stats(result.stderr, "pull", "received" if external else "verified", size)
            if (output / ".blob.embr.partial").exists():
                raise RuntimeError(f"{row} left a resume bitmap")
        received = output / "blob"
        if received.stat().st_size != size or digest(received) != expected:
            raise RuntimeError(f"{row} output failed the independent check")
        print(f"{row} passed ({size} bytes, SHA-256 matched)")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Check embr and selected QUIC file servers.")
    parser.add_argument("--receive-only", action="store_true",
                        help="also check a benchmark build with external SHA-256 verification")
    parser.add_argument("--servers", nargs="+", choices=HQ_SERVERS, default=tuple(HQ_SERVERS),
                        help="external servers to check with quiche-client (default: all)")
    args = parser.parse_args()
    if len(set(args.servers)) != len(args.servers):
        parser.error("specify each server only once")
    if {name for _, name in socket.if_nameindex()} != {"lo"}:
        raise SystemExit("run in a loopback-only namespace as shown in the module docstring")
    tools = [HQ_SERVERS[case] for case in args.servers]
    for tool in ("embr", "quiche-client", "openssl", *tools):
        if not shutil.which(tool):
            raise SystemExit(f"missing {tool} on PATH")
    with tempfile.TemporaryDirectory() as directory:
        for name in tuple(os.environ):
            if name.startswith("EMBR_"):
                del os.environ[name]
        os.environ.update(HOME=directory, EMBR_STATS="1")
        run(Path(directory), args.servers, args.receive_only)
