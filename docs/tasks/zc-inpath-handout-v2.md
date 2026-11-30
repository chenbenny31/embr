# Handout v2: does SEND_ZC pay for itself in embr's real QUIC send path?

For: Claude Code, working in the embr repository.
Owner: Benny. Revised 2026-11-29. Replaces v1. Report needed by Monday night
(2026-11-30); the runs should happen today if Gate 0 and Gate 1 allow.

## What changed from v1

- The standalone microbenchmark is dropped. All measurements run in embr's real
  QUIC sender. That a size crossover exists is already documented elsewhere, so
  re-measuring it is not the point.
- The question is now about embr's actual batch sizes and about buffer reuse.
- A control experiment isolates buffer reuse order from the send API.
- Gate 0 has one new first question: where the AEAD writes its ciphertext.

## 1. What you are producing

`docs/zc-inpath.md`, two pages at most, with the code changes, raw data and
figures behind it. A systems professor will read it in five minutes. Every number
must be traceable to a row in a CSV file in the repo.

## 2. The questions

**Q1.** At the QUIC batch sizes embr actually forms, does registered `SEND_ZC`
lower sender-host CPU per delivered GiB, compared with `sendmsg` and with copying
io_uring `SEND`?

**Q2.** `SEND_ZC` cannot reuse a ciphertext buffer until its release notification
arrives. Does the resulting reuse pattern make building the next batch more
expensive?

Q2 is a hypothesis, not a fact. A pool of 64 slots may in practice cycle through
two. The reuse pattern has to be measured, not assumed.

## 3. Ground rules

1. Work in gates. Stop at the end of each gate and wait for Benny's sign-off.
2. Design before code. Gate 0 produces no code.
3. No number goes into the report without a run that produced it. If a run fails
   or a check does not pass, say so. Do not estimate or fill gaps.
4. Treat every kernel, io_uring and ngtcp2 fact in this handout as a claim to
   verify against installed headers, man pages, source and a runtime probe. If the
   handout is wrong, say where and follow the source.
5. Loopback and veth results are functional tests only. Zero-copy is effectively
   disabled on those paths. They never appear in the report as measurements.
6. Ask before creating or changing any cloud resource and before any command that
   costs money.
7. Show changes as named chunks with stopping points. Do not apply fixes with
   `sed -i`; describe what is wrong and what to change.
8. Do not write claims about other people's work. Benny writes related work.
9. Do not attribute CPU to encryption, kernel copy or notification handling from
   process user/sys time alone. Only the sampled timers in section 6 support such
   statements.

## 4. Gate 0: read the repo and report (no code)

One page at most, answering in this order:

1. **Where does the AEAD write ciphertext?** Trace the buffer passed as the
   destination of the ngtcp2 packet-write call. Is it the slab that is then handed
   to the send call, or a scratch buffer that is copied into a send buffer
   afterwards? If it is a scratch buffer, rotating send slabs does not change where
   encryption writes, and Q2 needs a different design. Say so and stop.
2. How are send buffers allocated, chosen and released today? Is there a pool, what
   is its capacity, and in what order are free slots reused?
3. Does the sender use UDP GSO? How is the number of packets per submission
   decided, and what limits it (congestion window, pacing, flow control, data
   available)? Is there a knob for a maximum?
4. Which send paths exist (`sendmsg`, io_uring `SEND`/`SENDMSG`,
   `SEND_ZC`/`SENDMSG_ZC`, registered buffers), and how is one selected?
5. How are zero-copy notifications handled, and is the "sent as a copy anyway"
   usage report checked?
6. What causes the registered-buffers fallback warning in test runs? It must be
   fixed or explained before any run counts.
7. What is missing for section 5 and section 6, and the smallest change that adds
   it.

Stop for sign-off.

## 5. Gate 1: knobs and counters

Add only what Gate 0 found missing. All of it off by default or free when unused.

### Knobs

| Knob | Values |
|---|---|
| Send API | `sendmsg`; io_uring copying send; io_uring `SEND_ZC` with registered buffers |
| Batch cap (max QUIC packets per submission) | 1, 16, 48 |
| Free-slot selection | most recently released first; round-robin |

All three APIs draw from the same pool with the same capacity and, for the two
io_uring paths, the same queue depth. Both slot policies must be O(1). Check that
cap 48 fits the kernel's GSO segment limit and the 64 KB datagram limit at embr's
packet size; if not, propose the nearest valid value.

### Counters, per run

- Bytes delivered, as confirmed by the receiver, and wall time.
- Submissions, and a histogram of actual bytes per submission. The cap is a
  maximum; the report needs what was really sent.
- Zero-copy notifications and how many reported a copy.
- Pool: capacity, peak slots in use, exhaustion events.
- Reuse interval: for each slot use, the number of batches since that slot was
  last used. Keep a histogram.
- Sampled packet-build time: time the packet-write call (framing, assembly copy
  and AEAD together) for one batch in every K, and record nanoseconds per byte. Use
  the same sampling rate in every run. If the encrypt callback can be timed
  separately at low cost, record that too and label it separately.
- Send errors by errno.

Finish with a loopback smoke test that exercises every knob combination once and
prints every counter. Stop for sign-off.

## 6. Gate 2: the 50 runs

### Environment

- Two hosts with a real NIC between them.
- A kernel whose `SEND_ZC` and usage report pass the runtime probe.
- Source file served from memory so disk I/O is not in the measurement.
- Propose instance types and a cost estimate, then wait for sign-off.

### Capture into `results/<date>/env.txt`

Kernel version, distribution, CPU model and core count, instance type, NIC driver
and version, MTU, `ethtool -k` output, interrupt affinity, visible IOMMU
configuration (kernel command line and whether IOMMU groups exist), relevant
sysctl and ulimit values, liburing, ngtcp2 and wolfSSL versions, compiler and
flags, git commit. Record the IOMMU state; do not vary it.

### Main matrix: 45 runs

3 send APIs x 3 batch caps x 5 rounds, free-slot policy fixed at most recently
released first.

### Control: 5 runs

Copying io_uring send, batch cap 16, free-slot policy round-robin. Same pool
capacity and queue depth as the main matrix. This is compared with the five
copying-send, cap-16 runs of the main matrix. Only the reuse order differs.

### Procedure

- Pre-flight, before the matrix: on the two target hosts, run one short `SEND_ZC`
  transfer at each batch cap and report the copied fraction and the
  bytes-per-submission histogram. If most sends are reported as copied, or if
  actual submissions stay the same size regardless of the cap, stop and report
  before spending the 50 runs.
- Same transfer in every run, large enough that a run lasts well over ten seconds.
- Randomise run order within each round. Reboot nothing between runs; note anything
  that changes.
- Measure on the sender host: system-wide busy CPU time over the transfer from
  `/proc/stat`, including softirq, and process user and system time.
- Measure on the receiver host: goodput and CPU, to show whether the receiver is
  the bottleneck.

### Output

One CSV row per run:

`run_id, round, api, batch_cap, slot_policy, pool_capacity, queue_depth,
bytes_delivered, wall_s, goodput_gbps, submissions, bytes_per_submit_p10,
bytes_per_submit_p50, bytes_per_submit_p90, zc_notifs, zc_copied,
pool_peak_in_use, pool_exhausted, reuse_interval_p50, reuse_interval_p90,
build_ns_per_byte_p50, build_ns_per_byte_p90, send_errors,
sender_proc_user_s, sender_proc_sys_s, sender_sys_busy_s,
sender_cpu_s_per_gib, receiver_cpu_s_per_gib`

Histograms go in separate files named by `run_id`.

Deliver the CSV, `env.txt`, and a half-page plain summary including anything
surprising or broken. Stop for sign-off.

## 7. Gate 3: the report

`docs/zc-inpath.md`, plus `scripts/plot_zc_inpath.py` that regenerates the figures
from the CSV.

### Structure

1. **Question.** Q1 and Q2 in two or three sentences.
2. **Setup.** Hardware, kernel, NIC, what was varied, what was held fixed.
3. **Method.** The three send APIs, the batch cap, the pool and its two slot
   policies, the validity checks, the metrics.
4. **Result for Q1.** Figure 1 and Table 1, then three or four sentences.
5. **Result for Q2.** Table 2, then three or four sentences.
6. **Limitations.** At least: one NIC and driver, one kernel, a virtual NIC if in
   the cloud, one machine type, sender side only, one file and one network
   condition, IOMMU state not varied, sampled timers.
7. **Related work.** Leave as `TODO(Benny)`.
8. **Next question.** Leave as `TODO(Benny)`.

### Figure 1

Sender-host CPU-seconds per delivered GiB. Grouped by batch cap, one bar per send
API, median of five with min-to-max bars.

### Table 1

Per API and batch cap: goodput, actual bytes per submission (p10, p50, p90), and
for `SEND_ZC` the fraction of sends reported as copied.

### Table 2

Three rows at batch cap 16: copying send with most-recent-first; copying send with
round-robin; `SEND_ZC` with most-recent-first. Columns: reuse interval (p50, p90),
packet-build nanoseconds per byte (p50, p90), sender CPU-seconds per GiB.

### How to state the results

- A difference counts only if the min-to-max ranges of the two groups do not
  overlap. Otherwise write that the difference was not resolved on this machine at
  the measured batch sizes.
- For Q2, two things are needed before saying that buffer reuse raises build cost:
  the control shows a resolved difference in build time, and `SEND_ZC` shows longer
  reuse intervals than copying send. If either is missing, say which.
- If `SEND_ZC` runs reported copies, say so next to every `SEND_ZC` number.
- Plain and short. No adjectives about the results. Every number carries its unit.

## 8. Out of scope

A standalone microbenchmark, a size sweep beyond the three caps, the receive path,
TCP, multi-threaded senders, varying IOMMU or NIC settings, kernel changes, changes
to embr's Transport or Buffer interfaces beyond the knobs above, and new features.

## 9. Done means

- The knobs and counters build from a clean checkout with one documented command.
- `results/<date>/` holds the CSV, histograms and `env.txt` for all 50 runs.
- The plotting script reproduces Figure 1 from that CSV.
- `docs/zc-inpath.md` is two pages or less and each number in it matches the CSV.
- The registered-buffers warning is fixed or explained in the report.

## 10. Leads for Benny's related-work section

For Benny to read and cite himself. Not for the report body.

- Linux kernel documentation, `MSG_ZEROCOPY`:
  https://docs.kernel.org/6.5/networking/msg_zerocopy.html
- de Bruijn and Dumazet, "Optimizing UDP for content delivery: GSO, pacing and
  zerocopy", Linux Plumbers 2018 (Figure 3 and the zerocopy section):
  https://lpc.events/event/2/contributions/106/attachments/104/129/willemdebruijn-lpc2018-udpgso-paper-DRAFT-1.pdf
- Begunkov, io_uring zerocopy send v5 cover letter, July 2022:
  https://lore.gnuweeb.org/io-uring/cover.1657643355.git.asml.silence@gmail.com/
- Begunkov's reply on veth and zero-copy, February 2025:
  https://lkml.iu.edu/hypermail/linux/kernel/2502.2/05015.html
- Meta mvfst `tperf`, the `udp_gso_zerocopy_inplace` backend and its
  `--udp_zerocopy_min_bytes` and `--udp_zerocopy_pool_buffers` flags:
  https://github.com/meta/mvfst/blob/51a9df81/quic/tools/tperf/tperf.cpp
- Hao Zhu, "QUIC network stack optimization using syscall batching":
  https://www.nsg.ee.ethz.ch/files/public/theses/2024-io_uring_quic_network_stack/thesis-2.pdf
- Jasny et al., "io_uring for High-Performance DBMSs: When and How to Use It",
  PVLDB 2026: https://arxiv.org/pdf/2512.04859v1
