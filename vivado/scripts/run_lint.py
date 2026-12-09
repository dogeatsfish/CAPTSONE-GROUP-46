#!/usr/bin/env python3
"""Vivado's RTL linter on the synthesis sources (runs run_lint.tcl).

    python vivado/scripts/run_lint.py

The same command works in Git Bash, PowerShell, cmd, Linux and WSL, from any
folder (use python3 where python is not found). It finds Vivado on PATH, then
in XILINX_VIVADO, then in the usual install folders (newest version), writes
vivado/lint.log and prints the linter's summary. vivado/README.md, section 4,
lists the known messages.
"""

import glob
import os
import re
import shutil
import subprocess
import sys

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
LOG = os.path.join("vivado", "lint.log")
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
    run = subprocess.run(
        [vivado, "-mode", "batch", "-nojournal", "-notrace",
         "-log", LOG, "-source", TCL],
        cwd=REPO, stdout=subprocess.DEVNULL)
    log_path = os.path.join(REPO, LOG)
    if run.returncode != 0:
        print(f"Vivado failed (exit {run.returncode}). Last lines of {LOG}:")
        if os.path.isfile(log_path):
            with open(log_path, encoding="utf-8", errors="replace") as f:
                print("".join(f.readlines()[-20:]))
        sys.exit(1)
    print_summary(log_path)


if __name__ == "__main__":
    main()
