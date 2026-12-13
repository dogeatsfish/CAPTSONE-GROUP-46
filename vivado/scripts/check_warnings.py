#!/usr/bin/env python3
"""Compare the warnings of a Vivado build against the list of known ones.

    python vivado/scripts/check_warnings.py [REPORT_DIR]

The same command works in Git Bash, PowerShell, cmd, Linux and WSL, from any
folder (use python3 where python is not found). It never starts Vivado. It reads

  REPORT_DIR   cdc_details.rpt (or cdc.rpt), methodology.rpt, drc.rpt
               (default: the newest vivado/report_h*)
  the logs     vivado/CAPSTONE.runs/synth_1/commontrader_top.vds and
               impl_1/commontrader_top.vdi (runme.log if those are missing)
               --runs DIR  reads another runs folder

Every warning ID is counted and compared with KNOWN below. Known IDs print in
one compact line each. An ID that is not in KNOWN, a count above its maximum, or
any critical warning is printed as NEW and the exit code is 1. After a fix, lower
the maximum. A new known warning needs a reason in the table.

Always exit 1, never "known": any ERROR (log line or Error row in a report), any
ID in NEVER_KNOWN (Timing 38-282, design did not meet timing), and a failing
timing_summary.rpt (WNS, TNS endpoints, WHS, THS endpoints, WPWS or TPWS endpoints
negative or failing). WNS and WHS print on every run.

The logs in CAPSTONE.runs belong to one build only. They are skipped, with a one
line note, when they are newer than the report folder (a later build overwrote
them) or more than a day older. --runs DIR forces them to be read.
"""

import glob
import os
import re
import sys
import time

VIVADO = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
RUNS = os.path.join(VIVADO, "CAPSTONE.runs")

# ID -> (expected maximum, why it is accepted). Numbers are from build H4.
# Report IDs are plain (CDC-15). Log IDs carry the tool name (Synth 8-7129).
KNOWN = {
    # report_cdc
    "CDC-3":  (4, "1-bit ASYNC_REG synchronisers in clk_rst_gen and kill switch"),
    "CDC-6":  (4, "gray pointers of the two CDC FIFOs, checked by set_bus_skew 4.0 ns"),
    "CDC-9":  (2, "reset synchronisers in clk_rst_gen"),
    "CDC-15": (225, "FIFO memory read into parser and tx_mac under a synchronised not-empty"),
    # report_methodology
    "DPIR-1":    (46, "DSP inputs of u_risk fed by async-reset flops, not merged into the DSP"),
    "PDRC-190":  (8, "rq1/rq2 gray synchroniser flops in different slices, placement luck"),
    "SYNTH-10":  (4, "u_risk 16x18 / 18x18 products use 4 DSPs each"),
    "TIMING-9":  (1, "the clock-group crossings seen by CDC-15 and CDC-6"),
    "TIMING-47": (2, "rgmii_rx_clk and core_clk_unbuf are derived from one PHY clock but grouped"),
    # report_drc
    "DPIP-1": (8, "DSP input registers not used: multipliers in portfolio_state and u_risk"),
    "DPOP-1": (4, "DSP P register not used"),
    "DPOP-2": (3, "DSP M register not used"),
    # synthesis log
    "Synth 8-7129":  (100, "unused ports. Vivado stops at 100 messages, so the real count is higher"),
    "Synth 8-6014":  (39, "registers with no load removed (debug counters, unused struct fields)"),
    "Synth 8-3936":  (3, "portfolio_state p3_reg trimmed from 36 to 32 bits"),
    "Synth 8-4446":  (1, "one instance with every output unconnected"),
    "Synth 8-3332":  (1, "clk_rst_gen FSM_onehot_seq bit unused"),
    "Synth 8-11357": (1, "order book array book_reg, 10240 registers: slow to synthesise only"),
    # implementation log
    "Timing 38-436": (2, "reminder that set_bus_skew exists: run report_bus_skew"),
    "Power 33-332":  (1, "power estimate uses default switching activity: ignored"),
}

# Never accepted, even if someone adds them to KNOWN.
NEVER_KNOWN = {"Timing 38-282"}  # the design did not meet its timing requirements

SLACK = 3600       # a log may be at most this much newer than the reports (seconds)
MAX_AGE = 86400    # and at most this much older

LOG_FILES = [  # (label, preferred file, fallback)
    ("synth", os.path.join("synth_1", "commontrader_top.vds"), os.path.join("synth_1", "runme.log")),
    ("impl", os.path.join("impl_1", "commontrader_top.vdi"), os.path.join("impl_1", "runme.log")),
]


def read(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()


def newest_report_dir():
    dirs = glob.glob(os.path.join(VIVADO, "report_h*"))
    dirs = [d for d in dirs if os.path.isdir(d)]
    if not dirs:
        sys.exit("No vivado/report_h* folder found. Pass the report folder as an argument.")
    return max(dirs, key=lambda d: [int(n) for n in re.findall(r"\d+", os.path.basename(d))])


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


def main():
    args = sys.argv[1:]
    runs = RUNS
    forced = "--runs" in args
    if forced:
        i = args.index("--runs")
        if i + 1 >= len(args):
            sys.exit("--runs needs a folder")
        runs = os.path.abspath(args[i + 1])
        del args[i:i + 2]
    report = os.path.abspath(args[0]) if args else newest_report_dir()
    if not os.path.isdir(report):
        sys.exit(f"Report folder not found: {report}")

    found, samples, waived, infos = {}, {}, {}, [0]
    used = []
    cdc = next((p for p in (os.path.join(report, "cdc_details.rpt"),
                            os.path.join(report, "cdc.rpt")) if os.path.isfile(p)), None)
    if cdc and re.search(r"^ID\s+Severity\s+Count", read(cdc), re.M):
        parse_cdc(read(cdc), "report_cdc", found, waived)
        used.append(cdc)
    else:
        print("Note: no cdc_details.rpt with the ID summary (report_cdc -details): CDC-* not checked.")
    for name in ("methodology.rpt", "drc.rpt"):
        p = os.path.join(report, name)
        if os.path.isfile(p):
            parse_summary_table(read(p), name, found, waived)
            used.append(p)
        else:
            print(f"Note: {name} not in {report}")

    timing, timing_bad = None, []
    tp = os.path.join(report, "timing_summary.rpt")
    if os.path.isfile(tp):
        timing, timing_bad = parse_timing(read(tp))
        used.append(tp)
    else:
        print("Note: no timing_summary.rpt: timing not checked.")

    report_files = [os.path.join(report, f) for f in os.listdir(report) if os.path.isfile(os.path.join(report, f))]
    logs = log_paths(runs)
    skipped = None
    if logs and not forced and report_files:
        newest_log = newest_mtime([p for _, p in logs])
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
        print(f"  logs skipped, from {skipped} (not the build of this report folder, use --runs DIR to force)")
    elif logs:
        print(f"  log INFO lines: {infos[0]}")
    if timing:
        def f(n):
            return "NA" if timing[n] is None else f"{timing[n]:g}"
        print(f"  timing: WNS {f('WNS')} ns  WHS {f('WHS')} ns  (TNS fail {f('TNS fail')}, "
              f"THS fail {f('THS fail')}, WPWS {f('WPWS')} ns)")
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

    if bad or errors or timing_bad:
        print("\n" + "!" * 70)
        for key in sorted(errors):
            count, sources = found[key]
            print(f"!! ERROR {key[:-8]}: {count} found in {', '.join(sources)}"
                  + (f": {samples[key]}" if key in samples else ""))
        for reason in timing_bad:
            print(f"!! TIMING FAILED: {reason} ({os.path.basename(tp)})")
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
        print(f"{len(errors)} errors, {len(timing_bad)} timing failures, {len(bad)} new or increased. "
              "Fix it, or add it to KNOWN with a reason (errors, timing and Timing 38-282 are never known).")
        sys.exit(1)
    print("\nOK: every warning is known.")


if __name__ == "__main__":
    main()
