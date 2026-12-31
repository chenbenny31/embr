# File transfer experiments

The [README](../README.md#benchmarks--experiments) highlights selected results. These experiments used different versions of embr, machines and file sizes. Each comparison below stays within one experiment.

**Goodput** counts file bytes delivered per unit of wall time. **Process CPU** adds user and system time for one process. **Host CPU** also includes work elsewhere on the host, such as handling interrupts, and any unrelated activity during the interval. One CPU second per GiB means the equivalent of one fully occupied core for one second per GiB. Several cores can do that much work in less than a second.

## SEND_ZC

The question was whether skipping the copy from an encrypted packet buffer into the kernel saves sender CPU. The application still needs to build packets, keep memory alive and process notifications when Linux releases that memory. The [buffer lifetime rules](architecture.md#buffer-ownership) explain why those notifications matter.

### Paced QUIC on EC2 and KVM, December 19, 2026

Both systems used the same experimental binary based on `ff36b7f` with instrumentation and a change to retry pending stream data before a control-only write. The original 2 GiB comparison stopped before completing a round. The revised 128 MiB results are exploratory. The retry change was subsequently integrated in `f8affbe`. Further changes to receive credit came later.

- **EC2.** Two `c6in.4xlarge` instances in one placement group used ENA, Linux 6.18.65 and Xeon Platinum 8375C CPUs.
- **KVM.** A two-vCPU guest sent through virtio-net and TAP to its host on a Ryzen 9 9900X system with Linux 7.3.9.
- **Workload.** One QUIC stream carried 128 MiB of zeros from RAM with cached source hashes. The receiver wrote to tmpfs and verified each 1 MiB chunk. Both operations used 32 registered slots, a ring depth of 64 and a cap of 16 datagrams per send.
- **Order.** Each round paired adjacent transfers using copying io_uring `SEND` and fixed-buffer `SEND_ZC`. The order was balanced. These rows put transmit interrupts on a different vCPU from the sender. The acknowledgment interrupt shared that CPU on KVM and ran on a third core on EC2.

Each cost below is sender process CPU seconds per verified GiB, including startup and drain. The percentage is the median change **within pairs**. Dividing the two column medians gives a different statistic.

| System | Ring | Median `SEND` | Median `SEND_ZC` | Paired change | Pairs where copying used less CPU |
| --- | --- | ---: | ---: | ---: | ---: |
| EC2 ENA | Default | 1.321 | 1.418 | +6.83% | 16/16 |
| EC2 ENA | Cooperative | 1.314 | 1.379 | +4.19% | 15/16 |
| KVM TAP | Default | 0.974 | 1.048 | +8.62% | 16/16 |
| KVM TAP | Cooperative | 0.973 | 0.876 | −9.57% | 0/16 |

With cooperative task work (`IORING_SETUP_COOP_TASKRUN`), the median excess rescheduling interrupts per GiB fell to zero on both systems. That counter alone could not predict the cheaper operation. CPU models, kernels, interrupt accounting and receiver topology also differed. These runs cannot isolate a driver effect or justify choosing one operation on every machine.

### Earlier experiments without pacing

**November 30.** Ten paired rounds per ring on `c5n.2xlarge` hosts used 8 GiB files, 32 slots and a cap of 16 datagrams. With transmit interrupts off the sender CPU, cooperative task work reduced the median `SEND_ZC` process CPU premium from **3.31% to 0.76%**. Median rescheduling interrupts on the sender CPU during zero-copy transfers fell from about 46,592 to about one per GiB. Those are per-CPU counters. They cannot assign a cost to individual interrupts.

**November 29.** In an earlier 50-run sweep, 36,466,251 zero-copy release notifications reported no copies. With a batch cap of 16 and the most recently freed slot reused first, median sender **host** CPU seconds per GiB were 1.830 for copying `SEND`, 1.895 for `sendmsg` and 2.026 for `SEND_ZC`. Each row had five runs. Usage reporting covers the kernel send operation only.

[November study](zc-inpath.md) · [Sweep results](../results/2026-11-29/summary.md) · [Individual runs](../results/2026-11-29/runs.csv)

### Recalculate the paired comparisons

[send-zc-pairs.csv](send-zc-pairs.csv) contains 84 pairs, one row per pair. The November rows join the `ring-orig` and `ring-coop` series separately by round from the November 30 confirmation run. Interrupt counts are divided by eight for the 8 GiB file. December rows come from the `small16` and `matched` series of the December 19 study’s `analysis/matched-pairs.csv`. The extract includes all 16 rounds in each of the four conditions above. It excludes other batch sizes, interrupt placements and receivers. `first` records which operation ran first.

Run this calculation from the repository root with Python 3.

```bash
python3 - <<'PY'
import csv
from collections import defaultdict
from statistics import median

changes = defaultdict(list)
with open("docs/send-zc-pairs.csv", newline="") as pairs:
    for row in csv.DictReader(pairs):
        key = row["study"], row["system"], row["ring"]
        copy_cost = float(row["send_cpu_s_per_gib"])
        zc_cost = float(row["send_zc_cpu_s_per_gib"])
        changes[key].append(100 * (zc_cost / copy_cost - 1))

for key, values in sorted(changes.items()):
    print(*key, f"{median(values):+.2f}%", sum(x > 0 for x in values), "of", len(values))
PY
```

## Cross-region transfers, December 30, 2026 UTC

The [six-way comparison](../data/wan-2026-12-30.md) used two EC2 `c5n.large` hosts and the working tree based on `56a4f49`. The sender had already prepared the source hashes. Both embr receivers used one verification worker and 16 hash lanes. See [receiver verification](#receiver-verification) for experiments that vary them.

For [fresh transfers](../data/2026-12-30-wan/fresh/results.txt), median CPU seconds per GiB on the sending and receiving hosts were 0.57 and 2.09 for embr TCP, compared with 1.58 and 1.77 for Ncat. For QUIC they were 2.33 and 3.83, compared with 3.08 and 3.18 for scp. A [second EC2 pair](#single-client-nginx-comparison) ran nginx and iperf3 alongside a fresh embr TCP baseline.

For [retries](../data/2026-12-30-wan/retry/results.txt) with 512 MiB saved, the sender spent 0.33 CPU seconds per completion on TCP and 1.19 on QUIC. Delta rsync sent roughly half the file and used 12.21 sender CPU seconds, compared with 3.21 for `--whole-file`. The [summary](../data/2026-12-30-wan/summary.tsv) normalizes CPU per useful GiB.

## Cross-region transfer, November 22, 2026

This run used `1bfdaf8` with a benchmark harness change, before QUIC pacing. Two `c5n.large` instances ran Amazon Linux 2023 with Linux 6.18.62. The sender was in `us-east-1` and the receiver in `us-east-2`. Round-trip time was 10.9 ms. A 1 GiB random file and its destination were on tmpfs. Each row had two warmups and ten timed transfers with output verification.

The table gives medians. A value in either host column includes all CPU activity there during the transfer. Process and host columns overlap and should never be added.

| Transfer | Gbit/s | Wall s | Sender process CPU s | Sender host CPU s | Receiver host CPU s |
| --- | ---: | ---: | ---: | ---: | ---: |
| TCP | 1.96 | 4.37 | 0.22 | 0.54 | 3.99 |
| QUIC `SEND_ZC` | 1.71 | 5.01 | 3.36 | 4.06 | 5.33 |
| QUIC `sendmsg` | 1.71 | 5.03 | 3.15 | 3.44 | 5.35 |
| QUIC `SEND_ZC` + GSO | 1.71 | 5.01 | 2.27 | 2.59 | 5.28 |
| QUIC `sendmsg` + GSO | 1.71 | 5.01 | 2.33 | 2.58 | 5.30 |
| netcat | 2.21 | 3.88 | — | 1.69 | 1.77 |
| scp | 1.19 | 7.20 | — | 3.02 | 3.15 |

GSO let the application submit roughly 15 packets per send with the then-current cap of 16. Linux segmented these batches in software. Sender process CPU fell by 32% with `SEND_ZC` and 26% with `sendmsg`. The two zero-copy rows together reported zero copies in 8,823,204 timed sends.

In November, QUIC with `SEND_ZC` and GSO delivered 1.71 Gbit/s at 2.59 sender host CPU seconds per GiB. The other encrypted tool, scp, delivered 1.19 Gbit/s at 3.02 sender host CPU seconds per GiB. The November run did not include rsync.

[Environment and profiles](../data/wan-2026-11-22.md) · [Timed results](../data/2026-11-22-wan/default/results.txt) · [Sender log](../data/2026-11-22-wan/default/sender/push.embrquicgso.log)

## Receiver verification

**Where did the November receiver spend CPU?** In separate profiling passes on the same machines, OpenSSL’s `libcrypto` accounted for 7.37 of 9.44 percentage points of all samples attributed to [embr TCP](../data/2026-11-22-wan/profiles/profile.embrtcp.receiver.txt) and 6.71 of 12.95 for [QUIC with GSO](../data/2026-11-22-wan/profiles/profile.embrquicgso.receiver.txt). Those ratios give about **78% and 52% of the receiver process**. That build used OpenSSL for SHA-256 chunk verification and wolfSSL for QUIC encryption. The CPUs lacked SHA extensions.

These profiles explain why hashing was worth optimizing. They measure different intervals and a different scope from the whole-host timings above. Subtracting those percentages from host CPU would give an unreliable estimate of the cost of disabling verification.

**Which optimization helped?** Two [December 29 loopback experiments](../data/2026-12-29-verify-worker.txt) used the same 1 GiB file on tmpfs. Each had one warmup pair and six measured pairs in alternating order. The receiver could use CPUs 2 and 3 on separate physical cores. Linux scheduled the threads. Each row compares medians within one experiment, from the start of the pull after connection setup through verification. Process CPU time adds up the work of all receiver threads.

| Change | Transport | Wall time | Receiver CPU time |
| --- | --- | ---: | ---: |
| Inline → one worker, 16 hash lanes | TCP | 449 → 307 ms | 440 → 480 ms |
| Inline → one worker, 16 hash lanes | QUIC | 892 → 720 ms | 881 → 876 ms |
| One → 16 hash lanes, one worker | TCP | 488 → 272 ms | 748 → 433 ms |
| One → 16 hash lanes, one worker | QUIC | 698 → 681 ms | 1,100 → 843 ms |

**A worker let receiving and hashing overlap.** Both transports finished sooner in all six pairs. TCP used more process CPU in every pair. QUIC used less in three pairs and more in three.

**Batching let one worker hash up to 16 chunks together.** CPU time fell in every pair, by 42% for TCP and 23% for QUIC comparing medians. QUIC wall time improved in four of six pairs. The sender shared the host and the kernel reported some UDP receive-buffer drops. The tests had separate baselines, so compare across each row. The [earlier batching experiment](../data/2026-11-22-sha256-multi-buffer/applied-loopback.txt) also varied CPU availability. The savings on the current build over a real network remain unmeasured.

The receiver sizes its worker pool from the available CPU budget. With batched hashing it normally uses one worker when a CPU is available alongside the receiving thread. With single-chunk hashing it can use up to four. Explicit `EMBR_VERIFY` and `EMBR_VERIFY_THREADS` settings override automatic selection. See [worker selection](../src/core/pull.cpp) and [hashing and CPU limits](../src/core/hash.cpp).

## Recovery and packet loss

**Resume.** On November 24, a 24-thread desktop pulled a RAM-backed 1 GiB file over TCP loopback with 1,023 of 1,024 chunks marked complete. Both implementations verified the marked chunks and requested only the last one. Across five rounds, parallel checks reduced median wall time from 0.47 s to 0.05 s. Pull CPU time increased from 0.46 s to 0.49 s. Faster recovery used more cores. Cold storage can change the result.

[Resume timings](../data/2026-11-24-resume-check/check-times.txt) · [Harness](../data/2026-11-24-resume-check/harness/checkbench.sh)

**Packet loss.** A private network namespace dropped packets in each direction during 20 MB QUIC transfers. Three rows below used 10% loss. The ICMP case also occurred without injected loss. These are separate regression checks.

| Failure | Before | After |
| --- | --- | --- |
| Losing the first datagram ended the sender | 6 failures in 24 | 0 in 36 |
| ICMP connection refusal ended a send | 11 failures in 2,400 | 0 in 4,800 |
| Sender waited for an acknowledgment with sends still queued | 13–17 s | 1.4–2.3 s after submitting before waiting |
| Recovery stopped probing at the minimum window | 1 stall in about 300 | 0 in 1,504 with ngtcp2 1.26.0 |

The timing row predates receive batching. At 30% loss in each direction, 3 of 192 attempts missed the ten-second handshake deadline. [Method, failures and logs](../bench/bench.md#packet-loss-runs)

## Local measurements

- **TCP file I/O.** A v0.7 syscall trace of 1 GiB counted 1,024 `sendfile` calls on push and 4,096 `splice` calls plus 1,024 verification mappings on pull. Ncat used 131,072 reads and 131,072 sends. Syscall counts describe the path but cannot measure every memory copy.
- **UDP batching.** In ten early 1 GiB loopback trials per configuration, GSO reduced median sender kernel time from 1.04 to 0.81 s with `SEND_ZC` and from 0.95 to 0.75 s with `sendmsg` when the receiver acknowledged every second packet. Loopback reported copies for zero-copy sends. [Batching results](../bench/bench.md#gso-loopback) · [Send-only cost](../bench/bench.md#egress-cost)
- **Receiving.** Across five 1 GiB loopback trials per configuration, reading one packet at a time delivered 3.69 Gbit/s. Draining queued packets before sending acknowledgments reached 6.98 Gbit/s. Adding GRO reached 8.03 Gbit/s. Under 10% simulated loss, dropping entire batches together raised transfer time from about 1.4 to 8 seconds. [Receive path and raw data](../data/receive-path.md)
- **C++ ownership.** On a Ryzen 9 9900X, ten alternating rounds of 20 million lifetimes measured 15.552 ns per `Buffer` lifetime and 1.649 ns for a function pointer with inline slot state. The objects occupied 56 and 40 bytes. This measures a complete construct, move and release loop. It cannot predict the fraction of transfer time spent on ownership. [Benchmark source](../bench/erasure_cost.cpp) · [Corrected method and raw output](../bench/bench.md#desktop-ownership-cost)

## Running your own comparison

Start with the [build instructions](usage.md#build-on-linux). The [benchmark harness](../bench/bench.sh) needs GNU time. For QUIC it checks for Linux 6.2 or newer, at least 1 MiB of locked memory allowance and socket buffer ceilings of at least 4 MiB. The following loopback check uses a fresh directory for the 1 GiB input, output and logs. It leaves system caches intact. The harness defaults to dropping caches if you omit `CACHE_DISCIPLINE=keep`.

```bash
work=$(mktemp -d)
FILE="$work/input" OUT="$work/output" RESULTS="$work/results.txt" \
  CACHE_DISCIPLINE=keep ROWS="embrtcp embrquicdef" RUNS=3 WARMUP=1 \
  bash bench/bench.sh loopback
echo "$work"
```

Use [the two-host harness](../bench/wan.sh) for NIC measurements. Record the revision, kernel, CPU affinity, interrupt placement, storage, socket limits and file size. Save all attempts, including failures. Verify output contents and compare CPU at both ends alongside goodput. A new build running this harness measures that build. Historical scripts, conditions and results are indexed in the [benchmark notebook](../bench/bench.md#raw-data-archive) and [data catalog](../data/README.md).

### Fresh transfers and retries

Use `PASSES="fresh retry"` to compare six ways to move one file. Both passes use the **current default QUIC sender**, which can fall back to copying. The historical table above forced particular QUIC send operations.

| Row | Wire protocol | File checksum during timing | On retry |
| --- | --- | --- | --- |
| `embrtcp` | Plaintext TCP | SHA-256 per 1 MiB chunk | Recheck saved chunks, request the rest. |
| [`nc`](https://nmap.org/ncat/guide/ncat-file-transfer.html) | Plaintext TCP | None | Start over. |
| `embrquicdef` | Encrypted QUIC | SHA-256 per 1 MiB chunk | Recheck saved chunks, request the rest. |
| [`rsync`](https://download.samba.org/pub/rsync/rsync.1) | Encrypted SSH | Whole-file transfer checksum | Match blocks against the saved prefix. |
| `rsync-whole` | Encrypted SSH | Whole-file transfer checksum | Skip block matching and send the entire file. |
| [`scp`](https://man.openbsd.org/scp.1) | SFTP over encrypted SSH | None | Start over. |

The file checksum column covers content checks performed by the transfer tool. SSH protects packets in transit even when the tool does no separate file checksum. In rsync, `--whole-file` turns off delta matching and leaves the transfer checksum enabled. The [December report](../data/wan-2026-12-30.md#what-each-tool-checked) distinguishes these checks from the independent SHA-256 comparison after timing.

Fresh trials start without a destination. With no basis file, [rsync has no existing blocks to match](https://rsync.samba.org/how-rsync-works.html). The retry comparison is where the CPU and network tradeoff of matching blocks matters most.

Each retry starts from a **staged interruption**. Before timing, the harness saves half the file rounded down to whole MiB, or `RETRY_MIB` if supplied. It restores that prefix before every attempt. For embr it sizes the output to the full file length and builds the same progress bitmap used by [resume](architecture.md#resume). The pull must request exactly the remaining chunks. Both rsync retry rows use `--partial` to model retained output. The harness measures time to finish from that state. It excludes the initial download, interruption and fixture preparation.

On two dedicated hosts with the same checkout and build, install GNU time, Ncat, OpenSSH and rsync. The receiver also needs Python 3 for the retry fixture. Use a private network, restrict the test ports to the peer, and configure noninteractive SSH from the receiver to the sender. The harness replaces its output file. Use dedicated paths and leave room for the file, its saved prefix and rsync’s temporary output.

```bash
# On the receiver, set SENDER_IP, SENDER_USER and SSH_KEY for the sender first.
PASSES="fresh retry verify-inline verify-worker verify-one-lane" RUNS=10 WARMUP=2 \
  CACHE_DISCIPLINE=keep bash bench/wan.sh
```

The three verification passes use fresh transfers over embr TCP and default QUIC. Compare `verify-inline` with `verify-worker` to hold the hash lane policy constant and change where verification runs. Compare `verify-one-lane` with `verify-worker` to keep one worker and change how many chunks it can hash together. Check the `[verify]` lines in `results.txt.<row>.recv.log` for the actual worker count and lane width on builds with `EMBR_STATS`. If the machine already uses one lane, the last two passes are equivalent.

To restrict the receiver, set `PULL_CPUS` to a Linux CPU list selected with `lscpu -e=CPU,CORE`. For example, `PULL_CPUS=2,3` allows either thread to run on either CPU.

In each pass’s `results.txt`, `sender_cpu` gives whole-host CPU seconds during the transfer. Divide by `remaining_bytes / 2**30` to compare sender CPU per useful GiB. The measurement includes kernel work and the SSH connection used to sample counters. embr computes or loads the source hashes before listening, so the first hash pass falls outside this measurement.

`remaining_bytes` is the file size minus the saved prefix. Both `gbps` and `recv_cpu_s_per_gib` use that amount so restarting from scratch earns no extra credit. `literal_bytes` counts file payload from the requested ranges, rsync statistics or the full file for scp and Ncat. It excludes headers and retransmissions. GNU time covers the receiver command, including any internal verification. The independent final SHA-256 check runs outside the timed interval for every row. Use larger files if the timer rounds results to zero. Failed connection attempts are logged separately from successful trials.

For local checks, run `bash bench/test_compare.sh`. Set `WITH_SSH=1` to include all six rows when SSH to `127.0.0.1` is configured. For manual runs, set `TRANSFER_CASE=fresh` or `TRANSFER_CASE=retry` on `bench/bench.sh loopback`. The SSH rows use a remote source even on loopback, because local rsync copies normally skip delta matching.

### Single-client nginx comparison

#### Two EC2 hosts

The [two-host harness](../bench/tcp_nginx_wan.py) compares the cost of serving the same prepared file over plaintext TCP. It alternates between an embr pull and an HTTP/1.1 download to curl. A reverse iperf3 stream sends data in the same direction. See the [EC2 results and replay](../data/wan-nginx-2026-12-30.md) and the [plan](../data/2026-12-30-wan-nginx/plan.txt).

Use two dedicated Linux hosts with the same Release build, Python 3.9 or later, ethtool, iperf3 and more than 1 GiB free in `/dev/shm` on each. The sender also needs nginx and strace, and the receiver needs curl. Restrict TCP ports 10007, 18080, 5201 and 18453 on the sender to the receiver. The control socket assumes a trusted peer. Use `--nic` to select the interface if it differs from `ens5`.

From the repository root, start the sender first. Set `SENDER_IP` on the receiver. Use the source revision you built in both commands.

```bash
# Virginia
python3 bench/tcp_nginx_wan.py sender --revision 56a4f49-dirty --smoke > smoke.sender.log

# Ohio
python3 bench/tcp_nginx_wan.py receiver --revision 56a4f49-dirty --peer "$SENDER_IP" --smoke > smoke.receiver.log
```

The small check traces `sendfile()` for 64 MiB. On success, repeat both commands without `--smoke` and redirect to `main.sender.log` and `main.receiver.log`. This disables tracing and runs two warmup blocks followed by ten measured blocks. Keep both logs. Join records on `block` and `case`, and include only positive block numbers in the timing analysis.

#### TCP send buffer comparison

Add `--sndbuf-seed 413` to both two-host commands to compare Linux autotuning with embr’s experimental [growth rule](architecture.md#tcp). Use the same integer on both hosts. Each block runs two fresh, verified pulls with one sender binary and the same cached file. This mode uses ports 10007 and 18453 and skips nginx and iperf3.

Start with `--smoke` to check that the Linux control never sets `SO_SNDBUF`. For the full run, remove `--smoke`. The seed randomizes the order with each policy first in five of the ten measured pairs. Compare `tcp-linux` with `tcp-grow` within each positive block. Keep every pair, including those with no buffer change. The sender log records the byte offset and old and granted limits for each growth event. Faster delivery can trigger growth, so grouping by observed buffer size biases the comparison.

#### Loopback and verifier placement

The [loopback harness](../bench/tcp_nginx.py) compares embr TCP with nginx serving a static file to curl. It also measures the sender’s initial hash preparation, a three-second iperf3 stream and three placements for one verification worker. See [the results and replay](../data/tcp-nginx-2026-12-30.md).

Use a Linux Release build with Python 3.11 or later, curl, nginx, iperf3, iproute2 and util-linux. Choose a tmpfs directory with space for the source and destination. This command uses a private network namespace, a temporary nginx configuration and one client at a time. The process needs permission to create user and network namespaces.

Use `lscpu -e=CPU,CORE,SOCKET` to select CPUs on your machine. The example uses CPU 0 for the harness, CPU 2 for the sender and CPUs 6 and 7 for the client. CPU 18 is the SMT sibling of CPU 6. Substitute your own numbers before running.

```bash
unshare --user --map-current-user --keep-caps --net --mount --pid --fork --mount-proc \
  bash -ec 'ip link set lo up
    taskset -c 0 python3 -B bench/tcp_nginx.py --embr build/embr \
      --sender 2 --receiver 6 --sibling 18 --other 7' > tcp-nginx.txt
```

Blocks numbered zero and below are warmups. `tcp` and `nginx` are the primary cases. `same`, `sibling` and `separate` change verification thread placement. The `prepare` row records CPU time to hash a warm file without a saved digest list. A timed embr download must use cached hashes and report successful verification. Every file is checked independently after timing. The harness stops if any comparison fails.
