#!/usr/bin/env python3
"""plot_crossover.py — the figure and the tables of the SEND_ZC report, from one runs.csv.

    python3 scripts/plot_crossover.py results/<date>/runs.csv [--out DIR] [--no-figure]

Writes summary.md (every number the report quotes), crossover.png and crossover.svg next to the CSV.
Only rows of kind "run" that are valid are used; one run per repetition, cap and variant (the last
valid attempt). A pair is the copying run and the SEND_ZC run of the same repetition, cap and attempt.
The tables need only the standard library; the figure needs matplotlib (pip install matplotlib).
"""
import argparse
import csv
import os
import statistics
import sys
from collections import defaultdict

NAMES = {"A": "A  sendmsg", "B": "B  io_uring SEND (copy)", "D": "D  io_uring SEND_ZC, registered"}
COLOR = {"A": "#257de0", "B": "#f47230", "D": "#00b894"}  # fixed by variant; validated as a set of three
INK, MUTED, GRID, SURFACE = "#191919", "#666666", "#e6e6e6", "#ffffff"


def num(row, key):
    try:
        return float(row[key])
    except (KeyError, ValueError):
        return None


def load(path):
    with open(path, newline="") as f:
        return list(csv.DictReader(f))


def chosen_runs(rows):
    """{(rep, cap, variant): row}, the last valid attempt of each."""
    best = {}
    for r in rows:
        if r["kind"] != "run" or r["valid"] != "1":
            continue
        key = (int(r["rep"]), int(r["segs_per_send"]), r["variant"])
        if key not in best or int(r["attempt"]) > int(best[key]["attempt"]):
            best[key] = r
    return best


def pairs(rows, zc, copy):
    """{cap: [(rep, zc - copy in host CPU-s per GiB)]}: both sides valid in the same attempt."""
    by = defaultdict(dict)
    for r in rows:
        if r["kind"] == "run" and r["valid"] == "1" and r["variant"] in (zc, copy):
            by[(int(r["rep"]), int(r["segs_per_send"]), int(r["attempt"]))][r["variant"]] = num(r, "sys_cpu_s_per_gib")
    out = defaultdict(dict)
    for (rep, cap, attempt), v in sorted(by.items()):
        if zc in v and copy in v:
            out[cap][rep] = v[zc] - v[copy]  # a later attempt replaces an earlier one
    return {cap: sorted(d.items()) for cap, d in out.items()}


def med(xs):
    return statistics.median(xs) if xs else None


def fmt(x, digits=3):
    return "n/a" if x is None else f"{x:.{digits}f}"


def summary(rows, path):
    runs = chosen_runs(rows)
    variants = [v for v in "ABD" if any(k[2] == v for k in runs)]
    caps = sorted({k[1] for k in runs})
    zc = "D"
    copy = "B" if "B" in variants else "A"
    diff = pairs(rows, zc, copy)
    all_runs = [r for r in rows if r["kind"] == "run"]
    lines = []
    title = (f"SEND_ZC (D) against io_uring copying SEND (B) inside embr's QUIC sender" if copy == "B" else
             f"SEND_ZC (D) against sendmsg (A) inside embr's QUIC sender: the two existing paths (B did not run)")
    lines += [f"# {title}", "",
              f"Source: `{os.path.basename(path)}`, {len(all_runs)} runs, {sum(r['valid'] == '1' for r in all_runs)} valid; "
              f"{sum(r['kind'] == 'probe' for r in rows)} probe transfers; variants with valid runs: {', '.join(variants) or 'none'}.", ""]

    lines += [f"## {zc} − {copy}, paired by repetition (sender host CPU-s per GiB delivered; negative: {zc} costs less)", "",
              f"| Cap, packets per send | Pairs | Median | Min | Max | {zc} lower in | Median as % of {copy} |", "|---|---|---|---|---|---|---|"]
    for cap in caps:
        d = [x for _, x in diff.get(cap, [])]
        base = med([num(runs[k], "sys_cpu_s_per_gib") for k in runs if k[1] == cap and k[2] == copy])
        pct = "n/a" if not d or not base else f"{100 * med(d) / base:+.1f}%"
        lines.append(f"| {cap} | {len(d)} | {fmt(med(d), 4)} | {fmt(min(d) if d else None, 4)} | {fmt(max(d) if d else None, 4)} | "
                     f"{sum(x < 0 for x in d)} of {len(d)} | {pct} |")
    lines += ["", "Per repetition: " + "; ".join(
        f"cap {cap}: " + ", ".join(f"r{rep} {x:+.4f}" for rep, x in diff.get(cap, [])) for cap in caps), ""]

    lines += ["## Each variant (median over repetitions; host CPU as median [min, max])", "",
              "| Cap | Variant | Valid runs | Bytes per send | Throughput, Gbit/s | Host CPU-s/GiB | Process CPU-s/GiB | Sends the kernel copied |",
              "|---|---|---|---|---|---|---|---|"]
    for cap in caps:
        for v in variants:
            rs = [runs[k] for k in sorted(runs) if k[1] == cap and k[2] == v]
            if not rs:
                lines.append(f"| {cap} | {v} | 0 | | | | | |")
                continue
            host = [num(r, "sys_cpu_s_per_gib") for r in rs]
            notifs = sum(num(r, "zc_notifs") or 0 for r in rs)
            copied = sum(num(r, "zc_copied") or 0 for r in rs)
            share = "" if v != "D" else ("unknown" if notifs == 0 else f"{100 * copied / notifs:.2f}% of {notifs:.0f}")
            lines.append(f"| {cap} | {v} | {len(rs)} | {med([num(r, 'bytes_per_send') for r in rs]):.0f} | "
                         f"{med([num(r, 'throughput_gbps') for r in rs]):.2f} | {med(host):.3f} [{min(host):.3f}, {max(host):.3f}] | "
                         f"{med([num(r, 'proc_cpu_s_per_gib') for r in rs]):.3f} | {share} |")

    idle = [(num(r, "sys_busy_s"), num(r, "sender_window_s")) for r in rows if r["kind"] == "idle"]
    idle = [b / w for b, w in idle if b is not None and w]
    lines += ["", "## Checks", "",
              f"- Idle sender host, {len(idle)} windows: median {fmt(med(idle), 4)} busy CPU-s per second"
              + (f" [{min(idle):.4f}, {max(idle):.4f}]." if idle else ".")]
    bad = [r for r in all_runs if r["valid"] != "1"]
    lines.append(f"- Runs not valid: {len(bad)}" + ("." if not bad else ": " + "; ".join(f"{r['run_id']} ({r['invalid_reason']})" for r in bad) + "."))
    flagged = [r for r in all_runs if r["env_flags"]]
    lines.append(f"- Runs with an environment flag: {len(flagged)}" + ("." if not flagged else ": " + "; ".join(f"{r['run_id']} ({r['env_flags'].rstrip(';')})" for r in flagged) + "."))
    steal = [num(r, "sys_steal_s") or 0 for r in all_runs]
    lines.append(f"- Steal time over all runs: {sum(steal):.2f} s.")
    return "\n".join(lines) + "\n", runs, variants, caps, diff, zc, copy


def figure(runs, variants, caps, diff, zc, copy, out, note):
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    plt.rcParams.update({"font.size": 9, "axes.edgecolor": GRID, "axes.labelcolor": MUTED, "xtick.color": MUTED,
                         "ytick.color": MUTED, "text.color": INK, "axes.spines.top": False, "axes.spines.right": False,
                         "svg.fonttype": "none", "figure.facecolor": SURFACE, "axes.facecolor": SURFACE})
    fig, (left, right) = plt.subplots(1, 2, figsize=(9.6, 3.9), gridspec_kw={"width_ratios": [1.15, 1]})
    pos = {cap: i for i, cap in enumerate(caps)}
    ticks = []
    for cap in caps:
        b = [num(runs[k], "bytes_per_send") for k in runs if k[1] == cap]
        ticks.append(f"{cap}\n{med(b) / 1000:.1f} kB" if b else f"{cap}")

    offsets = {v: (i - (len(variants) - 1) / 2) * 0.09 for i, v in enumerate(variants)}
    ends = []  # (y of the last point, x, variant): where each line's letter goes
    for v in variants:
        xs, ys, lo, hi = [], [], [], []
        for cap in caps:
            vals = [num(runs[k], "sys_cpu_s_per_gib") for k in runs if k[1] == cap and k[2] == v]
            if vals:
                xs.append(pos[cap] + offsets[v]); ys.append(med(vals)); lo.append(med(vals) - min(vals)); hi.append(max(vals) - med(vals))
        if not xs:
            continue
        left.errorbar(xs, ys, yerr=[lo, hi], color=COLOR[v], linewidth=2, marker="o", markersize=8, markeredgecolor=SURFACE,
                      markeredgewidth=2, elinewidth=1.2, capsize=3, label=NAMES[v], zorder=3)
        ends.append([ys[-1], xs[-1], v])
    left.set_xticks(range(len(caps)), ticks)
    left.set_xlim(-0.4, len(caps) - 0.45)
    left.set_ylim(bottom=0)
    # one letter at each line's end, moved apart where the ends are closer than a line of text
    gap = (left.get_ylim()[1] - left.get_ylim()[0]) * 0.055
    ends.sort()
    for i in range(1, len(ends)):
        ends[i].append(max(ends[i][0], ends[i - 1][-1] + gap) if len(ends[i - 1]) > 3 else max(ends[i][0], ends[i - 1][0] + gap))
    for i, e in enumerate(ends):
        y_text = e[3] if len(e) > 3 else e[0]
        left.annotate(e[2], (max(x for _, x, *_ in ends), y_text), xytext=(10, 0), textcoords="offset points", va="center",
                      color=INK, fontweight="bold")
    left.set_xlabel("cap, packets per send  ·  bytes per send as measured")
    left.set_ylabel("sender host CPU-s per GiB delivered")
    left.set_title("Each path: median, min to max", loc="left", fontsize=10, color=INK)
    left.grid(axis="y", color=GRID, linewidth=0.8); left.set_axisbelow(True)
    left.legend(frameon=False, loc="lower left", fontsize=8)

    right.axhline(0, color=INK, linewidth=1, zorder=1)
    for cap in caps:
        d = diff.get(cap, [])
        if not d:
            continue
        n = len(d)
        for i, (rep, x) in enumerate(d):
            right.plot(pos[cap] + (i - (n - 1) / 2) * 0.07, x, "o", color=INK, markersize=6, markeredgecolor=SURFACE,
                       markeredgewidth=1.5, zorder=4)
        m = med([x for _, x in d])
        right.plot([pos[cap] - 0.28, pos[cap] + 0.28], [m, m], color=COLOR[zc], linewidth=3, solid_capstyle="round", zorder=3)
        right.annotate(f"{m:+.3f}", (pos[cap] + 0.3, m), xytext=(3, 0), textcoords="offset points", va="center", fontsize=8, color=INK)
    right.set_xticks(range(len(caps)), [str(c) for c in caps])
    right.set_xlim(-0.5, len(caps) - 0.3)
    lim = max([abs(x) for d in diff.values() for _, x in d] + [1e-3]) * 1.25
    right.set_ylim(-lim, lim)
    right.set_xlabel("cap, packets per send")
    right.set_ylabel(f"{zc} − {copy}, CPU-s per GiB")
    right.set_title(f"{zc} − {copy}, same repetition: pairs (dots), median (bar)", loc="left", fontsize=10, color=INK)
    right.grid(axis="y", color=GRID, linewidth=0.8); right.set_axisbelow(True)
    right.text(0.02, 0.03, f"below zero: {zc} costs less", transform=right.transAxes, fontsize=8, color=MUTED)
    right.text(0.02, 0.93, f"above zero: {zc} costs more", transform=right.transAxes, fontsize=8, color=MUTED)
    if note:
        fig.text(0.01, 0.005, note, fontsize=7, color=MUTED)
    fig.tight_layout(rect=(0, 0.03 if note else 0, 1, 1))
    for ext in ("png", "svg"):
        fig.savefig(os.path.join(out, f"crossover.{ext}"), dpi=200)
    plt.close(fig)


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("csv")
    ap.add_argument("--out", help="where to write (default: the CSV's directory)")
    ap.add_argument("--no-figure", action="store_true", help="tables only")
    ap.add_argument("--note", default="", help="one line under the figure, e.g. the hosts")
    a = ap.parse_args()
    out = a.out or os.path.dirname(os.path.abspath(a.csv))
    rows = load(a.csv)
    text, runs, variants, caps, diff, zc, copy = summary(rows, a.csv)
    with open(os.path.join(out, "summary.md"), "w") as f:
        f.write(text)
    sys.stdout.write(text)
    if not runs:
        sys.exit("no valid runs: no figure")
    if not a.no_figure:
        figure(runs, variants, caps, diff, zc, copy, out, a.note)
        print(f"\nfigure: {os.path.join(out, 'crossover.png')}")


if __name__ == "__main__":
    main()
