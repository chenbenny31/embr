<h1 align="center">
  <img src="docs/embr.svg" width="452" alt="embr">
</h1>

<p align="center">
  <strong>A Linux file transfer engine built for high throughput and low sender CPU use.</strong><br>
  Share large files over TCP or encrypted QUIC and verify every chunk.
</p>

<p align="center">
  <a href="#quick-start">Quick Start</a> ·
  <a href="#key-findings">Key Findings</a> ·
  <a href="#architecture">Architecture</a> ·
  <a href="#benchmarks--experiments">Benchmarks</a> ·
  <a href="embr-poster.pdf">CppCon 2026 poster</a> ·
  <a href="#roadmap">Roadmap</a>
</p>

## Overview

**Request-driven file sharing.** Share a finished checkpoint while training continues. Run `embr push`, then give your colleague the token and your IP address. Their client requests the chunks it needs.

```console
sender$ embr push checkpoint.pt
[push] token: 1b7abe513d07223b
receiver$ embr pull 1b7abe513d07223b --ip 192.0.2.10
[pull] transfer complete - saved to checkpoint.pt
```

<details>
<summary>Pull by token alone with a shared tracker</summary>

Save the [tracker](docs/usage.md#optional-tracker) address once on each machine. Configure the sender before starting `push`.

```console
sender$ embr trust http://192.0.2.20:10009
sender$ embr push checkpoint.pt
[push] token: 1b7abe513d07223b
receiver$ embr trust http://192.0.2.20:10009 && embr pull 1b7abe513d07223b
```

The tracker resolves the token to the sender’s address. File data travels directly between the two machines.

</details>

**Retry damaged chunks and resume interrupted downloads.** If a chunk fails its SHA-256 check, the client requests it once more on the same connection. It tracks verified 1 MiB chunks in `.checkpoint.pt.embr.partial` beside the output. After an interruption, [repeat the pull](docs/usage.md#recover-a-partial-download) to recheck saved chunks and fetch only missing or damaged ones.

**Performance on EC2.** We sent a [1 GiB file from Virginia to Ohio](#cross-region-transfers), one client at a time. We compared medians over ten runs per tool. The embr sender reused cached SHA-256 hashes and the client verified every chunk.

- **embr TCP delivered 35% higher goodput than Ncat and used 64% less sender CPU.**
- **embr QUIC delivered 2.3× the goodput of scp with 24% less sender CPU.**
- On a [second EC2 pair](#tcp-versus-nginx-on-ec2), **embr TCP delivered 17.8% higher goodput than nginx with 5.2% more sender CPU.**

### How it differs

[scp](https://man.openbsd.org/scp.1) works well with existing SSH access. [rsync](https://download.samba.org/pub/rsync/rsync.1) can reuse matching blocks when updating a file. With embr, the recipient needs neither a shell account nor a path on your machine.

embr is also a C++20 testbed for Linux network and file I/O. TCP and QUIC share a file protocol so you can compare their cost per verified GiB.

## Key Findings

- **Receiver CPU was higher.** TCP finished sooner than Ncat in nine of ten rounds and QUIC beat scp in all ten. The embr receivers used [18% and 21% more host CPU](data/wan-2026-12-30.md#fresh-transfers), respectively.
- **Hashing was a major receiver cost in November.** OpenSSL accounted for [78% of TCP and 52% of QUIC receiver process samples](docs/experiments.md#receiver-verification). The December EC2 tests used batched SHA-256 without CPU profiling.
- **Zero-copy cost more CPU on EC2.** In a separate QUIC experiment with cooperative task work, io_uring `SEND_ZC` used more sender CPU than copying `SEND` in 15 of 16 pairs. The median penalty was 4.19%. The same binary [saved 9.57% on KVM](#send_zc-and-sender-cpu).

## Architecture

The [control and data planes](docs/architecture.md#control-and-data-planes) share one TCP connection or one bidirectional QUIC stream. Here the client has already verified the first 512 MiB of a 1 GiB file.

```mermaid
sequenceDiagram
    participant S as Sender · embr push
    participant R as Receiver · embr pull
    Note over S,R: Control plane · send() and recv()
    R->>S: HANDSHAKE
    S->>R: FILE_META · size and 1,024 chunk hashes
    Note over R: Recheck 512 saved chunks
    R->>S: CHUNK_REQ · first missing index 512
    S->>R: CHUNK_HDR · index 512
    Note over S,R: Data plane · send_file() and recv_file()
    alt TCP
        S->>R: sendfile() → socket → splice() into file
    else QUIC
        S->>R: mmap() → encrypted stream → mapped file
    end
    Note over R: Verify SHA-256 and update bitmap
```

**Control plane.** `send_msg()` and `recv_msg()` frame messages and loop over partial `send()` and `recv()` calls. The receiver can request more chunks while the sender answers earlier requests.

**Data plane.** `send_file()` and `recv_file()` each take a file descriptor, offset and length. Each call transfers one chunk or reports an error.

## Quick Start

### Build

On Linux with Git and Bash, run

```bash
git clone https://github.com/chenbenny31/embr.git
cd embr
SRC="$HOME/.cache/embr/deps" BUILD_EMBR=1 bash install.sh
```

The installer builds `./build/embr` and creates a local QUIC certificate. It can use `sudo` to install packages and raise system socket buffer limits across reboots. The [build guide](docs/usage.md#build-on-linux) covers prerequisites and setup without `sudo`.

### Transfer a file

In one terminal, start the sender and copy the full token it prints.

```bash
./build/embr push README.md --transport quic
```

In a second terminal in the same directory, replace `TOKEN` with that token. Choose a fresh output path because `--out` allows overwriting a file.

```bash
./build/embr pull TOKEN --ip 127.0.0.1 --transport quic --out received.md
cmp README.md received.md
```

Look for `transfer complete` on the receiver. A successful `cmp` prints nothing. To try TCP, omit `--transport quic` on both commands and choose a different output file.

For two machines, use the sender’s IPv4 address. Restrict port 10007 to the receiver. QUIC uses UDP and plaintext transfers use TCP.

<details>
<summary>Try a QUIC packet batching experiment</summary>

Repeat a large transfer with `EMBR_QUIC_STATS=1` on the sender. Add `EMBR_QUIC_GSO=0` for the second run. Use fresh destinations. Compare `datagrams` divided by `sends` in each [sender log](docs/usage.md#diagnostics-and-experiments).

</details>

## Design Decisions

1. **Pipeline requests.** A 1 MiB chunk is the unit of verification and retry. TCP or QUIC controls how many bytes can be in flight.
2. **Keep plaintext payloads in the kernel.** TCP sends file pages directly to the socket and receives them through a reusable pipe. Hashing still reads the file.
3. **Track two QUIC buffer lifetimes.** ngtcp2 needs source bytes until acknowledgment. Linux can keep reading encrypted `SEND_ZC` packets until it signals release. The [CppCon poster](embr-poster.pdf) shows how embr handles both.

## Benchmarks / Experiments

### Cross-region transfers

**The TCP sender used 0.57 CPU seconds to serve a prepared 1 GiB file.** The first `push` computes SHA-256 hashes before listening. Later pushes can [reuse them](docs/architecture.md#source-stability). Timings include verification by `pull` and checksum work by rsync. They exclude sender hash preparation.

Each EC2 `c5n.large` had two hardware threads on one Xeon Platinum 8124M core without SHA extensions. Median TCP connect time was 16 ms. Both files lived in tmpfs. Each transfer used one connection and QUIC used one stream. Linux scheduled the receiver and its verification worker.

Each tool had two warmups and ten measured runs in fixed order. Tables show medians and elapsed time ranges. **CPU seconds cover the whole host**, including kernel work. Goodput counts useful file bytes.

#### Plaintext

| Tool | File check | Sender CPU s | Receiver CPU s | Gbit/s | Time s (min–max) |
| --- | --- | ---: | ---: | ---: | ---: |
| embr TCP | SHA-256 per chunk | 0.57 | 2.09 | 3.11 | 2.77 (2.34–4.11) |
| Ncat | None | 1.58 | 1.77 | 2.30 | 3.74 (3.58–4.07) |

#### Encrypted

| Tool | File check | Sender CPU s | Receiver CPU s | Gbit/s | Time s (min–max) |
| --- | --- | ---: | ---: | ---: | ---: |
| embr QUIC | SHA-256 per chunk | 2.33 | 3.83 | 2.73 | 3.15 (2.84–3.48) |
| scp | None | 3.08 | 3.18 | 1.20 | 7.19 (5.85–7.49) |
| rsync | Whole file | 3.30 | 3.28 | 1.18 | 7.28 (6.57–7.44) |
| rsync `--whole-file` | Whole file | 3.11 | 3.42 | 1.17 | 7.35 (6.51–7.84) |

All three SSH commands reached about 1.2 Gbit/s. We did not isolate SSH overhead.

<details>
<summary>Retry with 512 MiB already saved</summary>

Each retry started with the same prefix. CPU seconds cover completing the file, including rechecking saved chunks. Payload counts file data sent during the retry.

| Tool | Sender CPU s | Receiver CPU s | Time s (min–max) | Payload MiB |
| --- | ---: | ---: | ---: | ---: |
| embr TCP | 0.33 | 1.44 | 1.58 (1.35–2.58) | 512 |
| Ncat | 1.57 | 1.77 | 4.01 (3.77–4.22) | 1,024 |
| embr QUIC | 1.19 | 2.32 | 1.84 (1.79–1.99) | 512 |
| scp | 3.27 | 3.04 | 7.27 (6.66–7.69) | 1,024 |
| rsync | 12.21 | 2.51 | 11.43 (11.22–11.72) | 512.021 |
| rsync `--whole-file` | 3.21 | 3.42 | 7.34 (6.52–7.90) | 1,024 |

</details>

All 144 outputs passed an independent SHA-256 check after timing. The receiver recorded UDP buffer errors during every timed QUIC pull.

[Method and limits](data/wan-2026-12-30.md) · [Raw data](data/2026-12-30-wan/) · [Run the comparison](docs/experiments.md#fresh-transfers-and-retries)

### TCP versus nginx on EC2

**embr finished first in seven of ten pairs. nginx used less sender CPU in eight.** Two new Virginia–Ohio hosts ran the same embr build. Both servers used `sendfile()`. We alternated download order for one client and a warm 1 GiB file. Median round trip was 12.9 ms.

| Path | Sender CPU s | Receiver CPU s | Gbit/s | Time s (min–max) |
| --- | ---: | ---: | ---: | ---: |
| embr TCP | 0.505 | 1.935 | 2.44 | 3.53 (2.40–5.13) |
| nginx HTTP/1.1 → curl | 0.480 | 1.285 | 2.07 | 4.14 (3.48–5.82) |
| iperf3, one stream | — | — | 2.05 | — |

Only embr verified chunks during transfer. Generating the hashes once took [0.700 sender process CPU seconds](data/wan-nginx-2026-12-30.md#hash-preparation) before timing. The iperf3 stream skipped file I/O.

The [median ranking changed with run order](data/wan-nginx-2026-12-30.md#what-the-timing-can-tell-us). Each order had just five pairs.

[EC2 results and logs](data/wan-nginx-2026-12-30.md) · [Run on two hosts](docs/experiments.md#two-ec2-hosts)

### SEND_ZC and sender CPU

`SEND_ZC` saves a copy but adds completion tracking. Each cell shows the median change in **sender process CPU seconds per verified GiB** versus copying `SEND` across 16 paired 128 MiB transfers. Negative values favor zero-copy.

| Test environment | Default io_uring | Cooperative task work |
| --- | ---: | ---: |
| EC2, ENA | +6.83% | +4.19% |
| Local KVM, TAP | +8.62% | −9.57% |

[Paired observations](docs/send-zc-pairs.csv) · [Method and earlier runs](docs/experiments.md#send_zc)

### Receiver verification

In a [separate loopback test](docs/experiments.md#receiver-verification), one worker hashing up to 16 chunks together used **42% less receiver process CPU for TCP** and **23% less for QUIC** than hashing one chunk at a time.

## Limitations

- Each push serves one nonempty file to one receiver. Direct IPv4 reachability is required. There is no NAT traversal or automatic reconnect.
- TCP is plaintext. Share the full QUIC token over a trusted channel. Anyone who can reach the listener can request the file.
- At 30% simulated packet loss, [three of 192 QUIC handshakes](bench/bench.md#packet-loss-runs) missed the ten-second deadline.
- Check the [receiver’s exit status](docs/usage.md#recover-a-partial-download). The sender can finish successfully even if a chunk fails verification twice. A verified file can still have writes pending in the page cache.

## Roadmap

- [ ] Trace send completions, scheduling delays and file writes with eBPF. Repeat the `SEND_ZC` comparison on physical NICs.
- [ ] Randomize trials of embr’s TCP send buffer growth versus Linux defaults. Test larger QUIC packets where the path MTU allows them.
- [ ] Measure one QUIC stream, multiple streams and independent connections before adding automatic connection selection to `embr init`.
- [ ] Test whether overlapping writes and verification keeps the QUIC receiver draining its socket on slow storage.

## Documentation

- [Build, direct transfers, tracker and diagnostics](docs/usage.md)
- [Protocol, resume and buffer ownership](docs/architecture.md)
- [Experiment methods, results and data](docs/experiments.md) · [Benchmark notebook](bench/bench.md)
- [CppCon 2026 poster](embr-poster.pdf) · [Full-size image](embr-poster.png)
- [Mozilla Public License 2.0](LICENSE)
