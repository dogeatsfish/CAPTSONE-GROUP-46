#!/usr/bin/env python3
"""Vivado's RTL linter on the synthesis sources (runs run_lint.tcl).

    python vivado/scripts/run_lint.py

The same command works in Git Bash, PowerShell, cmd, Linux and WSL, from any
folder (use python3 where python is not found). It finds Vivado on PATH, then
in XILINX_VIVADO, then in the usual install folders (newest version), writes
vivado/build/lint.log and prints the linter's summary. Everything Vivado
generates goes to vivado/build/ (gitignored). vivado/README.md, section 4,
lists the known messages.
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
    print("Known messages and why each is accepted: vivado/README.md, section 4.")


def main():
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


if __name__ == "__main__":
    main()
