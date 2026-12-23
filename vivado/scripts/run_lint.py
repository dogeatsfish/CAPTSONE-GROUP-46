#!/usr/bin/env python3
"""Vivado's RTL linter on the synthesis sources (runs run_lint.tcl).

    python vivado/scripts/run_lint.py               lint the sources (starts Vivado)
    python vivado/scripts/run_lint.py --log FILE    check an existing log

The same command works in Git Bash, PowerShell, cmd, Linux and WSL, from any
folder (use python3 where python is not found). It finds Vivado on PATH, then
in XILINX_VIVADO, then in the usual install folders (newest version), writes
vivado/build/lint.log and prints the linter's summary. Everything Vivado
generates goes to vivado/build/ (gitignored). --log never starts Vivado.

Every linter message is compared with KNOWN below. The exit code is 1 for a
message that is not in KNOWN, a count above its maximum, any critical warning or
error, a log without the linter report, or a number of parsed messages that
differs from the linter's own total. A new known message needs a reason in KNOWN.
"""

import glob
import os
import re
import shutil
import subprocess
import sys

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
BUILD = os.path.join("vivado", "build")            # relative to REPO: the repo path has a space
TMP = BUILD + "/tmp"                               # Vivado -tempDir
LOG = BUILD + "/lint.log"
TCL = "vivado/scripts/run_lint.tcl"

# (rule, module file, text in the message, expected maximum, why it is accepted).
# The text is a signal name or a part of the expression, never a line number.
KNOWN = [
    ("ASSIGN-1", "outbound_tx_generator.sv", "ip_csum_", 2, "IP checksum folds, the real ranges fit"),
    ("ASSIGN-1", "pre_trade_risk_gateway.sv", "tokens_to_add", 1,
     "token bucket sum, real range 0 to 27, sized on purpose"),
    ("ASSIGN-1", "alpha_engine_core.sv", "delta_sum3", 1, "s1_ema_delta_raw, the sum fits 34 signed bits"),
    ("ASSIGN-10", "alpha_engine_core.sv", "'depth_rd_data'", 1, "unread port kept for student engines"),
    ("ASSIGN-6", "commontrader_top.sv", "'reduce_miss_count'", 1,
     "status for a logic analyser and the future register file"),
    ("ASSIGN-6", "commontrader_top.sv", "'ts_wrapped'", 1,
     "status for a logic analyser and the future register file"),
    ("ASSIGN-6", "commontrader_top.sv", "'rx_fifo_wr_ready'", 1, "the RX MAC can't pause the PHY"),
    ("ASSIGN-6", "portfolio_state.sv", "'trade_in[timestamp]'", 1, "the portfolio doesn't use the timestamp"),
]

# 'WARNING: [Synth 37-93] [ASSIGN-6]Signal ...'. The second ID is the linter rule. Critical
# warnings and errors count with or without a rule.
MESSAGE = re.compile(r"^(CRITICAL[ _]WARNING|WARNING|ERROR|INFO): (?:\[[^\]\n]+\] *)?(?:\[([A-Z][A-Z_]*-\d+)\])?")
LOCATION = re.compile(r"Hierarchy .*File '([^']*)'")
TOTAL = re.compile(r"Total of (\d+) linter message")

# Usual install folders, old and new layouts.
INSTALL_GLOBS = [
    "C:/AMDDesignTools/*/Vivado/bin/vivado.bat",
    "C:/Xilinx/Vivado/*/bin/vivado.bat",
    "C:/Xilinx/*/Vivado/bin/vivado.bat",
    "/tools/Xilinx/Vivado/*/bin/vivado",
    "/tools/Xilinx/*/Vivado/bin/vivado",
    "/opt/Xilinx/Vivado/*/bin/vivado",
    "/opt/Xilinx/*/Vivado/bin/vivado",
]


def version_key(path):
    """Sort install paths by the version number in them (2024.2 < 2025.2)."""
    return [int(n) for n in re.findall(r"\d+", path)]


def find_vivado():
    on_path = shutil.which("vivado")       # on Windows this finds vivado.bat
    if on_path:
        return on_path
    exe = "vivado.bat" if os.name == "nt" else "vivado"
    home = os.environ.get("XILINX_VIVADO")
    if home and os.path.isfile(os.path.join(home, "bin", exe)):
        return os.path.join(home, "bin", exe)
    found = [p for g in INSTALL_GLOBS for p in glob.glob(g)]
    return os.path.normpath(max(found, key=version_key)) if found else None


# Files and folders Vivado drops in its cwd that no option redirects.
CWD_LEFTOVERS = ("dfx_runtime.txt", ".Xil", "vivado.jou", "vivado.log")


def run_vivado(vivado, log, tcl):
    """Run vivado in batch mode from the repo root, all output below vivado/build/.

    The old log is deleted first (Vivado would keep it as *.backup.log) and the
    -tempDir folder is emptied. Leftovers in the repo root that did not exist
    before the run (CWD_LEFTOVERS) are removed after it. Returns the exit code."""
    os.makedirs(os.path.join(REPO, BUILD), exist_ok=True)
    tmp = os.path.join(REPO, TMP)
    shutil.rmtree(tmp, ignore_errors=True)
    os.makedirs(tmp)
    for old in glob.glob(os.path.join(REPO, log[:-4] + "*.log")):    # x.log, x.backup.log
        os.remove(old)
    before = {n for n in CWD_LEFTOVERS if os.path.lexists(os.path.join(REPO, n))}
    try:
        run = subprocess.run(
            [vivado, "-mode", "batch", "-nojournal", "-notrace",
             "-tempDir", TMP, "-log", log, "-source", tcl],
            cwd=REPO, stdout=subprocess.DEVNULL)
    finally:
        for n in CWD_LEFTOVERS:
            p = os.path.join(REPO, n)
            if n not in before and os.path.lexists(p):
                if os.path.isdir(p) and not os.path.islink(p):
                    shutil.rmtree(p, ignore_errors=True)
                else:
                    os.remove(p)
    return run.returncode


def print_summary(log_path):
    with open(log_path, encoding="utf-8", errors="replace") as f:
        for line in f:
            if re.match(r"\| (Rule ID|[A-Z]+-\d+) ", line) or "linter message" in line:
                print(line.rstrip())


def parse_messages(text):
    """Return (messages, number with a linter rule). A message is (severity, rule, module
    file name, full text). The full text includes the location line when there is one."""
    lines = text.splitlines()
    messages, with_rule = [], 0
    for i, line in enumerate(lines):
        m = MESSAGE.match(line)
        if not m:
            continue
        severity, rule = m.group(1).replace("_", " "), m.group(2)
        if not rule and severity not in ("CRITICAL WARNING", "ERROR"):
            continue
        full, module = line, ""
        where = LOCATION.search(lines[i + 1]) if i + 1 < len(lines) else None
        if where:
            full += "\n" + lines[i + 1]
            module = re.split(r"[\\/]", where.group(1))[-1]
        with_rule += 1 if rule else 0
        messages.append((severity, rule, module, full))
    return messages, with_rule


def check_log(log_path):
    """Compare the linter messages of a log with KNOWN. Return the exit code."""
    with open(log_path, encoding="utf-8", errors="replace") as f:
        text = f.read()
    messages, parsed = parse_messages(text)

    counts = [0] * len(KNOWN)
    new = []
    for severity, rule, module, full in messages:
        for i, (known_rule, known_module, part, maximum, _) in enumerate(KNOWN):
            if (severity not in ("CRITICAL WARNING", "ERROR") and rule == known_rule
                    and module == known_module and part in full):
                counts[i] += 1
                if counts[i] > maximum:
                    new.append(full)
                break
        else:
            new.append(full)

    problems = []
    if "RTL Linter Report" not in text:
        problems.append("no 'RTL Linter Report' in the log, the linter did not finish")
    total = TOTAL.search(text)
    if not total:
        problems.append("no 'Total of N linter message(s)' line in the log")
    elif int(total.group(1)) != parsed:
        problems.append(f"the linter reports {total.group(1)} messages, {parsed} were parsed")

    print("\nKnown messages (count / maximum):")
    for count, (rule, module, part, maximum, reason) in zip(counts, KNOWN):
        if count:
            print(f"  {rule:<10} {module:<26} {part.strip(chr(39)):<20} {count} / {maximum}  {reason}")
    if new or problems:
        print("\n" + "!" * 70)
        for problem in problems:
            print(f"!! {problem}")
        for full in new:
            print("!! NEW " + full.replace("\n", "\n!!     "))
        print("!" * 70)
    gone = [f"{rule} {part.strip(chr(39))}" for count, (rule, _, part, _, _) in zip(counts, KNOWN) if not count]
    if gone:
        print("Known but not seen this time: " + ", ".join(gone))

    if new or problems:
        print(f"{len(new)} new or increased, {len(problems)} log problems. "
              "Fix it, or add it to KNOWN in run_lint.py with a reason (critical warnings and errors are never known).")
        return 1
    print("\nOK: every linter message is known.")
    return 0


def main():
    args = sys.argv[1:]
    if "-h" in args or "--help" in args:
        print(__doc__)
        return
    if args:
        if len(args) != 2 or args[0] != "--log":
            sys.exit("usage: run_lint.py [--log FILE]")
        if not os.path.isfile(args[1]):
            sys.exit(f"Log not found: {args[1]}")
        print_summary(args[1])
        sys.exit(check_log(args[1]))
    vivado = find_vivado()
    if not vivado:
        sys.exit("Vivado not found. Put its bin folder on PATH or set XILINX_VIVADO.")
    print(f"Vivado: {vivado}")
    print(f"Linting the synthesis sources, about 2 minutes. Log: {LOG}")
    code = run_vivado(vivado, LOG, TCL)
    log_path = os.path.join(REPO, LOG)
    if code != 0:
        print(f"Vivado failed (exit {code}). Last lines of {LOG}:")
        if os.path.isfile(log_path):
            with open(log_path, encoding="utf-8", errors="replace") as f:
                print("".join(f.readlines()[-20:]))
        sys.exit(1)
    print_summary(log_path)
    sys.exit(check_log(log_path))


if __name__ == "__main__":
    main()
