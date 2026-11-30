# Does `SEND_ZC` pay for itself in embr's QUIC send path?

2026-11-29, 50 runs, all valid (`results/2026-11-29/runs.csv`). Every number is in `summary.md` beside it,
written from the CSVs by `scripts/plot_zc_inpath.py`, as the median of five runs with [min, max].

## 1. Question

**Q1.** At the batch sizes embr's QUIC sender forms, does io_uring `SEND_ZC` from registered buffers
lower sender-host CPU per delivered GiB, against `sendmsg` and against a copying io_uring `SEND`?
**Q2.** `SEND_ZC` cannot reuse a ciphertext buffer until the kernel's release notification arrives. Does
the resulting reuse pattern make building the next batch more expensive?

## 2. Setup

Two AWS c5n.2xlarge (Xeon Platinum 8124M, 4 cores / 8 threads) in one placement group; ENA 2.17.4g,
MTU 9001, no UDP segmentation offload; Amazon Linux 2023, kernel 6.18.62; no IOMMU groups visible.
embr `509fa7e` plus this experiment's knobs (`env.txt`). Varied: the send API, the batch cap (1, 16 or 48 packets of 1350 bytes per submission at most) and, in the control,
the free-slot order. Fixed: one connection, the sender thread pinned to one CPU, an 8 GiB file served
from memory, a receiver at its defaults that verifies every chunk's SHA-256.

## 3. Method

ngtcp2 writes each packet and its ciphertext directly into the buffer embr passes: a slot of a pool,
one slot per batch. All three APIs draw from that pool; a slot is free again when `sendmsg` returns,
when the copying `SEND`'s completion is read, or when the `SEND_ZC` notification arrives. The pool has
128, 8 and 3 slots at caps 1, 16 and 48. Free slots are taken most recently released first (MRU); the
control takes them round robin.

Runs: 3 APIs x 3 caps x 5 rounds, plus the control (copying `SEND`, cap 16, round robin) once per
round, shuffled within a round. Metric: sender-host busy CPU-seconds from `/proc/stat`, softirq
included, from the sender listening to its exit, per GiB the receiver verified. Each run also records
histograms of bytes per submission, of the reuse interval (batches since the slot's previous use) and
of packet-build time (ns per byte of the ngtcp2 write call: framing, payload copy and AEAD; one batch
in 16).

A run counts only if the sender's counters show the path asked for (for `SEND_ZC`: slab registered,
every request against it, every promised notification received), the receiver verified the file and
the NIC counted at least the bytes sent. All 50 did, with no send error, qdisc drop or ENA allowance
event. A difference is resolved only if the two min-to-max ranges do not overlap.

## 4. Result for Q1

![Figure 1](../results/2026-11-29/zc_inpath_fig1.png)

**Table 1.** `SEND_ZC` sends reported as copied: 0 of 33,192,034 at cap 1, 0 of 2,340,067 at cap 16,
0 of 934,150 at cap 48.

| Cap | API | Sender-host CPU-s/GiB | Goodput, Gbit/s | Bytes per submission, p10 / p50 / p90 |
|---|---|---|---|---|
| 1 | `sendmsg` | 2.888 [2.854, 2.950] | 3.04 [3.02, 3.14] | 1344 / 1344 / 1344 |
| 1 | copying `SEND` | 2.450 [2.385, 2.546] | 3.65 [3.43, 3.71] | 1344 / 1344 / 1344 |
| 1 | `SEND_ZC` | 3.167 [2.541, 3.632] | 2.88 [2.82, 3.41] | 1344 / 1344 / 1344 |
| 16 | `sendmsg` | 1.895 [1.781, 1.959] | 4.35 [4.32, 4.46] | 6736 / 21600 / 21600 |
| 16 | copying `SEND` | 1.830 [1.731, 1.851] | 4.42 [4.26, 4.46] | 8096 / 21600 / 21600 |
| 16 | `SEND_ZC` | 2.026 [1.860, 2.129] | 4.16 [3.73, 4.49] | 6400 / 21600 / 21600 |
| 48 | `sendmsg` | 1.817 [1.778, 1.933] | 4.28 [3.90, 4.51] | 4384 / 43200 / 64800 |
| 48 | copying `SEND` | 1.751 [1.728, 1.879] | 4.37 [4.05, 4.45] | 3024 / 50272 / 64800 |
| 48 | `SEND_ZC` | 1.844 [1.712, 1.914] | 4.23 [3.80, 4.57] | 336 / 64800 / 64800 |

`SEND_ZC` did not lower sender-host CPU per GiB at any cap. At cap 16 it was higher than the copying
`SEND`, resolved (2.026 [1.860, 2.129] against 1.830 [1.731, 1.851] CPU-s/GiB); its other five
comparisons with a copying path were not resolved on this machine. The sender limited goodput at cap 1
(its process used 1.00 CPU-seconds per second) and not at caps 16 and 48 (0.85 to 0.92; goodput 4.2 to
4.4 Gbit/s with every API). The `SEND_ZC` sender waited for a free slot a median of 11, 1,173 and 4,086
times per GiB at caps 1, 16 and 48; the copying paths never did.

## 5. Result for Q2

**Table 2.** Cap 16, 8 slots, all 8 in use at the peak in every row. Reuse interval in batches, build
time in ns/byte, CPU of the sender host in CPU-s/GiB.

| Row | Reuse p50 | Reuse p90 | Build p50 | Build p90 | CPU |
|---|---|---|---|---|---|
| Copy, MRU | 6 [5, 7] | 15 [9, 16] | 0.88 [0.88, 0.89] | 1.01 [1.00, 1.08] | 1.830 [1.731, 1.851] |
| Copy, round robin | 8 [8, 8] | 8 [8, 8] | 0.93 [0.87, 0.96] | 1.20 [1.00, 1.39] | 1.859 [1.806, 1.876] |
| `SEND_ZC`, MRU | 8 [8, 8] | 12 [11, 12] | 0.94 [0.93, 0.99] | 1.22 [1.18, 1.52] | 2.026 [1.860, 2.129] |

The data do not show that buffer reuse raises build cost. One condition holds: `SEND_ZC` reuses slots at
a longer interval (p50 8 [8, 8] against 6 [5, 7] batches, resolved). The other does not: the control
did not resolve a difference in build time (0.93 [0.87, 0.96] against 0.88 [0.88, 0.89] ns/byte), and
it moved the interval only from 6 to 8, because the copying `SEND` already has all 8 slots in use at its
peak. `SEND_ZC`'s build time is higher than the copying `SEND`'s, resolved (0.94 [0.93, 0.99] against
0.88 [0.88, 0.89] ns/byte, p50); the experiment does not say why, and the timer is wall-clock, so
interrupt work on the sender's CPU during a timed batch is inside it.

Outside the 50 runs, `summary.md` has two extra sets: `sendmsg` with reuse intervals of 1, 8 and 64
batches, and larger pools for `SEND_ZC`. None resolved a difference in CPU or build time.

## 6. Limitations

- One NIC and driver (ENA, a virtual NIC), one kernel, one machine type, one file, one path inside a
  placement group; five runs per group; sender side only, and at caps 16 and 48 the sender did not
  limit goodput. The pool follows the cap (128, 8, 3 slots). IOMMU state was not varied.
- Host CPU includes softirq work wherever the NIC's interrupts land (0.34 to 4.72 CPU-seconds per
  run; affinity recorded, not set). The timers are sampled and wall-clock. Percentiles are bucket
  floors (16 bytes; 0.01 ns/byte); p10 at cap 48 is low because submissions include control packets.

## 7. Related work

TODO(Benny)

## 8. Next question

TODO(Benny)
