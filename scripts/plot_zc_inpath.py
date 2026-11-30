#!/usr/bin/env python3
"""plot_zc_inpath.py — Figure 1 and the tables of docs/zc-inpath.md, from one runs.csv.

    python3 scripts/plot_zc_inpath.py results/<date>/runs.csv [--out DIR] [--no-figure] [--note TEXT]

Writes summary.md (every number the report quotes) and zc_inpath_fig1.png / .svg next to the CSV.
Only valid rows are used, one per round, API, batch cap and slot policy (the last valid attempt).
A difference between two groups counts as resolved only if their min-to-max ranges do not overlap.
The tables need only the standard library; the figure needs matplotlib (pip install matplotlib).
"""
import argparse
import csv
import os
import statistics
import sys

APIS = ["sendmsg", "uring_copy", "send_zc"]
LABEL = {"sendmsg": "sendmsg", "uring_copy": "io_uring SEND (copy)", "send_zc": "io_uring SEND_ZC, registered"}
COLOR = {"sendmsg": "#257de0", "uring_copy": "#f47230", "send_zc": "#00b894"}  # fixed by API; validated as a set of three
INK, MUTED, GRID, SURFACE = "#191919", "#666666", "#e6e6e6", "#ffffff"


def num(row, key):
    try:
        return float(row[key])
    except (KeyError, ValueError):
        return None


def chosen(rows):
    """{(api, cap, policy): [row per round]}, the last valid attempt of each round."""
    best = {}
    for r in rows:
        if r["valid"] != "1":
            continue
        key = (r["api"], int(r["batch_cap"]), r["slot_policy"], int(r["round"]))
        if key not in best or int(r["attempt"]) > int(best[key]["attempt"]):
            best[key] = r
    groups = {}
    for (api, cap, policy, _), r in sorted(best.items()):
        groups.setdefault((api, cap, policy), []).append(r)
    return groups


def col(rs, key):
    return [v for v in (num(r, key) for r in rs) if v is not None]


def med(xs):
    return statistics.median(xs) if xs else None


def cores(rs, user, system, wall):
    """CPU-seconds of a process per second of the run, one value per run."""
    out = []
    for r in rs:
        u, s, w = num(r, user), num(r, system), num(r, wall)
        if None not in (u, s, w) and w > 0:
            out.append((u + s) / w)
    return out


def rng(xs, digits=3):
    return "n/a" if not xs else f"{med(xs):.{digits}f} [{min(xs):.{digits}f}, {max(xs):.{digits}f}]"


def compare(name_a, a, name_b, b, unit, digits=3):
    """One sentence: resolved (ranges apart) or not."""
    if not a or not b:
        return f"{name_a} against {name_b}: no data for one side."
    apart = max(a) < min(b) or max(b) < min(a)
    lower = name_a if med(a) < med(b) else name_b
    text = f"{name_a} {rng(a, digits)} against {name_b} {rng(b, digits)} {unit}: "
    return text + (f"resolved, {lower} is lower (ranges do not overlap)." if apart else "not resolved (ranges overlap).")


def summary(rows, path, idle_path, extra=None):
    g = chosen(rows)
    caps = sorted({k[1] for k in g})
    apis = [a for a in APIS if any(k[0] == a for k in g)]
    out = ["# SEND_ZC in embr's QUIC send path: tables from the runs", "",
           f"Source: `{os.path.basename(path)}`, {len(rows)} rows, {sum(r['valid'] == '1' for r in rows)} valid. "
           f"Medians are over rounds; [min, max] is the range over rounds.", ""]

    out += ["## Figure 1 data: sender-host CPU-seconds per delivered GiB (slot policy mru)", "",
            "| Batch cap | API | Runs | Median [min, max] |", "|---|---|---|---|"]
    for cap in caps:
        for api in apis:
            xs = col(g.get((api, cap, "mru"), []), "sender_cpu_s_per_gib")
            out.append(f"| {cap} | {api} | {len(xs)} | {rng(xs)} |")
    out += ["", "Q1, SEND_ZC against each copying path at each cap:", ""]
    for cap in caps:
        zc = col(g.get(("send_zc", cap, "mru"), []), "sender_cpu_s_per_gib")
        for other in ("sendmsg", "uring_copy"):
            if other in apis:
                out.append(f"- cap {cap}: " + compare("send_zc", zc, other, col(g.get((other, cap, "mru"), []), "sender_cpu_s_per_gib"), "CPU-s/GiB"))

    out += ["", "The two copying paths against each other:", ""]
    for cap in caps:
        if "sendmsg" in apis and "uring_copy" in apis:
            out.append(f"- cap {cap}: " + compare("uring_copy", col(g.get(("uring_copy", cap, "mru"), []), "sender_cpu_s_per_gib"),
                                                  "sendmsg", col(g.get(("sendmsg", cap, "mru"), []), "sender_cpu_s_per_gib"), "CPU-s/GiB"))
    zc_rows = [r for r in rows if r["valid"] == "1" and r["api"] == "send_zc"]
    out += ["", f"SEND_ZC notifications over all valid matrix runs: {sum(col(zc_rows, 'zc_notifs')):.0f}, reported as copied: {sum(col(zc_rows, 'zc_copied')):.0f}."]
    out += ["", "## Table 1: what was sent (slot policy mru)", "",
            "| Batch cap | API | Goodput, Gbit/s | Bytes per submission p10 / p50 / p90 | SEND_ZC sends reported as copied | "
            "Receiver-host CPU-s/GiB | Sender process CPU-s/GiB | Sender process, CPU-s per s of run | Receiver process, CPU-s per s of run | Pool waits per GiB |",
            "|---|---|---|---|---|---|---|---|---|---|"]
    for cap in caps:
        for api in apis:
            rs = g.get((api, cap, "mru"), [])
            if not rs:
                out.append(f"| {cap} | {api} | no valid run | | | | | | | |")
                continue
            notifs, copied = sum(col(rs, "zc_notifs")), sum(col(rs, "zc_copied"))
            share = "" if api != "send_zc" else ("unknown" if notifs == 0 else f"{copied:.0f} of {notifs:.0f} ({100 * copied / notifs:.2f}%)")
            out.append(f"| {cap} | {api} | {rng(col(rs, 'goodput_gbps'), 2)} | "
                       f"{med(col(rs, 'bytes_per_submit_p10')):.0f} / {med(col(rs, 'bytes_per_submit_p50')):.0f} / {med(col(rs, 'bytes_per_submit_p90')):.0f} | "
                       f"{share} | {rng(col(rs, 'receiver_cpu_s_per_gib'))} | {rng(col(rs, 'sender_proc_cpu_s_per_gib'))} | "
                       f"{rng(cores(rs, 'sender_proc_user_s', 'sender_proc_sys_s', 'sender_window_s'), 2)} | "
                       f"{rng(cores(rs, 'receiver_proc_user_s', 'receiver_proc_sys_s', 'wall_s'), 2)} | "
                       f"{rng([num(r, 'pool_exhausted') / (num(r, 'bytes_delivered') / 2**30) for r in rs], 0)} |")

    rows2 = [("uring_copy", "mru", "copying send, most recent first"), ("uring_copy", "rr", "copying send, round robin"),
             ("send_zc", "mru", "SEND_ZC, most recent first")]
    out += ["", "## Table 2: buffer reuse at batch cap 16", "",
            "| Row | Runs | Pool, peak in use | Reuse interval p50 / p90, batches | Packet build p50, ns/byte | Packet build p90, ns/byte | Sender-host CPU-s/GiB |",
            "|---|---|---|---|---|---|---|"]
    for api, policy, name in rows2:
        rs = g.get((api, 16, policy), [])
        if not rs:
            out.append(f"| {name} | 0 | | | | | |")
            continue
        out.append(f"| {name} | {len(rs)} | {med(col(rs, 'pool_capacity')):.0f}, {rng(col(rs, 'pool_peak_in_use'), 0)} | "
                   f"{rng(col(rs, 'reuse_interval_p50'), 0)} / {rng(col(rs, 'reuse_interval_p90'), 0)} | "
                   f"{rng(col(rs, 'build_ns_per_byte_p50'), 2)} | {rng(col(rs, 'build_ns_per_byte_p90'), 2)} | {rng(col(rs, 'sender_cpu_s_per_gib'))} |")
    mru, rr, zc = (g.get((a, 16, p), []) for a, p, _ in rows2)
    out += ["", "Q2, the two conditions:", "",
            "- Control, build time p50: " + compare("round robin", col(rr, "build_ns_per_byte_p50"), "most recent first", col(mru, "build_ns_per_byte_p50"), "ns/byte", 2),
            "- Reuse interval p50: " + compare("send_zc", col(zc, "reuse_interval_p50"), "copying send (most recent first)", col(mru, "reuse_interval_p50"), "batches", 0),
            "- Build time p50, SEND_ZC against copying send: " + compare("send_zc", col(zc, "build_ns_per_byte_p50"), "copying send (most recent first)", col(mru, "build_ns_per_byte_p50"), "ns/byte", 2),
            "- Sender-host CPU, control: " + compare("round robin", col(rr, "sender_cpu_s_per_gib"), "most recent first", col(mru, "sender_cpu_s_per_gib"), "CPU-s/GiB")]

    out += ["", "## All groups: pool, reuse and build time", "",
            "| API | Cap | Policy | Runs | Pool | Peak in use | Exhausted | Reuse p50 | Reuse p90 | Build p50, ns/byte | Build samples per run | Submissions per GiB |",
            "|---|---|---|---|---|---|---|---|---|---|---|---|"]
    for (api, cap, policy), rs in sorted(g.items(), key=lambda kv: (kv[0][1], APIS.index(kv[0][0]), kv[0][2])):
        per_gib = [num(r, "submissions") / (num(r, "bytes_delivered") / 2**30) for r in rs if num(r, "bytes_delivered")]
        out.append(f"| {api} | {cap} | {policy} | {len(rs)} | {med(col(rs, 'pool_capacity')):.0f} | {med(col(rs, 'pool_peak_in_use')):.0f} | "
                   f"{sum(col(rs, 'pool_exhausted')):.0f} | {med(col(rs, 'reuse_interval_p50')):.0f} | {med(col(rs, 'reuse_interval_p90')):.0f} | "
                   f"{rng(col(rs, 'build_ns_per_byte_p50'), 2)} | {med(col(rs, 'build_samples')):.0f} | {med(per_gib):.0f} |")

    if extra:
        ge = {}
        for r in extra:  # an extra group is also told apart by its pool
            if r["valid"] == "1":
                ge.setdefault((r["api"], int(r["batch_cap"]), r["slot_policy"], int(float(r["pool_capacity"]))), []).append(r)
        out += ["", "## Extra set (not part of the 50 runs)", "",
                "Each extra group under the matrix group of the same API and cap (most recent first, embr's pool).", "",
                "| API | Cap | Policy | Pool, slots | Set | Runs | Sender-host CPU-s/GiB | Peak in use | Pool waits per GiB | io_uring_enter per GiB | Reuse interval p50 | Build p50, ns/byte | Build p90, ns/byte | Goodput, Gbit/s |",
                "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|"]

        def line(api, cap, policy, pool, name, grp):
            per_gib = lambda key: rng([(num(r, key) or 0) / (num(r, "bytes_delivered") / 2**30) for r in grp], 0)
            return (f"| {api} | {cap} | {policy} | {pool} | {name} | {len(grp)} | {rng(col(grp, 'sender_cpu_s_per_gib'))} | "
                    f"{med(col(grp, 'pool_peak_in_use')):.0f} | {per_gib('pool_exhausted')} | {per_gib('submit_calls')} | "
                    f"{rng(col(grp, 'reuse_interval_p50'), 0)} | {rng(col(grp, 'build_ns_per_byte_p50'), 2)} | "
                    f"{rng(col(grp, 'build_ns_per_byte_p90'), 2)} | {rng(col(grp, 'goodput_gbps'), 2)} |")

        notes, seen = [], set()
        for (api, cap, policy, pool), rs in sorted(ge.items(), key=lambda kv: (kv[0][1], APIS.index(kv[0][0]), kv[0][3])):
            base = g.get((api, cap, "mru"), [])
            if base and (api, cap) not in seen:
                seen.add((api, cap))
                out.append(line(api, cap, "mru", f"{med(col(base, 'pool_capacity')):.0f}", "matrix", base))
            out.append(line(api, cap, policy, pool, "extra", rs))
            name = f"{api}, cap {cap}, {policy}, {pool} slots"
            notes.append(f"- {name}, sender-host CPU: " + compare("extra", col(rs, "sender_cpu_s_per_gib"), "matrix", col(base, "sender_cpu_s_per_gib"), "CPU-s/GiB"))
            notes.append(f"- {name}, build time p50: " + compare("extra", col(rs, "build_ns_per_byte_p50"), "matrix", col(base, "build_ns_per_byte_p50"), "ns/byte", 2))
        out += [""] + notes
    out += ["", "## Checks", ""]
    if idle_path and os.path.exists(idle_path):
        with open(idle_path, newline="") as f:
            idle = [float(r["sys_busy_s"]) / float(r["window_s"]) for r in csv.DictReader(f) if float(r["window_s"]) > 0]
        out.append(f"- Idle sender host, {len(idle)} windows of 2 s: {rng(idle, 4)} busy CPU-s per second.")
    walls = col([r for r in rows if r["valid"] == "1"], "wall_s")
    if walls:
        out.append(f"- Run length: {min(walls):.1f} s to {max(walls):.1f} s, median {med(walls):.1f} s.")
    bad = [r for r in rows if r["valid"] != "1"]
    out.append(f"- Runs not valid: {len(bad)}" + ("." if not bad else ": " + "; ".join(f"{r['run_id']} ({r['invalid_reason']})" for r in bad) + "."))
    flagged = [r for r in rows if r["env_flags"]]
    out.append(f"- Runs with an environment flag: {len(flagged)}" + ("." if not flagged else ": " + "; ".join(f"{r['run_id']} ({r['env_flags'].rstrip(';')})" for r in flagged) + "."))
    out.append(f"- Send errors over all runs: {sum(col(rows, 'send_errors')):.0f}. Steal time on the sender: {sum(col(rows, 'sender_steal_s')):.2f} s.")
    out.append(f"- Pool exhaustion events over all runs: {sum(col(rows, 'pool_exhausted')):.0f}.")
    irq = col([r for r in rows if r["valid"] == "1"], "sender_irq_s")
    if irq:
        out.append(f"- Interrupt and softirq time on the sender host per run: {min(irq):.2f} s to {max(irq):.2f} s, median {med(irq):.2f} s.")
    drops = [r for r in rows if r["qdisc_drops"] not in ("", "0", "NA") or r["ena_bw_out_exceeded"] not in ("", "0", "NA") or r["ena_pps_exceeded"] not in ("", "0", "NA")]
    out.append(f"- Runs with qdisc drops or an ENA allowance event: {len(drops)}.")
    short = [r for r in rows if r["valid"] == "1" and num(r, "nic_tx_bytes") is not None and num(r, "completed_bytes") and num(r, "nic_tx_bytes") < num(r, "completed_bytes")]
    out.append(f"- Runs in which the NIC counted fewer bytes than the sender had accepted: {len(short)}.")
    return "\n".join(out) + "\n", g, caps, apis


def figure(g, caps, apis, out, note):
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    plt.rcParams.update({"font.size": 9, "axes.edgecolor": GRID, "axes.labelcolor": MUTED, "xtick.color": MUTED,
                         "ytick.color": MUTED, "text.color": INK, "axes.spines.top": False, "axes.spines.right": False,
                         "svg.fonttype": "none", "figure.facecolor": SURFACE, "axes.facecolor": SURFACE})
    fig, ax = plt.subplots(figsize=(6.4, 3.6))
    width = 0.24
    for i, api in enumerate(apis):
        for j, cap in enumerate(caps):
            xs = col(g.get((api, cap, "mru"), []), "sender_cpu_s_per_gib")
            if not xs:
                continue
            x = j + (i - (len(apis) - 1) / 2) * (width + 0.02)  # a gap of surface between neighbouring bars
            m = med(xs)
            ax.bar(x, m, width=width, color=COLOR[api], label=LABEL[api] if j == 0 else None, zorder=2)
            ax.errorbar(x, m, yerr=[[m - min(xs)], [max(xs) - m]], color=INK, linewidth=1.2, capsize=3, zorder=3)
            ax.plot([x + (k - (len(xs) - 1) / 2) * 0.03 for k in range(len(xs))], xs, "o", color=INK, markersize=3.5,
                    markeredgecolor=SURFACE, markeredgewidth=0.8, zorder=4)
    ax.set_xticks(range(len(caps)), [f"cap {c}" for c in caps])
    ax.set_ylim(bottom=0)
    ax.set_xlabel("batch cap, QUIC packets per submission at most")
    ax.set_ylabel("sender-host CPU-s per delivered GiB")
    ax.set_title("Median of the rounds, min to max, and each run", loc="left", fontsize=10, color=INK)
    ax.grid(axis="y", color=GRID, linewidth=0.8)
    ax.set_axisbelow(True)
    ax.legend(frameon=False, loc="upper right", fontsize=8)
    if note:
        fig.text(0.01, 0.005, note, fontsize=7, color=MUTED)
    fig.tight_layout(rect=(0, 0.03 if note else 0, 1, 1))
    for ext in ("png", "svg"):
        fig.savefig(os.path.join(out, f"zc_inpath_fig1.{ext}"), dpi=200)
    plt.close(fig)


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("csv")
    ap.add_argument("--out", help="where to write (default: the CSV's directory)")
    ap.add_argument("--no-figure", action="store_true", help="tables only")
    ap.add_argument("--note", default="", help="one line under the figure, e.g. the hosts")
    a = ap.parse_args()
    out = a.out or os.path.dirname(os.path.abspath(a.csv))
    with open(a.csv, newline="") as f:
        rows = list(csv.DictReader(f))
    here = os.path.dirname(os.path.abspath(a.csv))
    extra = []
    for name in ("extra.csv", "extra2.csv"):  # both extra sets, if they were run
        if os.path.exists(os.path.join(here, name)):
            with open(os.path.join(here, name), newline="") as f:
                extra += list(csv.DictReader(f))
    text, g, caps, apis = summary(rows, a.csv, os.path.join(here, "idle.csv"), extra)
    with open(os.path.join(out, "summary.md"), "w") as f:
        f.write(text)
    sys.stdout.write(text)
    if not g:
        sys.exit("no valid runs: no figure")
    if not a.no_figure:
        figure(g, caps, apis, out, a.note)
        print(f"\nfigure: {os.path.join(out, 'zc_inpath_fig1.png')}")


if __name__ == "__main__":
    main()
