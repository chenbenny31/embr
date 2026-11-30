# Revision record: SEND_ZC in embr's QUIC send path (handout v2), 2026-11-29

What was changed, decided and found, in order, for review after the run. Nothing here is committed.

On 2026-11-29 Benny wrote: "just start, auto finish the whole measurement or expr, full access to local
and aws (but don't spend too much like 100$), remember to release resource after, save all revision for
me after it finish", and later "don't stop expr, keep pushing but you can take it and design additional
exprs along the orig. plan". So the gates were not stopped at; each gate's summary is below instead.

## Gate 0: what the code does (read before any change)

1. **Where the AEAD writes.** Into the buffer embr passes. `write_stream()` calls
   `ngtcp2_conn_writev_stream(..., begin_packet(), QUIC_MAX_PKTLEN, ...)`, and `begin_packet()` returns
   the reserved pool slot (or the batch buffer in `sendmsg` mode). ngtcp2 builds the packet in that
   destination (`ngtcp2_ppe_init(&ppe, dest, destlen, ...)`) and encrypts it in place
   (`ngtcp2_ppe_final`: `cc->encrypt(payload, ..., payload, payloadlen, ...)`). wolfSSL's
   `wolfSSL_quic_aead_encrypt(dest, ctx, plain, ...)` passes `dest` to `EVP_CipherUpdate`; the build
   uses `--enable-aesgcm-stream`, without which wolfSSL would copy the plaintext first. There is no
   scratch buffer, so the slot that is chosen is where the next batch is written, and Q2 can be asked as
   designed. Read in the local ngtcp2 clone (v1.22.0; the installed library is 1.26.0); the same line
   of the v1.26.0 source each AWS host built is recorded in `env.txt`.
2. **Pool.** `ZcEgress` owns one slab of slots x slot size. With GSO a slot holds one batch
   (cap x 1350 bytes) and there are ceil(128 / cap) slots: 128, 8 and 3 at caps 1, 16 and 48
   (`EMBR_QUIC_ZC_SLOTS` overrides). Free slots were a stack: the slot released last is taken first.
   A slot is released by its `Buffer` owner on the NOTIF completion, or on the send completion when
   no NOTIF follows. `reserve()` waits for a completion when no slot is free.
3. **GSO and batch size.** Yes, by the socket option `UDP_SEGMENT`. `send_packet()` adds each packet
   ngtcp2 wrote to the open batch; the batch is sent when it reaches the cap, when a packet is shorter
   than the batch's first, or when the write loop ends (ngtcp2 has nothing more to write under its
   congestion window or flow control, or the chunk is done). embr has no pacer. The cap is
   `EMBR_QUIC_GSO_SEGS` (1 to 48); 48 x 1350 = 64,800 bytes fits the 65,507-byte datagram limit.
4. **Send paths before this work.** `sendmsg` (one batch buffer, no pool); `SEND_ZC` from the
   registered slab (`io_uring_prep_send_zc_fixed`); unregistered `SEND_ZC` exists in `ZcEgress` but
   `QuicTransport` refuses it; no `SENDMSG` opcodes. With nothing set, each send goes by `SEND_ZC`
   unless it is under 1200 bytes or the kernel copied every one of the first three sends.
5. **Notifications.** `ZcEgress::reap()` counts each NOTIF, checks `IORING_NOTIF_USAGE_ZC_COPIED`
   (asked for with `IORING_SEND_ZC_REPORT_USAGE`) and releases the slot. The count is in the stats
   line and is what the default mode uses to leave `SEND_ZC`.
6. **The registered-buffers warning.** Printed by `IoUringCtx` (`src/util/io_uring_ctx.cpp`), the
   experimental `UdpTransport`, which the CLI and this experiment do not use. Each of its three tests
   makes two contexts, each registering 2 x 1 MiB + 32 x 65,000 bytes; the second registration exceeds
   the user's 8,192 KiB memlock limit and falls back (probe: one warning per test, three tests). The
   QUIC path has its own fallback, to `sendmsg`, without a message; the runner rejects such a run by
   the path named in the sender's stats line.
7. **Missing for sections 5 and 6:** a copying io_uring send; `sendmsg` from the pool; the slot
   order; the counters. Added in Gate 1.

## Gate 1: knobs and counters

Source: `src/transport/quic_egress.{hpp,cpp}`, `quic_transport.{hpp,cpp}`; tests in
`tests/test_egress.cpp`, `tests/test_quic.cpp`. The diff against `509fa7e` is `harness/src.patch` and
`harness/tests.patch`. A run with nothing set behaves as before.

| Knob | How | Values |
|---|---|---|
| Send API | `EMBR_QUIC_EGRESS` | `pool-sendmsg` (new), `uring-copy` (new), `zc` |
| Batch cap | `EMBR_QUIC_GSO_SEGS` (existed) | 1, 16, 48 |
| Free-slot selection | `EMBR_QUIC_SLOT_ORDER` (new) | unset = most recently released first; `rr` = free the longest |
| Pool size, extra set only | `EMBR_QUIC_ZC_SLOTS` (existed) | 8, 64 |

- All three APIs take slots from the same `ZcEgress` pool. `pool-sendmsg` builds the batch in a slot,
  calls `sendmsg` and frees the slot at once; it has no ring. The two io_uring paths share the ring
  (same queue depth) and the registered slab; `uring-copy` prepares a plain `IORING_OP_SEND`.
- The free slots are a ring buffer; both orders are O(1).
- Counters, printed with `EMBR_QUIC_STATS=1` after the ring is drained: sends the kernel accepted and
  their bytes, requests that named the registered slab, NOTIFs promised, slots still in flight, pool
  size, queue depth, peak slots in use, `io_uring_enter` calls, failed sends by errno; histograms of
  bytes per submission (16-byte buckets), reuse interval (batches since the slot's last use) and
  packet-build time (ns per byte x 100, one batch in 16, timed around `ngtcp2_conn_writev_stream` for
  the batch's packets in `write_stream()`).
- Not added: a separate timer on the encrypt callback. It has no user pointer, so it would need a
  thread-local hook in both connection factories; and the first write into a slot is ngtcp2's copy of
  the payload, before the AEAD, so a cold slot is paid for inside the build timer either way.

Checks, on a scratch Release build of the same source: 126 tests pass (122 before the pool work; the
repo's Debug build passes the same 126). The loopback smoke test ran every knob combination once
(3 APIs x 3 caps x 2 slot orders): 18 of 18 valid, every counter printed. A loopback rehearsal of the
whole runner (pre-flight, one round, one extra round) passed. Loopback numbers are functional checks
and are not used. The load gate results are in the Gate 2 section, where the launch decision was made.

## Where this differs from handout v2

1. No stop at the gates (Benny's instruction above).
2. The `sendmsg` of the matrix is the new `pool-sendmsg`, not embr's existing `sendmsg` mode, because
   the handout asks for all three APIs to draw from the same pool.
3. A submission is one send request: one `sendmsg` call or one SQE. `submit_calls` counts the
   `io_uring_enter` calls, which carry several requests.
4. Percentiles come from histograms: bytes per submission are the floor of a 16-byte bucket; reuse
   intervals above 1024 share one bucket; build time is in steps of 0.01 ns/byte and capped at 10.
5. The pool is embr's own for each cap (128, 8, 3 slots) and is recorded per run. The cap therefore
   changes the bytes per submission and the number of slots together; see the extra set.
6. The CSV has the handout's columns first and further columns after them. Pre-flight runs, the extra
   set and the idle baselines are in files of their own, so `runs.csv` holds the matrix only.
7. The file size is chosen after the pre-flight so that the fastest path runs at least 15 s, 8 GiB at
   most (tmpfs on a 21 GiB host).
8. The encrypt callback is not timed separately (reason above).

## Additional experiments (extra set, after the 50 runs, in `extra.csv`)

Five rounds of five runs, shuffled within a round, the same file as the matrix:

- cap 48 with 8 slots on all three APIs: the larger cap without the smaller pool, to separate the two
  things that change between caps 16 and 48 (suggested in the note Benny forwarded during the run).
- `sendmsg`, cap 16, round robin over 8 slots and over 64 slots. `sendmsg` frees its slot when the
  call returns, so most recent first reuses one 21.6 kB slot and round robin walks the whole pool
  (173 kB and 1.38 MB): the reuse order alone, at three distances. On the ring a burst takes several
  slots before any is released, so the handout's control (copying io_uring send) may walk the pool
  under both orders; the reuse-interval histogram shows whether it does.

## Gate 2: the runs

**Before launch.** Load gate (12 rounds x 8 concurrent runs of the QUIC and egress suites) on the scratch
Release build: 96 of 96 with nothing set, with `EMBR_QUIC_EGRESS=uring-copy`, with `=pool-sendmsg`, with
`=uring-copy EMBR_QUIC_SLOT_ORDER=rr EMBR_QUIC_STATS=1`, and with `=sendmsg`. The first three modes ran
mostly on the build before the send-size histogram went from 64-byte to 16-byte buckets; the last two and
the QUIC and egress suites (31 tests) ran on the final source.

**Hosts.** Two c5n.2xlarge, us-east-1a, one cluster placement group, Amazon Linux 2023, kernel
6.18.62-127.181.amzn2023, launched 2026-11-29 20:47 UTC with a 180-minute self-termination timer. The
read-only check before launch: the vCPU quota covers the 16 needed, launch dry-run allowed, price not
readable with the credential used ($0.432 per host-hour by third-party listings, so about $2.60 if both
ran the full 180 minutes). The working tree went to both hosts as one archive with a checksum (`harness/deploy.txt`);
each host built it with `BUILD_EMBR=1 bash install.sh`.

**A fault in the runner, found on the hosts and fixed.** The first start (20:53 UTC) took four minutes
per transfer: the sender-side watchdog (`sleep` for the run's time limit) kept the ssh session's output
open after the push had exited, so the receiver waited for the limit each time. Loopback had not shown
it because no ssh is involved there. The watchdog now closes its output and its `sleep` is killed with
it. The run was stopped after two pre-flight transfers, the fixed `bench/zc_inpath.sh` was copied to
both hosts (the binaries were not rebuilt: same build id), and the run was started again at 21:05 UTC.
The two transfers of the first start are kept in `attempt1/`; they were measured correctly (the window
ends at the push's exit, before the wait) and are not used.

**Pre-flight (21:05 UTC), 1 GiB file.** `SEND_ZC`: the kernel reported 0 copied of 826,782 sends at cap
1, 0 of 54,552 at cap 16 and 0 of 25,139 at cap 48. Submissions grow with the cap: median 1,344, 21,600
and 64,448 bytes. All eight pre-flight transfers ran on the path asked for. The file for the matrix was
set to 8 GiB (the fastest pre-flight path, 4.59 Gbit/s, then runs about 15 s).

**A second fault in the runner.** The second start (21:05 UTC) passed the pre-flight and then ran one
transfer per round instead of ten: `ssh` inside the round's loop read the rest of the run list from the
loop's input. Again invisible on loopback. `ssh -n` now, and the pull takes no input either. The fixed
script was copied to both hosts and the run started a third time at 21:13 UTC with the same seed. The
ten transfers of the second start (five of the matrix, five of the extra set, all valid) are kept in
`attempt2/` and are not used: they are not the shuffled rounds the design asks for.

**The 50 runs (third start, 21:13 to 21:30 UTC) and the first extra set (21:30 to 21:37 UTC).**
50 of 50 matrix runs and 25 of 25 extra runs valid; no repeat was needed. `runs.csv`, `extra.csv`,
`preflight.csv`, `idle.csv`, `env.txt`, `hist/`, `logs/`, and `summary.md` and the figure made from the
CSV by `scripts/plot_zc_inpath.py`.

### Half-page summary of the data

- **Zero-copy was real.** 0 of 36,466,251 `SEND_ZC` sends were reported as copied.
- **Q1: no.** `SEND_ZC` did not lower sender-host CPU per GiB at any cap. Medians in CPU-s/GiB, `sendmsg`
  / copying `SEND` / `SEND_ZC`: cap 1: 2.888 / 2.450 / 3.167; cap 16: 1.895 / 1.830 / 2.026; cap 48:
  1.817 / 1.751 / 1.844. By the no-overlap rule two differences are resolved: at cap 16 `SEND_ZC` is
  above the copying `SEND`, and at cap 1 the copying `SEND` is below `sendmsg`.
- **Q2: not shown.** `SEND_ZC` does reuse slots at a longer interval (p50 8 against 6 batches at cap 16)
  and its build time is higher (0.94 against 0.88 ns/byte, resolved), but the handout's control did not
  resolve a build-time difference (0.93 [0.87, 0.96] against 0.88 [0.88, 0.89]).
- **Surprising: the control hardly changes the reuse interval.** The copying io_uring send already has
  all 8 slots in use at its peak, so most recent first and round robin give p50 6 and 8. The extra
  `sendmsg` control separates them cleanly (intervals 1, 8, 64) and build time still does not resolve:
  0.88 [0.87, 0.95], 0.88 [0.88, 0.88], 0.90 [0.88, 0.91] ns/byte.
- **Surprising: the `SEND_ZC` sender waits for slots.** Median waits per GiB: 11 at cap 1, 1,173 at
  cap 16, 4,086 at cap 48 (3 slots); the copying paths never wait. With 8 slots at cap 48 the waits
  fall to 16 per GiB and `io_uring_enter` calls from 20,130 to 11,096 per GiB, but the CPU difference
  (1.844 against 1.780 CPU-s/GiB) is not resolved.
- **Who limits goodput.** At cap 1 the sender (its process uses 1.00 CPU-s per second). At caps 16 and
  48 not the sender (0.85 to 0.92); goodput is 4.2 to 4.4 Gbit/s whatever the API and the receiver
  process uses 1.23 to 1.24 CPU-s per second.
- **Spread.** The host metric moves with where softirq work lands: interrupt time per run 0.34 to 4.72
  CPU-s. The widest group is `SEND_ZC` at cap 1 (2.541 to 3.632 CPU-s/GiB).
- **Broken along the way:** the two runner faults above. Nothing in embr itself failed: no send error,
  no qdisc drop, no ENA allowance event, no run on the wrong path.

**Second extra set (21:42 to 21:49 UTC), `extra2.csv` and `extra2/`.** Added after reading the 50 runs,
because the `SEND_ZC` sender was waiting for slots: `SEND_ZC` at cap 16 with 32 and with 128 slots, the
copying `SEND` at cap 16 with 32 slots, `SEND_ZC` at cap 48 with 32 slots; five rounds, 20 of 20 valid
(`harness/extra2.sh`). With 32 slots at cap 16 the waits are gone (median 0 per GiB, from 1,173) and
`io_uring_enter` calls fall from 22,354 to 15,302 per GiB; sender-host CPU is 1.910 [1.881, 1.992]
against 2.026 [1.860, 2.129] with 8 slots, not resolved, and against the copying `SEND` on 32 slots
(1.860 [1.819, 1.926]) not resolved either. `SEND_ZC`'s build time stays higher with the larger pools
(0.96 [0.95, 1.01] ns/byte with 32 slots against 0.88 [0.88, 0.93] for the copying `SEND` on 32 slots).
None of the 18 extra-set comparisons with its matrix group is resolved.

**One caution about the build timer, found while reading the data.** It is wall-clock time around the
ngtcp2 write call, so interrupt and softirq work that lands on the sender's CPU during a timed batch is
inside it. The NIC's interrupts were not steered away from that CPU (tuning was out of scope). The
report says so where it gives `SEND_ZC`'s higher build time.

**Teardown (21:51 UTC), verified.** Both instances terminated; this run's security group, key pair and
placement group deleted; a read-only sweep of every enabled region found no instance that is not
terminated, and us-east-1 has no volume, no placement group and no security group of this run left.
Resources in the account that are older than this run were left alone. The hosts ran 64 minutes: about $0.92 at $0.432 per host-hour, plus a few
cents of storage.

## Gate 3: the report

`docs/zc-inpath.md` (and a rendering, `docs/zc-inpath.pdf`: two pages at 10 pt on letter paper with the
figure at 44% width; at 10.5 pt it runs a few lines onto a third). All 29 "median [min, max]" values and
the counts in it were checked by script against `summary.md`. Related work and Next question are left
as `TODO(Benny)`.

## Files

| Path | What |
|---|---|
| `src/transport/quic_egress.{hpp,cpp}`, `quic_transport.{hpp,cpp}` | the knobs and counters (uncommitted) |
| `tests/test_egress.cpp`, `tests/test_quic.cpp` | four new tests and added assertions (126 tests pass) |
| `bench/zc_inpath.sh` | the runner: pre-flight, matrix, extra set; one CSV row per transfer |
| `scripts/plot_zc_inpath.py` | `summary.md` and Figure 1 from the CSVs |
| `docs/zc-inpath.md`, `docs/zc-inpath.pdf` | the report |
| `docs/tasks/zc-inpath-handout-v2.md`, `docs/tasks/zc-crossover-handout.md` | the two handouts as given |
| `results/2026-11-29/runs.csv`, `extra.csv`, `extra2.csv`, `preflight.csv`, `idle.csv` | the data |
| `results/2026-11-29/env.txt`, `status.txt`, `runner.log`, `hist/`, `logs/` | both hosts, the run's log, per-run histograms and raw logs |
| `results/2026-11-29/summary.md`, `zc_inpath_fig1.png`, `.svg` | made by the plotting script |
| `results/2026-11-29/harness/` | `src.patch`, `tests.patch`, the AWS script as run, `deploy.txt`, `extra2.sh` |
| `results/2026-11-29/attempt1/`, `attempt2/` | the two starts cut short by runner faults; not used |
| `results/2026-11-29/superseded-v1/` | the runner, plot script and patches built for handout v1 and its review |

## Left for Benny

- Read the diff and commit; nothing is committed or pushed.
- Related work and Next question in the report.
- `docs/` is untracked in this repo, so the report and the handouts are not in git until they are added.
- `README.md` and `bench/bench.md` do not mention the new modes (`pool-sendmsg`, `uring-copy`,
  `EMBR_QUIC_SLOT_ORDER`) or `bench/zc_inpath.sh`.
