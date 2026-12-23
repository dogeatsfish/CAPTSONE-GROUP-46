#!/usr/bin/env python3
"""Compare the warnings of a Vivado build against the list of known ones.

    python vivado/scripts/check_warnings.py --make     write the reports (starts Vivado)
    python vivado/scripts/check_warnings.py [REPORT_DIR]

The same command works in Git Bash, PowerShell, cmd, Linux and WSL, from any
folder (use python3 where python is not found). Without --make it never starts
Vivado. --make runs vivado in batch mode on the newest *_routed.dcp or
*_postroute_physopt.dcp of CAPSTONE.runs/impl_1 (vivado/scripts/make_reports.tcl,
about 1 to 2 minutes, no synthesis or implementation), writes
vivado/build/impl_reports/ and then checks it. It reads

  REPORT_DIR   cdc_details.rpt (or cdc.rpt), methodology.rpt, drc.rpt,
               timing_summary.rpt, bus_skew.rpt, build_info.txt
               (default: vivado/build/impl_reports)
  the logs     vivado/CAPSTONE.runs/synth_1/commontrader_top.vds and
               impl_1/commontrader_top.vdi (runme.log if those are missing)
               --runs DIR  reads another runs folder

Every warning ID is counted and compared with KNOWN below. Known IDs print in
one compact line each. An ID that is not in KNOWN, a count above its maximum, or
any critical warning is printed as NEW and the exit code is 1. After a fix, lower
the maximum. A new known warning needs a reason in the table.

Always exit 1, never "known": any ERROR (log line or Error row in a report), any
ID in NEVER_KNOWN (Timing 38-282, design did not meet timing), a failing
timing_summary.rpt (WNS, TNS endpoints, WHS, THS endpoints, WPWS or TPWS endpoints
negative or failing), a failing bus_skew.rpt (a negative slack, or not one row per
set_bus_skew constraint), and a missing report: CDC (or one without the ID summary),
methodology.rpt, drc.rpt, timing_summary.rpt or bus_skew.rpt. WNS, WHS and the worst
bus skew slack print on every run.
A missing or skipped log is only a note.

The logs in CAPSTONE.runs belong to one build only. They are skipped, with a one
line note, when they are newer than the build the reports describe (a later build
overwrote them) or more than a day older. That build time is checkpoint_time in
build_info.txt, or the time of the report files when there is none. --runs DIR
forces the logs to be read.
"""

import glob
import os
import re
import subprocess
import sys
import time

from run_lint import find_vivado, run_vivado   # same Vivado search and launch as run_lint.py

VIVADO = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
REPO = os.path.dirname(VIVADO)
RUNS = os.path.join(VIVADO, "CAPSTONE.runs")
IMPL_REPORTS = os.path.join(VIVADO, "build", "impl_reports")
MAKE_TCL = "vivado/scripts/make_reports.tcl"   # relative to REPO: the repo path has a space
MAKE_LOG = "vivado/build/make_reports.log"

# ID -> (expected maximum, why it is accepted). Numbers are from builds H4 to H6.
# Report IDs are plain (CDC-15). Log IDs carry the tool name (Synth 8-7129).
KNOWN = {
    # report_cdc
    "CDC-3":  (6, "1-bit ASYNC_REG synchronisers of clk_rst_gen (with the kill key) and the trading hold"),
    "CDC-6":  (4, "gray pointers of the two CDC FIFOs, checked by set_bus_skew 4.0 ns"),
    "CDC-9":  (2, "reset synchronisers in clk_rst_gen"),
    "CDC-15": (0, "FIFO memory read into parser and tx_mac: all 225 are waived in the timing XDC, so any count is new"),
    # report_methodology
    "DPIR-1":    (46, "DSP inputs of u_risk fed by async-reset flops, not merged into the DSP"),
    "PDRC-190":  (8, "rq1/rq2 gray synchroniser flops in different slices, placement luck"),
    "SYNTH-10":  (4, "u_risk 16x18 / 18x18 products use 4 DSPs each"),
    "TIMING-9":  (1, "the clock-group crossings seen by CDC-15 and CDC-6"),
    "TIMING-47": (2, "rgmii_rx_clk and core_clk_unbuf are derived from one PHY clock but grouped"),
    # report_drc
    "DPIP-1": (8, "DSP input registers not used: multipliers in portfolio_state and u_risk"),
    "DPOP-1": (4, "DSP P register not used"),
    "DPOP-2": (5, "DSP M register not used. H5: 5 (u_risk products and the portfolio lo*hi product), was 3 + 4 DPOP-1 at H4"),
    # synthesis log
    "Synth 8-7129":  (100, "unused ports. Vivado stops at 100 messages, so the real count is higher"),
    "Synth 8-6014":  (39, "registers with no load removed (debug counters, unused struct fields)"),
    "Synth 8-3936":  (8, "portfolio_state: product_hi_hi_q trimmed from 36 to 32 bits (3), bit 63 of div_remainder is shifted out and never read (5, one per asset)"),
    "Synth 8-6702":  (2, "incremental synthesis fell back to a full run after a large RTL change"),
    "Synth 8-4446":  (1, "one instance with every output unconnected"),
    "Synth 8-3332":  (1, "clk_rst_gen FSM_onehot_seq bit unused"),
    "Synth 8-11357": (1, "order book array book_reg, 10240 registers: slow to synthesise only"),
    # implementation log
    "Timing 38-436": (2, "reminder that set_bus_skew exists, bus_skew.rpt is checked here"),
    "Power 33-332":  (1, "power estimate uses default switching activity: ignored"),
}

# Never accepted, even if someone adds them to KNOWN.
NEVER_KNOWN = {"Timing 38-282"}  # the design did not meet its timing requirements

SKEW_CONSTRAINTS = 4   # the set_bus_skew lines of commontrader_timing.xdc

SLACK = 3600       # a log may be at most this much newer than the reports (seconds)
MAX_AGE = 86400    # and at most this much older

LOG_FILES = [  # (label, preferred file, fallback)
    ("synth", os.path.join("synth_1", "commontrader_top.vds"), os.path.join("synth_1", "runme.log")),
    ("impl", os.path.join("impl_1", "commontrader_top.vdi"), os.path.join("impl_1", "runme.log")),
]


def read(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()


def default_report_dir():
    if os.path.isdir(IMPL_REPORTS):
        return IMPL_REPORTS
    sys.exit("No vivado/build/impl_reports folder found. "
             "Run with --make, or pass the report folder as an argument.")


def add(found, key, count, source):
    entry = found.setdefault(key, [0, []])
    entry[0] += count
    if source not in entry[1]:
        entry[1].append(source)


def severity_key(key, severity):
    """Warning, Info and Advisory keep the plain ID. Others get a suffix so they never match KNOWN."""
    sev = severity.strip().lower()
    if sev in ("info", "advisory", "warning"):
        return key
    if sev in ("critical", "critical warning", "critical_warning"):
        return key + " (Critical)"
    if sev == "error":
        return key + " (Error)"
    return key + " (" + severity.strip() + "?)"


def parse_summary_table(text, source, found, waived):
    """Rows of '| ID | Severity | Description | Checks |' in methodology and drc reports.
    Severities: Info, Advisory, Warning, Critical Warning, Error. A table whose last column
    is 'Waived ...' is counted into waived (printed, never flagged)."""
    last_col = ""
    for line in text.splitlines():
        if re.match(r"^\|\s*(Rule|ID)\s*\|", line):
            last_col = line.strip().strip("|").split("|")[-1].strip()
            continue
        m = re.match(r"^\|\s*([A-Za-z][A-Za-z0-9_]*-\d+)\s*\|\s*([A-Za-z_ ]+?)\s*\|.*\|\s*(\d+)\s*\|\s*$", line)
        if not m:
            continue
        if "waived" in last_col.lower():
            waived[m.group(1)] = waived.get(m.group(1), 0) + int(m.group(3))
        else:
            add(found, severity_key(m.group(1), m.group(2)), int(m.group(3)), source)


def parse_cdc(text, source, found, waived):
    """Rows of 'CDC-15  Warning  225  Description' at the top of report_cdc, and the
    'ID  Waived Endpoints' table below it."""
    for m in re.finditer(r"^(CDC-\d+)\s+(Info|Advisory|Warning|Critical Warning|Critical|Error)\s+(\d+)\s", text, re.M):
        add(found, severity_key(m.group(1), m.group(2)), int(m.group(3)), source)
    m = re.search(r"^ID\s+Waived Endpoints\s*$(.*?)(?:\n\s*\n|\Z)", text, re.M | re.S)
    if m:
        for w in re.finditer(r"^(CDC-\d+)\s+(\d+)\s*$", m.group(1), re.M):
            waived[w.group(1)] = waived.get(w.group(1), 0) + int(w.group(2))


# 'WARNING: [Synth 8-7129] text', 'CRITICAL WARNING: [DRC NSTD-1] text', 'ERROR: [Place 30-574] text'.
# The ID is the tool name and a number: Synth 8-7129, DRC NSTD-1, Vivado_Tcl 4-926, HD-LIB 1.
LOG_LINE = re.compile(r"^(CRITICAL[ _]WARNING|WARNING|ERROR|INFO): (?:\[([A-Za-z][^\]\n]{1,40})\])?\s*(.*)$", re.M | re.I)


def parse_log(text, source, found, samples, infos):
    for m in LOG_LINE.finditer(text):
        sev = m.group(1).upper().replace("_", " ")
        if sev == "INFO":
            infos[0] += 1
            continue
        key = m.group(2) or "(no ID)"
        if sev == "CRITICAL WARNING":
            key += " (Critical)"
        elif sev == "ERROR":
            key += " (Error)"
        add(found, key, 1, source)
        samples.setdefault(key, m.group(3).strip()[:100])


def parse_timing(text):
    """Return (values dict, failing reasons list) from the Design Timing Summary of timing_summary.rpt."""
    m = re.search(r"^\s*WNS\(ns\).*\n.*\n\s*(\S.*)$", text, re.M)
    if not m:
        return None, ["no Design Timing Summary table found"]
    cols = m.group(1).split()
    names = ["WNS", "TNS", "TNS fail", "TNS total", "WHS", "THS", "THS fail", "THS total",
             "WPWS", "TPWS", "TPWS fail", "TPWS total"]
    if len(cols) < len(names):
        return None, ["Design Timing Summary row has " + str(len(cols)) + " columns, expected 12"]
    vals = {}
    for n, c in zip(names, cols):
        try:
            vals[n] = float(c)
        except ValueError:
            vals[n] = None  # NA: no paths of that kind
    bad = []
    for n in ("WNS", "WHS", "WPWS"):
        if vals[n] is not None and vals[n] < 0:
            bad.append(f"{n} {vals[n]:g} ns is negative")
    for n in ("TNS fail", "THS fail", "TPWS fail"):
        if vals[n]:
            bad.append(f"{n} endpoints: {int(vals[n])}")
    if re.search(r"^\s*Timing constraints are not met", text, re.M):
        bad.append("report says: Timing constraints are not met")
    return vals, bad


def parse_bus_skew(text):
    """Return (slacks, failing reasons list) from the summary table of bus_skew.rpt."""
    # The titles followed by dashes, the table of contents has them without
    m = re.search(r"^1\. Bus Skew Report Summary\s*\n-+\s*$(.*?)^2\. Bus Skew Report Per Constraint\s*\n-+\s*$",
                  text, re.M | re.S)
    # A row ends with: corner, requirement, actual, slack
    rows = re.findall(r"\b(?:Slow|Fast)\s+-?[\d.]+\s+-?[\d.]+\s+(-?[\d.]+)\s*$", m.group(1), re.M) if m else []
    slacks = [float(s) for s in rows]
    bad = [f"slack {s:.3f} ns is negative" for s in slacks if s < 0]
    if len(slacks) != SKEW_CONSTRAINTS:
        bad.append(f"{len(slacks)} constraints in the summary, expected {SKEW_CONSTRAINTS}")
    return slacks, bad


def never(key):
    return key.split(" (")[0] in NEVER_KNOWN


def newest_mtime(paths):
    return max(os.path.getmtime(p) for p in paths)


def log_paths(runs):
    paths = []
    for label, first, fallback in LOG_FILES:
        for name in (first, fallback):
            p = os.path.join(runs, name)
            if os.path.isfile(p):
                paths.append((label, p))
                break
        else:
            print(f"Note: no {label} log under {runs}")
    return paths


def stamp(path):
    return time.strftime("%Y-%m-%d %H:%M", time.localtime(os.path.getmtime(path)))


def routed_checkpoint():
    """Newest *_routed.dcp or *_postroute_physopt.dcp of impl_1 by time, or None."""
    found = [p for pattern in ("*_routed.dcp", "*_postroute_physopt.dcp")
             for p in glob.glob(os.path.join(RUNS, "impl_1", pattern))]
    return max(found, key=os.path.getmtime) if found else None


def make_reports():
    """Run make_reports.tcl in Vivado batch mode from the repo root. Exits on any failure."""
    vivado = find_vivado()
    if not vivado:
        sys.exit("Vivado not found. Put its bin folder on PATH or set XILINX_VIVADO.")
    ckp = routed_checkpoint()
    if not ckp:
        sys.exit("No *_routed.dcp or *_postroute_physopt.dcp in " + os.path.join(RUNS, "impl_1")
                 + ". Run implementation first.")
    print(f"Vivado: {vivado}")
    print(f"Checkpoint: {os.path.relpath(ckp, REPO)}  ({stamp(ckp)})")
    print(f"Writing the reports, about 1 to 2 minutes. Log: {MAKE_LOG}")
    code = run_vivado(vivado, MAKE_LOG, MAKE_TCL)
    if code != 0:
        log = os.path.join(REPO, MAKE_LOG)
        print(f"Vivado failed (exit {code}). Last lines of {MAKE_LOG}:")
        if os.path.isfile(log):
            print("".join(read(log).splitlines(True)[-20:]))
        sys.exit(1)


def build_time(report):
    """checkpoint_time of build_info.txt as seconds, or None."""
    p = os.path.join(report, "build_info.txt")
    if os.path.isfile(p):
        m = re.search(r"^checkpoint_time:\s*(.+?)\s*$", read(p), re.M)
        if m:
            try:
                return time.mktime(time.strptime(m.group(1), "%Y-%m-%d %H:%M:%S"))
            except ValueError:
                pass
    return None


def main():
    args = sys.argv[1:]
    if "-h" in args or "--help" in args:
        print(__doc__)
        return
    if "--make" in args:
        args.remove("--make")
        make_reports()
    runs = RUNS
    forced = "--runs" in args
    if forced:
        i = args.index("--runs")
        if i + 1 >= len(args):
            sys.exit("--runs needs a folder")
        runs = os.path.abspath(args[i + 1])
        del args[i:i + 2]
    report = os.path.abspath(args[0]) if args else default_report_dir()
    if not os.path.isdir(report):
        sys.exit(f"Report folder not found: {report}")

    found, samples, waived, infos = {}, {}, {}, [0]
    used = []
    missing = []   # (file, what was not checked)
    cdc = next((p for p in (os.path.join(report, "cdc_details.rpt"),
                            os.path.join(report, "cdc.rpt")) if os.path.isfile(p)), None)
    if cdc and re.search(r"^ID\s+Severity\s+Count", read(cdc), re.M):
        parse_cdc(read(cdc), "report_cdc", found, waived)
        used.append(cdc)
    else:
        missing.append(("cdc_details.rpt", "CDC-* (needs the ID summary of report_cdc -details)"))
    for name, what in (("methodology.rpt", "methodology warnings"), ("drc.rpt", "DRC warnings")):
        p = os.path.join(report, name)
        if os.path.isfile(p):
            parse_summary_table(read(p), name, found, waived)
            used.append(p)
        else:
            missing.append((name, what))

    timing, timing_bad = None, []
    tp = os.path.join(report, "timing_summary.rpt")
    if os.path.isfile(tp):
        timing, timing_bad = parse_timing(read(tp))
        used.append(tp)
    else:
        missing.append(("timing_summary.rpt", "timing"))

    skew, skew_bad = None, []
    sp = os.path.join(report, "bus_skew.rpt")
    if os.path.isfile(sp):
        skew, skew_bad = parse_bus_skew(read(sp))
        used.append(sp)
    else:
        missing.append(("bus_skew.rpt", "bus skew"))

    report_files = [os.path.join(report, f) for f in os.listdir(report) if os.path.isfile(os.path.join(report, f))]
    logs = log_paths(runs)
    skipped = None
    ref = build_time(report)   # the build the reports describe
    if logs and not forced and (ref or report_files):
        newest_log = newest_mtime([p for _, p in logs])
        if ref:
            too_new = newest_log > ref + SLACK
            too_old = newest_log < ref - MAX_AGE
        else:
            too_new = newest_log > newest_mtime(report_files) + SLACK
            too_old = newest_log < min(os.path.getmtime(p) for p in report_files) - MAX_AGE
        if too_new or too_old:
            skipped = stamp(max((p for _, p in logs), key=os.path.getmtime))
            logs = []
    for _, p in logs:
        parse_log(read(p), os.path.basename(p), found, samples, infos)
        used.append(p)

    print(f"Report folder: {report}")
    for p in used:
        print(f"  read {os.path.relpath(p, VIVADO)}  ({stamp(p)})")
    if skipped:
        print(f"  logs skipped, from {skipped} (not the build of these reports, use --runs DIR to force)")
    elif logs:
        print(f"  log INFO lines: {infos[0]}")
    if timing:
        def f(n):
            return "NA" if timing[n] is None else f"{timing[n]:g}"
        print(f"  timing: WNS {f('WNS')} ns  WHS {f('WHS')} ns  (TNS fail {f('TNS fail')}, "
              f"THS fail {f('THS fail')}, WPWS {f('WPWS')} ns)")
    if skew is not None:
        worst = f"{min(skew):.3f}" if skew else "NA"
        print(f"  bus skew: {len(skew)} constraints, worst slack {worst} ns")
    if waived:
        print("  waived (not counted): " + ", ".join(f"{k} {v}" for k, v in sorted(waived.items())))

    bad = []
    errors = [k for k in found if k.endswith(" (Error)")]
    print("\nKnown warnings (count / maximum):")
    for key in sorted(found):
        count, sources = found[key]
        if key in errors or never(key):
            continue
        if key in KNOWN and count <= KNOWN[key][0]:
            print(f"  {key:<14} {count:>4} / {KNOWN[key][0]:<4} {KNOWN[key][1]}")
        else:
            bad.append(key)
    for key in sorted(k for k in found if never(k) and k not in errors):
        bad.append(key)
    gone = [k for k in KNOWN if k not in found]
    if gone:
        print("Known but not seen this time: " + ", ".join(sorted(gone)))

    if bad or errors or timing_bad or skew_bad or missing:
        print("\n" + "!" * 70)
        for key in sorted(errors):
            count, sources = found[key]
            print(f"!! ERROR {key[:-8]}: {count} found in {', '.join(sources)}"
                  + (f": {samples[key]}" if key in samples else ""))
        for name, what in missing:
            print(f"!! MISSING {name}: {what} not checked")
        for reason in timing_bad:
            print(f"!! TIMING FAILED: {reason} ({os.path.basename(tp)})")
        for reason in skew_bad:
            print(f"!! BUS SKEW FAILED: {reason} ({os.path.basename(sp)})")
        for key in bad:
            count, sources = found[key]
            base = key.split(" (")[0]
            if never(key):
                print(f"!! NEVER KNOWN {key}: {count} found in {', '.join(sources)}"
                      + (f": {samples[key]}" if key in samples else ""))
            elif key == base and key in KNOWN:
                print(f"!! {key}: {count} found, known maximum {KNOWN[key][0]} ({', '.join(sources)})")
            elif base in KNOWN and key != base:
                print(f"!! {key}: {count} found, not allowed ({', '.join(sources)})"
                      + (f": {samples[key]}" if key in samples else ""))
            else:
                print(f"!! NEW {key}: {count} found in {', '.join(sources)}"
                      + (f": {samples[key]}" if key in samples else ""))
        print("!" * 70)
        print(f"{len(errors)} errors, {len(timing_bad)} timing failures, {len(skew_bad)} bus skew failures, "
              f"{len(bad)} new or increased, "
              f"{len(missing)} missing reports. Fix it, or add it to KNOWN with a reason "
              "(errors, timing, bus skew, missing reports and Timing 38-282 are never known).")
        sys.exit(1)
    print("\nOK: every warning is known.")


if __name__ == "__main__":
    main()
