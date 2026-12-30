"""Commands for fresh, single-file QUIC downloads on dedicated Linux hosts.

Use a separate root containing only 'blob' for the HTTP/0.9 servers.
Like embr, picoquicdemo listens on all interfaces on the selected port.
The client needs the test certificate, never the server's private key.
"""

from contextlib import contextmanager
import os
from pathlib import Path
import re
import subprocess
import time


# Each hq-interop server uses the same quiche-client command.
HQ_SERVERS = {
    "quiche": "quiche-server",
    "picoquic": "picoquicdemo",
    "msquic": "quicinteropserver",
}
TOKEN = r"[0-9a-f]{16}-[0-9a-f]{32}"


def server_command(case, address, port, root, cert, key):
    if case == "embr":
        return ["embr", "push", root / "blob", "--transport", "quic",
                "--port", str(port), "--cert", cert, "--key", key]
    if case == "quiche":
        return [HQ_SERVERS[case], "--listen", f"{address}:{port}", "--root", root,
                "--cert", cert, "--key", key, "--http-version", "HTTP/0.9"]
    if case == "picoquic":
        # The demo defaults to BBR. Match embr's CUBIC and quiche-server's Retry.
        return [HQ_SERVERS[case], "-p", str(port), "-w", root, "-c", cert, "-k", key,
                "-G", "cubic", "-r"]
    if case == "msquic":
        # Match quiche-server's default Retry. Without it the v1 client
        # failed with InvalidTransportParam in the compatibility check.
        return [HQ_SERVERS[case], f"-listen:{address}", f"-port:{port}",
                f"-root:{root}", f"-file:{cert}", f"-key:{key}", "-retry:1", "-noexit"]
    raise ValueError(f"unknown QUIC server {case}")


def client_command(case, address, port, output, cert, token=None):
    if case == "embr":
        if not re.fullmatch(TOKEN, token or ""):
            raise ValueError("expected an embr token with a certificate hash")
        return ["embr", "pull", token, "--ip", address, "--port", str(port),
                "--transport", "quic", "--out", output / "blob"]
    if case not in HQ_SERVERS:
        raise ValueError(f"unknown QUIC server {case}")
    # Keep SNI and the certificate name fixed when the peer address changes.
    return ["quiche-client", "--wire-version", "1", "--http-version", "HTTP/0.9",
            "--trust-origin-ca-pem", cert, "--connect-to", f"{address}:{port}",
            "--dump-responses", output, f"https://localhost:{port}/blob"]


def owns_port(pid, port):
    # A probe could consume embr's only connection. Check the child's UDP
    # socket inode so another listener cannot satisfy the startup check.
    sockets = set()
    for table in ("udp", "udp6"):
        path = Path("/proc/net") / table
        if path.exists():
            for row in path.read_text().splitlines()[1:]:
                fields = row.split()
                if fields[1].endswith(f":{port:04X}"):
                    sockets.add(f"socket:[{fields[9]}]")
    if not sockets:
        return False
    for fd in Path(f"/proc/{pid}/fd").iterdir():
        try:
            if os.readlink(fd) in sockets:
                return True
        except FileNotFoundError:
            continue
    return False


@contextmanager
def server(case, address, port, root, cert, key, log):
    command = server_command(case, address, port, root, cert, key)
    with log.open("w") as out, subprocess.Popen(
            command, stdin=subprocess.DEVNULL, stdout=out, stderr=subprocess.STDOUT) as proc:
        try:
            deadline = time.monotonic() + 30
            token = None
            while time.monotonic() < deadline:
                if proc.poll() is not None:
                    raise RuntimeError(f"{case} exited during startup ({proc.returncode})")
                if owns_port(proc.pid, port):
                    if case != "embr":
                        break
                    match = re.search(rf"^\[push\] token: ({TOKEN})$", log.read_text(), re.M)
                    if match:
                        token = match[1]
                        break
                time.sleep(0.02)
            else:
                raise TimeoutError(f"{case} did not start on UDP port {port}")
            yield token
            if case == "embr":
                if proc.wait(timeout=10) != 0:
                    raise RuntimeError("embr push failed")
            elif proc.poll() is not None:
                raise RuntimeError(f"{case} exited during transfer")
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()
