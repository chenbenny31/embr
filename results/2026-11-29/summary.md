# SEND_ZC in embr's QUIC send path: tables from the runs

Source: `runs.csv`, 50 rows, 50 valid. Medians are over rounds; [min, max] is the range over rounds.

## Figure 1 data: sender-host CPU-seconds per delivered GiB (slot policy mru)

| Batch cap | API | Runs | Median [min, max] |
|---|---|---|---|
| 1 | sendmsg | 5 | 2.888 [2.854, 2.950] |
| 1 | uring_copy | 5 | 2.450 [2.385, 2.546] |
| 1 | send_zc | 5 | 3.167 [2.541, 3.632] |
| 16 | sendmsg | 5 | 1.895 [1.781, 1.959] |
| 16 | uring_copy | 5 | 1.830 [1.731, 1.851] |
| 16 | send_zc | 5 | 2.026 [1.860, 2.129] |
| 48 | sendmsg | 5 | 1.817 [1.778, 1.933] |
| 48 | uring_copy | 5 | 1.751 [1.728, 1.879] |
| 48 | send_zc | 5 | 1.844 [1.712, 1.914] |

Q1, SEND_ZC against each copying path at each cap:

- cap 1: send_zc 3.167 [2.541, 3.632] against sendmsg 2.888 [2.854, 2.950] CPU-s/GiB: not resolved (ranges overlap).
- cap 1: send_zc 3.167 [2.541, 3.632] against uring_copy 2.450 [2.385, 2.546] CPU-s/GiB: not resolved (ranges overlap).
- cap 16: send_zc 2.026 [1.860, 2.129] against sendmsg 1.895 [1.781, 1.959] CPU-s/GiB: not resolved (ranges overlap).
- cap 16: send_zc 2.026 [1.860, 2.129] against uring_copy 1.830 [1.731, 1.851] CPU-s/GiB: resolved, uring_copy is lower (ranges do not overlap).
- cap 48: send_zc 1.844 [1.712, 1.914] against sendmsg 1.817 [1.778, 1.933] CPU-s/GiB: not resolved (ranges overlap).
- cap 48: send_zc 1.844 [1.712, 1.914] against uring_copy 1.751 [1.728, 1.879] CPU-s/GiB: not resolved (ranges overlap).

The two copying paths against each other:

- cap 1: uring_copy 2.450 [2.385, 2.546] against sendmsg 2.888 [2.854, 2.950] CPU-s/GiB: resolved, uring_copy is lower (ranges do not overlap).
- cap 16: uring_copy 1.830 [1.731, 1.851] against sendmsg 1.895 [1.781, 1.959] CPU-s/GiB: not resolved (ranges overlap).
- cap 48: uring_copy 1.751 [1.728, 1.879] against sendmsg 1.817 [1.778, 1.933] CPU-s/GiB: not resolved (ranges overlap).

SEND_ZC notifications over all valid matrix runs: 36466251, reported as copied: 0.

## Table 1: what was sent (slot policy mru)

| Batch cap | API | Goodput, Gbit/s | Bytes per submission p10 / p50 / p90 | SEND_ZC sends reported as copied | Receiver-host CPU-s/GiB | Sender process CPU-s/GiB | Sender process, CPU-s per s of run | Receiver process, CPU-s per s of run | Pool waits per GiB |
|---|---|---|---|---|---|---|---|---|---|
| 1 | sendmsg | 3.04 [3.02, 3.14] | 1344 / 1344 / 1344 |  | 2.513 [2.426, 2.599] | 2.824 [2.725, 2.841] | 1.00 [1.00, 1.00] | 0.87 [0.84, 0.90] | 0 [0, 0] |
| 1 | uring_copy | 3.65 [3.43, 3.71] | 1344 / 1344 / 1344 |  | 2.525 [2.395, 2.729] | 2.348 [2.309, 2.499] | 1.00 [0.99, 1.00] | 1.03 [0.95, 1.10] | 0 [0, 0] |
| 1 | send_zc | 2.88 [2.82, 3.41] | 1344 / 1344 / 1344 | 0 of 33192034 (0.00%) | 2.565 [2.466, 2.640] | 2.967 [2.510, 3.039] | 1.00 [1.00, 1.00] | 0.83 [0.81, 0.95] | 11 [3, 26] |
| 16 | sendmsg | 4.35 [4.32, 4.46] | 6736 / 21600 / 21600 |  | 2.536 [2.471, 2.610] | 1.754 [1.730, 1.811] | 0.89 [0.87, 0.94] | 1.23 [1.22, 1.24] | 0 [0, 0] |
| 16 | uring_copy | 4.42 [4.26, 4.46] | 8096 / 21600 / 21600 |  | 2.533 [2.449, 2.627] | 1.755 [1.716, 1.778] | 0.89 [0.87, 0.92] | 1.23 [1.23, 1.26] | 0 [0, 0] |
| 16 | send_zc | 4.16 [3.73, 4.49] | 6400 / 21600 / 21600 | 0 of 2340067 (0.00%) | 2.784 [2.481, 3.040] | 1.821 [1.810, 1.900] | 0.92 [0.80, 0.95] | 1.24 [1.19, 1.26] | 1173 [496, 2785] |
| 48 | sendmsg | 4.28 [3.90, 4.51] | 4384 / 43200 / 64800 |  | 2.689 [2.487, 2.725] | 1.734 [1.679, 1.770] | 0.87 [0.77, 0.91] | 1.24 [1.19, 1.26] | 0 [0, 0] |
| 48 | uring_copy | 4.37 [4.05, 4.45] | 3024 / 50272 / 64800 |  | 2.585 [2.478, 2.732] | 1.688 [1.673, 1.748] | 0.85 [0.82, 0.87] | 1.23 [1.20, 1.27] | 0 [0, 0] |
| 48 | send_zc | 4.23 [3.80, 4.57] | 336 / 64800 / 64800 | 0 of 934150 (0.00%) | 2.599 [2.397, 2.729] | 1.691 [1.643, 1.771] | 0.87 [0.77, 0.87] | 1.23 [1.19, 1.25] | 4086 [3814, 4750] |

## Table 2: buffer reuse at batch cap 16

| Row | Runs | Pool, peak in use | Reuse interval p50 / p90, batches | Packet build p50, ns/byte | Packet build p90, ns/byte | Sender-host CPU-s/GiB |
|---|---|---|---|---|---|---|
| copying send, most recent first | 5 | 8, 8 [8, 8] | 6 [5, 7] / 15 [9, 16] | 0.88 [0.88, 0.89] | 1.01 [1.00, 1.08] | 1.830 [1.731, 1.851] |
| copying send, round robin | 5 | 8, 8 [8, 8] | 8 [8, 8] / 8 [8, 8] | 0.93 [0.87, 0.96] | 1.20 [1.00, 1.39] | 1.859 [1.806, 1.876] |
| SEND_ZC, most recent first | 5 | 8, 8 [8, 8] | 8 [8, 8] / 12 [11, 12] | 0.94 [0.93, 0.99] | 1.22 [1.18, 1.52] | 2.026 [1.860, 2.129] |

Q2, the two conditions:

- Control, build time p50: round robin 0.93 [0.87, 0.96] against most recent first 0.88 [0.88, 0.89] ns/byte: not resolved (ranges overlap).
- Reuse interval p50: send_zc 8 [8, 8] against copying send (most recent first) 6 [5, 7] batches: resolved, copying send (most recent first) is lower (ranges do not overlap).
- Build time p50, SEND_ZC against copying send: send_zc 0.94 [0.93, 0.99] against copying send (most recent first) 0.88 [0.88, 0.89] ns/byte: resolved, copying send (most recent first) is lower (ranges do not overlap).
- Sender-host CPU, control: round robin 1.859 [1.806, 1.876] against most recent first 1.830 [1.731, 1.851] CPU-s/GiB: not resolved (ranges overlap).

## All groups: pool, reuse and build time

| API | Cap | Policy | Runs | Pool | Peak in use | Exhausted | Reuse p50 | Reuse p90 | Build p50, ns/byte | Build samples per run | Submissions per GiB |
|---|---|---|---|---|---|---|---|---|---|---|---|
| sendmsg | 1 | mru | 5 | 128 | 1 | 0 | 1 | 1 | 0.89 [0.88, 0.91] | 414559 | 829450 |
| uring_copy | 1 | mru | 5 | 128 | 128 | 0 | 127 | 237 | 0.85 [0.85, 0.87] | 414590 | 829492 |
| send_zc | 1 | mru | 5 | 128 | 128 | 492 | 126 | 199 | 0.90 [0.89, 0.90] | 414610 | 829667 |
| sendmsg | 16 | mru | 5 | 8 | 1 | 0 | 1 | 1 | 0.88 [0.87, 0.95] | 29326 | 58880 |
| uring_copy | 16 | mru | 5 | 8 | 8 | 0 | 6 | 15 | 0.88 [0.88, 0.89] | 28995 | 58286 |
| uring_copy | 16 | rr | 5 | 8 | 8 | 0 | 8 | 8 | 0.93 [0.87, 0.96] | 29148 | 58582 |
| send_zc | 16 | mru | 5 | 8 | 8 | 51757 | 8 | 12 | 0.94 [0.93, 0.99] | 29479 | 59179 |
| sendmsg | 48 | mru | 5 | 3 | 1 | 0 | 1 | 1 | 0.90 [0.90, 0.98] | 13007 | 26332 |
| uring_copy | 48 | mru | 5 | 3 | 3 | 0 | 1 | 4 | 0.90 [0.90, 0.90] | 12675 | 25656 |
| send_zc | 48 | mru | 5 | 3 | 3 | 170019 | 3 | 4 | 0.93 [0.92, 1.04] | 11617 | 23522 |

## Extra set (not part of the 50 runs)

Each extra group under the matrix group of the same API and cap (most recent first, embr's pool).

| API | Cap | Policy | Pool, slots | Set | Runs | Sender-host CPU-s/GiB | Peak in use | Pool waits per GiB | io_uring_enter per GiB | Reuse interval p50 | Build p50, ns/byte | Build p90, ns/byte | Goodput, Gbit/s |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| sendmsg | 16 | mru | 8 | matrix | 5 | 1.895 [1.781, 1.959] | 1 | 0 [0, 0] | 0 [0, 0] | 1 [1, 1] | 0.88 [0.87, 0.95] | 1.00 [0.99, 1.18] | 4.35 [4.32, 4.46] |
| sendmsg | 16 | rr | 8 | extra | 5 | 1.821 [1.784, 1.854] | 1 | 0 [0, 0] | 0 [0, 0] | 8 [8, 8] | 0.88 [0.88, 0.88] | 1.00 [1.00, 1.13] | 4.34 [3.75, 4.45] |
| sendmsg | 16 | rr | 64 | extra | 5 | 1.903 [1.889, 1.917] | 1 | 0 [0, 0] | 0 [0, 0] | 64 [64, 64] | 0.90 [0.88, 0.91] | 1.09 [1.01, 1.10] | 4.36 [4.02, 4.46] |
| uring_copy | 16 | mru | 8 | matrix | 5 | 1.830 [1.731, 1.851] | 8 | 0 [0, 0] | 14453 [13948, 15538] | 6 [5, 7] | 0.88 [0.88, 0.89] | 1.01 [1.00, 1.08] | 4.42 [4.26, 4.46] |
| uring_copy | 16 | mru | 32 | extra | 5 | 1.860 [1.819, 1.926] | 32 | 0 [0, 0] | 14792 [14182, 15528] | 5 [5, 5] | 0.88 [0.88, 0.93] | 1.02 [1.00, 1.44] | 4.38 [4.08, 4.44] |
| send_zc | 16 | mru | 8 | matrix | 5 | 2.026 [1.860, 2.129] | 8 | 1173 [496, 2785] | 22354 [19356, 24037] | 8 [8, 8] | 0.94 [0.93, 0.99] | 1.22 [1.18, 1.52] | 4.16 [3.73, 4.49] |
| send_zc | 16 | mru | 32 | extra | 5 | 1.910 [1.881, 1.992] | 32 | 0 [0, 1] | 15302 [11690, 15489] | 10 [10, 13] | 0.96 [0.95, 1.01] | 1.24 [1.22, 1.59] | 4.36 [4.13, 4.42] |
| send_zc | 16 | mru | 128 | extra | 5 | 1.923 [1.860, 2.018] | 66 | 0 [0, 0] | 11654 [7755, 15459] | 13 [10, 22] | 0.96 [0.95, 0.99] | 1.23 [1.19, 1.61] | 4.36 [4.00, 4.40] |
| sendmsg | 48 | mru | 3 | matrix | 5 | 1.817 [1.778, 1.933] | 1 | 0 [0, 0] | 0 [0, 0] | 1 [1, 1] | 0.90 [0.90, 0.98] | 1.15 [1.04, 1.36] | 4.28 [3.90, 4.51] |
| sendmsg | 48 | mru | 8 | extra | 5 | 1.785 [1.735, 1.823] | 1 | 0 [0, 0] | 0 [0, 0] | 1 [1, 1] | 0.90 [0.90, 1.00] | 1.22 [1.15, 1.42] | 4.43 [4.15, 4.50] |
| uring_copy | 48 | mru | 3 | matrix | 5 | 1.751 [1.728, 1.879] | 3 | 0 [0, 0] | 14349 [12649, 14958] | 1 [1, 1] | 0.90 [0.90, 0.90] | 1.13 [1.03, 1.18] | 4.37 [4.05, 4.45] |
| uring_copy | 48 | mru | 8 | extra | 5 | 1.761 [1.705, 1.849] | 8 | 0 [0, 0] | 12283 [11132, 15077] | 2 [1, 3] | 0.89 [0.89, 0.90] | 1.09 [1.03, 1.26] | 4.45 [4.09, 4.52] |
| send_zc | 48 | mru | 3 | matrix | 5 | 1.844 [1.712, 1.914] | 3 | 4086 [3814, 4750] | 20130 [16621, 22387] | 3 [3, 3] | 0.93 [0.92, 1.04] | 1.16 [1.11, 1.82] | 4.23 [3.80, 4.57] |
| send_zc | 48 | mru | 8 | extra | 5 | 1.780 [1.711, 1.825] | 8 | 16 [11, 182] | 11096 [10945, 13283] | 6 [5, 6] | 0.94 [0.93, 1.06] | 1.29 [1.20, 1.56] | 4.46 [4.28, 4.53] |
| send_zc | 48 | mru | 32 | extra | 5 | 1.815 [1.728, 1.883] | 32 | 0 [0, 47] | 12754 [10895, 14899] | 5 [4, 6] | 0.99 [0.93, 1.04] | 1.37 [1.23, 1.49] | 4.43 [3.89, 4.49] |

- sendmsg, cap 16, rr, 8 slots, sender-host CPU: extra 1.821 [1.784, 1.854] against matrix 1.895 [1.781, 1.959] CPU-s/GiB: not resolved (ranges overlap).
- sendmsg, cap 16, rr, 8 slots, build time p50: extra 0.88 [0.88, 0.88] against matrix 0.88 [0.87, 0.95] ns/byte: not resolved (ranges overlap).
- sendmsg, cap 16, rr, 64 slots, sender-host CPU: extra 1.903 [1.889, 1.917] against matrix 1.895 [1.781, 1.959] CPU-s/GiB: not resolved (ranges overlap).
- sendmsg, cap 16, rr, 64 slots, build time p50: extra 0.90 [0.88, 0.91] against matrix 0.88 [0.87, 0.95] ns/byte: not resolved (ranges overlap).
- uring_copy, cap 16, mru, 32 slots, sender-host CPU: extra 1.860 [1.819, 1.926] against matrix 1.830 [1.731, 1.851] CPU-s/GiB: not resolved (ranges overlap).
- uring_copy, cap 16, mru, 32 slots, build time p50: extra 0.88 [0.88, 0.93] against matrix 0.88 [0.88, 0.89] ns/byte: not resolved (ranges overlap).
- send_zc, cap 16, mru, 32 slots, sender-host CPU: extra 1.910 [1.881, 1.992] against matrix 2.026 [1.860, 2.129] CPU-s/GiB: not resolved (ranges overlap).
- send_zc, cap 16, mru, 32 slots, build time p50: extra 0.96 [0.95, 1.01] against matrix 0.94 [0.93, 0.99] ns/byte: not resolved (ranges overlap).
- send_zc, cap 16, mru, 128 slots, sender-host CPU: extra 1.923 [1.860, 2.018] against matrix 2.026 [1.860, 2.129] CPU-s/GiB: not resolved (ranges overlap).
- send_zc, cap 16, mru, 128 slots, build time p50: extra 0.96 [0.95, 0.99] against matrix 0.94 [0.93, 0.99] ns/byte: not resolved (ranges overlap).
- sendmsg, cap 48, mru, 8 slots, sender-host CPU: extra 1.785 [1.735, 1.823] against matrix 1.817 [1.778, 1.933] CPU-s/GiB: not resolved (ranges overlap).
- sendmsg, cap 48, mru, 8 slots, build time p50: extra 0.90 [0.90, 1.00] against matrix 0.90 [0.90, 0.98] ns/byte: not resolved (ranges overlap).
- uring_copy, cap 48, mru, 8 slots, sender-host CPU: extra 1.761 [1.705, 1.849] against matrix 1.751 [1.728, 1.879] CPU-s/GiB: not resolved (ranges overlap).
- uring_copy, cap 48, mru, 8 slots, build time p50: extra 0.89 [0.89, 0.90] against matrix 0.90 [0.90, 0.90] ns/byte: not resolved (ranges overlap).
- send_zc, cap 48, mru, 8 slots, sender-host CPU: extra 1.780 [1.711, 1.825] against matrix 1.844 [1.712, 1.914] CPU-s/GiB: not resolved (ranges overlap).
- send_zc, cap 48, mru, 8 slots, build time p50: extra 0.94 [0.93, 1.06] against matrix 0.93 [0.92, 1.04] ns/byte: not resolved (ranges overlap).
- send_zc, cap 48, mru, 32 slots, sender-host CPU: extra 1.815 [1.728, 1.883] against matrix 1.844 [1.712, 1.914] CPU-s/GiB: not resolved (ranges overlap).
- send_zc, cap 48, mru, 32 slots, build time p50: extra 0.99 [0.93, 1.04] against matrix 0.93 [0.92, 1.04] ns/byte: not resolved (ranges overlap).

## Checks

- Idle sender host, 5 windows of 2 s: 0.0050 [0.0000, 0.0050] busy CPU-s per second.
- Run length: 15.1 s to 24.4 s, median 16.2 s.
- Runs not valid: 0.
- Runs with an environment flag: 0.
- Send errors over all runs: 0. Steal time on the sender: 0.06 s.
- Pool exhaustion events over all runs: 222268.
- Interrupt and softirq time on the sender host per run: 0.34 s to 4.72 s, median 0.77 s.
- Runs with qdisc drops or an ENA allowance event: 0.
- Runs in which the NIC counted fewer bytes than the sender had accepted: 0.
