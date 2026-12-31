# Running embr

For a first transfer, follow the [Quick Start](../README.md#quick-start). This guide covers installation choices, recovery, address lookup and performance diagnostics.

## Build on Linux

[install.sh](../install.sh) expects Bash, Git and a C++20 toolchain. It checks for GCC 10 or newer. The build uses CMake 3.20 or newer, Ninja, pkg-config, OpenSSL and liburing 2.4 or newer. The QUIC libraries are required at build time even if you only use TCP. CMake also fetches cpp-httplib and GoogleTest.

Use a dedicated directory for dependency sources. The installer checks out pinned revisions and cleans build files in the ngtcp2 and ISA-L Crypto checkouts. Keep your own work outside that directory.

```bash
SRC="$HOME/.cache/embr/deps" BUILD_EMBR=1 bash install.sh
```

The installer can install missing packages with `dnf` or `apt-get`. It builds wolfSSL 5.9.2 with QUIC support and ngtcp2 1.26.0 with the wolfSSL backend under `~/.local`. On x86-64 it also builds ISA-L Crypto for parallel SHA-256. The sender looks for `cert.pem` and `key.pem` in `~/.config/embr/`. The installer creates a self-signed pair there if needed.

By default, the installer can use `sudo` to raise the system socket buffer ceilings to 16 MiB and persist the setting in `/etc/sysctl.d/90-embr-quic.conf`. To leave system settings alone, first install the build packages, then run the installer with `NO_SUDO=1`. Smaller socket buffers can limit performance or cause UDP drops.

<details>
<summary>System packages for a manual setup</summary>

On Fedora or Amazon Linux 2023 with a sufficiently recent liburing package, use

```bash
sudo dnf install gcc-c++ make cmake ninja-build autoconf automake libtool \
  pkgconf-pkg-config git openssl openssl-devel liburing-devel nasm
```

On Ubuntu 24.04 or Debian 13, use

```bash
sudo apt-get update
sudo apt-get install build-essential cmake ninja-build autoconf automake \
  libtool pkg-config git openssl libssl-dev liburing-dev nasm
```

Check `pkg-config --modversion liburing` if configuration fails. The build needs the headers for reporting whether Linux copied a zero-copy send.

</details>

```bash
NO_SUDO=1 SRC="$HOME/.cache/embr/deps" BUILD_EMBR=1 bash install.sh
```

For subsequent builds and tests, run these commands from the repository root.

```bash
cmake -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build --target embr embr_test
./build/embr_test
```

## Direct transfers

Start the sender first. The following example uses TCP on a trusted network. Replace the example IPv4 address and `TOKEN` with the sender’s address and the value printed by `push`.

```bash
# Sender
./build/embr push dataset.tar --port 10007

# Receiver
./build/embr pull TOKEN --ip 192.0.2.10 --port 10007 --out dataset.tar
```

For encryption, add `--transport quic` on both ends and allow UDP on the chosen port. To supply your own certificate and private key, add `--cert PATH --key PATH` to the QUIC sender. Share the full printed token through a trusted channel. Pulling with only an IPv4 address skips the certificate check. The token does not restrict who can connect to the sender. Restrict access to the listening port to the intended peer.

Keep the source file unchanged during the transfer. The sender caches chunk hashes in `.dataset.tar.embr.hash` beside the file, so it needs write access to that directory on a cache miss. The first run includes a full read of the source. A cache hit can make a repeat run start much faster.

### Recover a partial download

After verifying the requested chunks, `pull` automatically retries each failed chunk once on the same connection. If a replacement also fails, `pull` reports `transfer incomplete` on stderr, keeps the bitmap and exits with status 1. Check that the source still matches the file you intended to share before trying again.

1. Keep the destination and its `.dataset.tar.embr.partial` file together. Do not edit either one.
2. Restart `push` if it exited. Use its printed token and repeat `pull` with the same destination. The receiver checks the saved chunks before requesting the rest.
3. Check the exit status of `embr pull`. A verified download or an already complete file returns 0. The sender can exit successfully even if the receiver reports a failed check.

A fresh pull without `--out` refuses to replace a file named by the sender. Specifying `--out` authorizes replacement if resume or verification of the existing file fails. See [how a pull chooses its starting point](architecture.md#resume).

## Optional tracker

Use a tracker on a trusted network when the receiver knows a token but needs the sender’s address. The tracker uses HTTP. It holds a temporary mapping in memory and never carries the file itself. Both endpoints still need a direct route to each other.

```bash
# Tracker host, here 192.0.2.20
./build/embr tracker --bind 192.0.2.20 --port 10009 --ttl 10

# Sender
./build/embr push dataset.tar --transport quic --tracker http://192.0.2.20:10009

# Receiver
./build/embr pull TOKEN --transport quic --tracker http://192.0.2.20:10009
```

The default tracker listens on all IPv4 interfaces on port 10009. Registrations expire after ten minutes by default. To reuse a tracker, configure it on each host.

```bash
./build/embr trust http://192.0.2.20:10009
./build/embr trust --list
./build/embr trust --clear
```

The last command removes the saved setting. An explicit `--tracker` takes precedence over `EMBR_TRACKER`, which takes precedence over `~/.config/embr/tracker`. Supplying `--ip` on pull bypasses address lookup. A configured sender still registers with its tracker.

## Diagnostics and experiments

Use `EMBR_QUIC_STATS=1` on both commands to see how many datagrams were sent per submission and received per read. Check `copied`, `fallback`, `errors` and slot `waits` before interpreting a zero-copy result. Use `EMBR_QUIC_LOG=1` for detailed ngtcp2 logging outside timed runs.

| Variable | Where to set it | What changes |
| --- | --- | --- |
| `EMBR_TCP_SNDBUF=linux` or `grow` | TCP sender | Linux sizes the send buffer by default. The experimental `grow` policy can increase the buffer after Linux reaches its ceiling. |
| `EMBR_QUIC_EGRESS=sendmsg` | Sender | Bypass the registered packet pool and io_uring. |
| `EMBR_QUIC_EGRESS=uring-copy` or `zc` | Sender | Send through the pool with copying `SEND` or `SEND_ZC` for a controlled comparison. |
| `EMBR_QUIC_EGRESS=pool-sendmsg` | Sender | Keep the pool and use the synchronous send call. |
| `EMBR_QUIC_GSO=0` or `EMBR_QUIC_GSO_SEGS=N` | Sender | Disable UDP segmentation or lower the batch cap. |
| `EMBR_QUIC_GRO=0` | Receiver | Disable UDP receive coalescing. |
| `EMBR_QUIC_ACK_THRESH=N` | Receiver | Adjust the number of packets between acknowledgments. |
| `EMBR_QUIC_ZC_SLOTS=N` or `EMBR_QUIC_SLOT_ORDER=rr` | Sender | Change pool size or reuse the longest-free slot first. |
| `EMBR_VERIFY=inline` or `thread` | Receiver | Verify on the receiving thread or use a worker. |
| `EMBR_VERIFY_THREADS=N` | Receiver | Set verification worker count. |
| `EMBR_HASH_LANES=N` | Either | Control how many chunks are hashed together. Use 1 to disable batching. |

### Development builds

The following features depend on the build. The basic transfer commands work without them.

- **Host profile.** `./build/embr init` compares single and batched SHA-256 in memory where both are available. It saves the choice to `~/.config/embr/profile` without network traffic. `EMBR_HASH_LANES` overrides the profile. Worker sizing accounts for current CPU affinity and the cgroup v2 quota.
- **Timing.** `EMBR_STATS=1` prints measurements to stderr. Push and pull phases start after connecting. `data_begin_us` and `data_end_us` mark the first file transfer call and the return of the last completed call relative to phase start. A missing boundary reads `-1`. Pull’s `wall_us` includes verification. Push waits for the final request marker. Check for `status=verified` on pull. The byte count and the denominator of `cpu_s_per_gib` include retransferred chunks. On resume, CPU time includes rechecking saved data.
- **TCP.** With `EMBR_STATS=1`, the sender reports the selected policy at `phase=accept`. Diagnostics sample `TCP_INFO` every 16 MiB and at close. `snd_wnd` is peer credit, `notsent` is queued payload awaiting transmission and `delivery_bytes_per_sec` is the delivery rate estimated from acknowledgments. `sndbuf` and `wmem_queued` count socket memory including overhead. `phase=send_buffer` reports the old and granted limits. See [the sender’s growth criteria](architecture.md#tcp).
- **QUIC.** `EMBR_QUIC_CC=cubic` selects the default controller. `EMBR_QUIC_CC=bbr` selects experimental BBR. Set it on `push` for the file traffic. Peers can use different controllers. `EMBR_QUIC_RING=coop` requests cooperative task work. `EMBR_QUIC_LOCAL_PORT=N` fixes the client UDP port during experiments.
- **Loss and path size.** `lost` counts packets ngtcp2 declared lost. `udp_drops` reports the latest local socket drop count or `-1` if unavailable. `mtu_fallback=1` means a stall with unacknowledged large packets caused the sender to limit UDP payloads to 1,200 bytes for the rest of the connection. A prolonged outage can trigger the same behavior. The next connection probes again.
