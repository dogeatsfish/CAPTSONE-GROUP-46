#!/usr/bin/env python3
"""Run the testbenches on Vivado xsim or on Verilator.

    python verif/run_tb.py                          all benches, xsim, summary table, then
                                                  integration and board_mirror again with the
                                                  real Xilinx primitives (_synth rows)
    python verif/run_tb.py --no-synth               the same without the _synth rows
    python verif/run_tb.py --sim verilator          same on Verilator
    python verif/run_tb.py parser order_book        only these benches
    python verif/run_tb.py --quick -j 2 +SEED=42    skip slow benches; 2 at once;
                                                  a +plusarg goes to every bench
    python verif/run_tb.py -q                       no failure excerpts
    python verif/run_tb.py parser -v                also stream the simulator output
    python verif/run_tb.py parser --gui             xsim waveform window (xsim only)
    python verif/run_tb.py --synth integration      this bench with the real Xilinx primitives (xsim)
    python verif/run_tb.py --lint                   Verilator lint of every bench, no build,
                                                  fails on any warning
    python verif/run_tb.py --seeds 1 20             seed sweep of the random benches (-j sets
                                                  how many seeds run at once on Verilator)
    python verif/run_tb.py --random-seeds 3         3 random seeds per random bench, printed for replay
    python verif/run_tb.py --sim verilator --random-seeds 16 -j 4
                                                  16 seeds, 4 runs at once (Verilator only)
    python verif/run_tb.py --sim verilator --coverage   line and branch coverage of rtl/
                                                  (Verilator only)
    python verif/run_tb.py --sim verilator --coverage-kinds line,expr,toggle
                                                  also expression and port toggle coverage
                                                  (a measurement, slower build and run)
    python verif/run_tb.py --clean                  empty verif/build (keeps the caches)
    python verif/run_tb.py --clean-all              also delete the WSL caches (next run
                                                  rebuilds every simulator, minutes)
    python verif/run_tb.py --list                   bench names

The same command works in Git Bash, PowerShell, cmd, Linux and WSL, from any
folder (use python3 where python is not found).

Everything generated goes under verif/build/ (gitignored):
    xsim/<bench>/            xsim work dir (one fresh dir per run)
    verilator/<bench>/       Verilator work dir (obj/ inside is kept, so a rerun
                             without source changes only relinks)
    logs/<sim>/<bench>.log   simulator output of the last run
    replay/replay_*.hex      stimulus for the replay bench
    tools/                   board_mirror.py binaries
    crv/<sim>/<bench>/       seed-sweep work dirs
    coverage/                --coverage output: dat/<bench>.dat, merged.dat,
                             merged.info, annotated/, summary.txt, unhit.txt
                             (expr and toggle kinds add summary_expr.txt,
                             summary_toggle.txt, unhit_expr.txt, unhit_toggle.txt)

The benches, their top modules and the slow/random ones are listed in
verif/tools/benches.txt; their source lists are in verif/filelists/<bench>.f.

A bench passes when it prints "<name> : N checks, M failures" with N above 0 and
M = 0, and the log has no "[SVA-FAIL]" and no "Assertion failed" line. No summary
line is a failure, and so is a summary of 0 checks. With --coverage, an incomplete
coverage report fails the run. Exit code 0 only if everything passed, 1 on a
failure, 2 on bad usage.

Verilator only exists inside WSL on the Windows laptop: on Windows,
--sim verilator re-runs this script in WSL (env WSL_DISTRO picks the distro,
otherwise the first one with Verilator 5.054 or newer is used).

Verilator object files go to ~/.cache/commontrader-verilator/<bench> on a Windows
drive. --coverage builds use ~/.cache/commontrader-verilator-cov/<bench> instead,
and --coverage-kinds with expr or toggle uses ~/.cache/commontrader-verilator-covx/<bench>.
The env var CT_VERILATOR_OBJ (an absolute path) overrides that root for any run.
"""

import argparse
import glob
import os
import random
import re
import shutil
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from concurrent.futures import TimeoutError as FutureTimeout

REPO = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
IS_WIN = os.name == "nt"

BUILD = "verif/build"
COV_DIR = os.path.join(REPO, "verif", "build", "coverage")
MAX_JOBS = 4
MIN_VERILATOR = (5, 54)          # Verilator 5.054

# Extra run-time arguments for one Verilator bench.
#   clk_rst_gen: Verilator has no X, and two reset flops of this bench have no
#   initial value. The bench needs them to start NONZERO (xsim starts them at X).
#   "+verilator+rand+reset+1" starts every uninitialised flop at all ones, so the
#   bench passes whatever the seed is. ("+rand+reset+2", random values, passes for
#   some seeds only.)
VERILATOR_EXTRA_ARGS = {
    "clk_rst_gen": ["+verilator+rand+reset+1"],
}

# Verilator benches whose run phase is long: launched first with -j, so they
# overlap everything else (after BENCH_SLOW).
VERILATOR_LONG_RUN = ["board_mirror", "clk_rst_gen"]

# A full xsim run also runs these with the real Xilinx primitives. Such a run is named
# bench + suffix, so it has its own row, log and work folder.
SYNTH_BENCHES = ["integration", "board_mirror"]
SYNTH_SUFFIX = "_synth"

# Where to look for the Xilinx tools when they are not on PATH (newest wins).
XBIN_GLOBS = [
    "C:/AMDDesignTools/*/Vivado/bin",
    "C:/Xilinx/Vivado/*/bin",
    "C:/Xilinx/*/Vivado/bin",
    "/tools/Xilinx/Vivado/*/bin",
    "/tools/Xilinx/*/Vivado/bin",
    "/opt/Xilinx/Vivado/*/bin",
    "/opt/Xilinx/*/Vivado/bin",
]

SUMMARY_RE = re.compile(r"(\d+) checks, (\d+) failures")
SVA_FAIL_RE = re.compile(r"\[SVA-FAIL\]|Assertion failed")
SVA_COVER_RE = re.compile(r"\[SVA-COVER\]\s+(\S+)\s+(\w+)\s+(\d+)")
SVA_DIR = os.path.join(REPO, "verif", "tb", "sva")
LINT_WARN_RE = re.compile(r"^%Warning-(\w+): (.*)$", re.M)
LINT_WAIVERS = "verif/verilator_waivers.vlt"     # relative to the repo, the cwd of --lint
LINT_ERROR_RE = re.compile(r"^%Error.*$", re.M)
NO_CHECKS_NOTE = "no checks ran"
PROGRESS_SECONDS = 60            # a seed sweep prints a progress line this often
SEEDS_SHOWN = 8                  # longer seed lists that are not a range are not repeated
EXCERPT_RE = re.compile(r"\[FAIL\]|\[SVA-FAIL\]|Assertion failed")
COV_TOTAL_RE = re.compile(r"coverage total: ([0-9.]+%)")

_procs = set()                   # running child processes, stopped on Ctrl-C
_procs_lock = threading.Lock()
_print_lock = threading.Lock()


def say(text=""):
    with _print_lock:
        print(text)
        sys.stdout.flush()


#------------------------------------------------------------------------------
# What failed, in one line, and on the GitHub run page
#------------------------------------------------------------------------------

ERROR_LINE_RE = re.compile(r"%Fatal|%Error|\[FAIL\]|\[SVA-FAIL\]|RESULT: TIMEOUT")
ERROR_LINE_MAX = 160             # characters of a log line shown as the error
GH_NOTES_MAX = 10                # error notes per step, GitHub shows no more


def first_error(text):
    """The first line of a log that says what went wrong, squeezed and shortened, or ''."""
    for ln in text.splitlines():
        if ERROR_LINE_RE.search(ln):
            ln = re.sub(r"^\s*\[\d+\]\s*", "", ln)      # Verilator's simulation time in front
            return " ".join(ln.split())[:ERROR_LINE_MAX]
    return ""


def gh_error(title, message, path=None, line=None):
    """An error note at the top of the GitHub run page. Does nothing outside GitHub Actions."""
    if os.environ.get("GITHUB_ACTIONS") != "true":
        return

    def esc(text, prop=False):           # the note format escapes these characters
        text = text.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
        return text.replace(":", "%3A").replace(",", "%2C") if prop else text
    where = ",file=%s" % esc(path, True) if path else ""
    where += ",line=%s" % line if path and line else ""
    say("::error title=%s%s::%s" % (esc(title, True), where, esc(message)))


def gh_summary(lines):
    """Markdown lines added to the job summary on the GitHub run page. Nothing outside it."""
    path = os.environ.get("GITHUB_STEP_SUMMARY")
    if not path:
        return
    with open(path, "a", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n\n")


def md_cell(text):
    """Text safe inside a Markdown table cell."""
    return text.replace("|", "\\|").replace("\n", " ")


_color = False                   # ANSI colour on, set by setup_color()


def setup_color():
    """Colour only on a terminal, never when piped or when NO_COLOR is set."""
    global _color
    _color = bool(sys.stdout.isatty() and not os.environ.get("NO_COLOR")
                  and os.environ.get("TERM") != "dumb")
    if _color and IS_WIN:
        os.system("")                # switches the Windows console to ANSI mode


def paint(text, code):
    """Wrap text in an ANSI colour (32 green, 31 red, 90 grey) when colour is on."""
    return "\033[%sm%s\033[0m" % (code, text) if _color else text


def fmt_time(secs):
    """38s under a minute, m:ss above."""
    secs = int(secs)
    return "%ds" % secs if secs < 60 else "%d:%02d" % (secs // 60, secs % 60)


def fmt_num(n):
    """Thousands separators for numbers, other values (such as -) unchanged."""
    return "{:,}".format(n) if isinstance(n, int) else str(n)


#------------------------------------------------------------------------------
# Manifest (verif/tools/benches.txt, also read by vivado/scripts/create_sim_sets.tcl)
#------------------------------------------------------------------------------

def read_manifest():
    path = os.path.join(REPO, "verif", "tools", "benches.txt")
    with open(path, encoding="utf-8", errors="replace") as f:
        text = re.sub(r"#[^\n]*", "", f.read())          # drop comments

    def block(name):
        m = re.search(name + r"=\(([^)]*)\)", text)
        if not m:
            sys.exit("verif/tools/benches.txt: no %s=( ... ) block found" % name)
        return m.group(1)

    top = dict(re.findall(r'\[(\w+)\]\s*=\s*"([^"]+)"', block("BENCH_TOP")))
    order = block("BENCH_ORDER").split()
    slow = block("BENCH_SLOW").split()
    crv = block("BENCH_CRV").split()
    return top, order, slow, crv


#------------------------------------------------------------------------------
# Work dirs and the "verif" link inside them
#------------------------------------------------------------------------------
# Testbenches open files like "verif/board_mirror/frames.hex" relative to the
# simulator's cwd, but the simulators must run inside their own work dir (see the
# xsim notes below). So each work dir holds a link "verif" to the real verif/.
# Deleting a work dir must never follow that link and delete the real verif/.

def remove_link(link):
    """Remove the link (junction or symlink) itself, never what it points to.

    Raises RuntimeError if it is still there afterwards."""
    if not os.path.lexists(link):
        return
    # unlink removes a symlink (and a WSL symlink); rmdir removes a Windows
    # junction. rmdir on a real non-empty folder fails, so neither can delete
    # contents.
    for remove in (os.unlink, os.rmdir):
        try:
            remove(link)
            break
        except OSError:
            pass
    if os.path.lexists(link):
        raise RuntimeError("refusing to go on: could not remove the link %s "
                           "(delete it by hand, then run again)" % link)


def _force_remove(func, path, exc_info):
    """rmtree error handler: clear a read-only flag and retry once."""
    try:
        os.chmod(path, 0o700)
        func(path)
    except OSError:
        raise exc_info[1]


def remove_workdir(path):
    """Delete a work dir: first its "verif" link, then the folder."""
    if not os.path.lexists(path):
        return
    remove_link(os.path.join(path, "verif"))
    for attempt in range(5):             # WSL can hold a folder for a moment
        try:
            shutil.rmtree(path, onerror=_force_remove)
            return
        except PermissionError:
            if attempt == 4:
                raise
            time.sleep(2)


def make_verif_link(workdir, target):
    """Create workdir/verif pointing at the real verif/ folder."""
    link = os.path.join(workdir, "verif")
    if IS_WIN:
        # NTFS junction: needs no special privilege (a symlink would).
        try:
            import _winapi
            _winapi.CreateJunction(os.path.abspath(target), os.path.abspath(link))
        except (ImportError, OSError, AttributeError):
            subprocess.check_call(["cmd", "/c", "mklink", "/J", os.path.abspath(link),
                                   os.path.abspath(target)], stdout=subprocess.DEVNULL)
    else:
        os.symlink(os.path.relpath(target, workdir), link)


def link_is_good(link, target):
    try:
        return os.path.samefile(link, target)
    except OSError:
        return False


def fresh_workdir(path):
    remove_workdir(path)
    os.makedirs(path)
    make_verif_link(path, os.path.join(REPO, "verif"))


def keep_workdir(path):
    """Work dir that is reused between runs (Verilator, keeps obj/)."""
    os.makedirs(path, exist_ok=True)
    link = os.path.join(path, "verif")
    target = os.path.join(REPO, "verif")
    if os.path.lexists(link) and not link_is_good(link, target):
        remove_link(link)
    if not os.path.lexists(link):
        make_verif_link(path, target)


KEEP_IN_BUILD = ("wsl_distro.txt",)    # remembered WSL distro, cheap and useful


def wsl_cache_dirs():
    """All Verilator caches in ~/.cache of this (WSL or Linux) side, mutation cache included."""
    return sorted(glob.glob(os.path.expanduser("~/.cache/commontrader-verilator*")))


def clean_build(dry=False):
    """Empty verif/build except KEEP_IN_BUILD. Never follows a work dir's verif link."""
    build = os.path.join(REPO, "verif", "build")
    if not os.path.lexists(build):
        print("verif/build does not exist, nothing to clean")
        return
    # Every work dir loses its "verif" link first.
    for pattern in ("xsim/*", "verilator/*", "crv/*/*"):
        for wd in glob.glob(os.path.join(build, *pattern.split("/"))):
            if os.path.isdir(wd):
                if dry:
                    print("would remove work dir " + wd)
                else:
                    remove_workdir(wd)
    for name in sorted(os.listdir(build)):
        if name in KEEP_IN_BUILD:
            continue
        path = os.path.join(build, name)
        if dry:
            print("would remove " + path)
        elif os.path.islink(path) or not os.path.isdir(path):
            os.unlink(path)
        else:
            shutil.rmtree(path, onerror=_force_remove)
    print("%s verif/build (kept: %s)" % ("would empty" if dry else "emptied",
                                         ", ".join(KEEP_IN_BUILD)))


def clean_caches(dry=False):
    """Delete the Verilator caches of this side. The next Verilator run rebuilds everything."""
    dirs = wsl_cache_dirs()
    if not dirs:
        print("no ~/.cache/commontrader-verilator* folders here")
    for cache in dirs:
        if dry:
            print("would remove " + cache)
        else:
            shutil.rmtree(cache, onerror=_force_remove)
            print("removed " + cache)


#------------------------------------------------------------------------------
# Running tools
#------------------------------------------------------------------------------

def run_step(cmd, cwd, logf, verbose=False, tag="", env=None):
    """Run one tool, send its output to the log (and the terminal with -v)."""
    # With several benches at once, a freshly linked binary can be "text file
    # busy" for a moment (another thread's fork still holds it): retry.
    for attempt in range(20):
        try:
            p = subprocess.Popen(cmd, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                 universal_newlines=True, encoding="utf-8",
                                 errors="replace")
            break
        except OSError as e:
            if e.errno != 26 or attempt == 19:
                raise
            time.sleep(0.5)
    with _procs_lock:
        _procs.add(p)
    try:
        for line in p.stdout:
            logf.write(line)
            if verbose:
                say(tag + line.rstrip("\n"))
        p.wait()
    finally:
        with _procs_lock:
            _procs.discard(p)
    logf.flush()
    return p.returncode


def stop_children():
    with _procs_lock:
        procs = list(_procs)
    for p in procs:
        try:
            p.terminate()
        except OSError:
            pass


def version_key(path):
    return [int(n) for n in re.findall(r"\d+", path)]


def find_xilinx_tool(name):
    """xvlog, xelab, xsim, xcrg: PATH, then XILINX_VIVADO, then the install folders."""
    exe = name + ".bat" if IS_WIN else name      # .bat first: Git Bash also has a bare script
    found = shutil.which(exe) or shutil.which(name)
    if found:
        return found
    home = os.environ.get("XILINX_VIVADO")
    if home and os.path.isfile(os.path.join(home, "bin", exe)):
        return os.path.join(home, "bin", exe)
    cands = [p for g in XBIN_GLOBS for p in glob.glob(g + "/" + exe)]
    if cands:
        return os.path.normpath(max(cands, key=version_key))
    sys.exit("error: %s not found. Put Vivado's bin folder on PATH or set XILINX_VIVADO." % name)


def read_filelist(bench):
    path = os.path.join(REPO, "verif", "filelists", bench + ".f")
    with open(path, encoding="utf-8", errors="replace") as f:
        return [ln.strip() for ln in f]


def rel_to_root(workdir):
    return os.path.relpath(REPO, os.path.abspath(workdir)).replace("\\", "/")


#------------------------------------------------------------------------------
# Result of one bench: log parsing (kept free of any file or process)
#------------------------------------------------------------------------------

def parse_log(text):
    """Return (status, checks, fails, note) from simulator output.

    status is PASS, FAIL or NOSUM (no summary line). A bench that ran no checks fails."""
    sums = SUMMARY_RE.findall(text)
    if not sums:
        return "NOSUM", "?", "?", ""
    checks, fails = int(sums[-1][0]), int(sums[-1][1])
    lines = text.splitlines()
    sva_f = sum(1 for ln in lines if SVA_FAIL_RE.search(ln))
    cov = [ln for ln in lines if "[SVA-COVER]" in ln]
    hit = 0
    for ln in cov:
        try:
            if float(ln.split()[-1]) > 0:
                hit += 1
        except ValueError:
            pass
    note = "cover SVA %d/%d" % (hit, len(cov)) if cov else ""
    fails += sva_f
    if fails == 0 and checks == 0:
        return "FAIL", checks, 1, NO_CHECKS_NOTE
    if fails == 0:
        return "PASS", checks, 0, note
    if sva_f:
        note = "%d SVA failures" % sva_f
    return "FAIL", checks, fails, note


def read_text(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return ""


def log_path(sim, bench):
    return os.path.join(REPO, "verif", "build", "logs", sim, bench + ".log")


#------------------------------------------------------------------------------
# Verilator: finding it, building, running
#------------------------------------------------------------------------------

_solver_cache = []


def verilator_version(exe):
    try:
        out = subprocess.check_output([exe, "--version"], universal_newlines=True,
                                      stderr=subprocess.STDOUT)
    except (OSError, subprocess.CalledProcessError):
        return None
    m = re.search(r"Verilator (\d+)\.(\d+)", out)
    return (int(m.group(1)), int(m.group(2))) if m else None


def find_verilator():
    """Path of a Verilator >= 5.054, or None. env VERILATOR, PATH, ~/verilator-*."""
    cands = []
    env = os.environ.get("VERILATOR")
    if env:
        cands.append(env)
    on_path = shutil.which("verilator")
    if on_path:
        cands.append(on_path)
    home = glob.glob(os.path.expanduser("~/verilator-*/bin/verilator"))
    cands += sorted(home, key=version_key, reverse=True)
    for c in cands:
        v = verilator_version(c)
        if v and v >= MIN_VERILATOR:
            return c
    return None


def verilator_solver():
    """(env dict, extra args, warning) for the random benches."""
    if _solver_cache:
        return _solver_cache[0]
    if os.environ.get("VERILATOR_SOLVER"):
        res = ({}, [], None)
    else:
        exe = (shutil.which("dv-solve-smt2")
               or os.path.expanduser("~/z3venv/bin/dv-solve-smt2"))
        if exe and os.path.isfile(exe):
            res = ({"VERILATOR_SOLVER": exe}, ["+verilator+rand+sampler+solver"], None)
        else:
            res = ({}, [], "warning: dv-solve-smt2 not found; the random benches use "
                           "Verilator's default z3 and are slow (minutes).")
    _solver_cache.append(res)
    return res[0], res[1], res[2]


COV_OBJ_ROOT = "~/.cache/commontrader-verilator-cov"
COVX_OBJ_ROOT = "~/.cache/commontrader-verilator-covx"     # expr and toggle builds
COV_KINDS = ("line", "expr", "toggle")
TOGGLE_MAX_WIDTH = 640                       # bits, the widest rtl/ port (portfolio_state_t)
COVX_SKIP = ["board_mirror"]                 # slow, adds no rtl/ coverage the others lack


def verilator_objdir(bench, coverage=False, kinds=("line",)):
    # env CT_VERILATOR_OBJ picks the root of the object dirs (one dir per bench
    # inside). Coverage builds have their own root so the normal cache stays warm.
    # Builds with expr or toggle coverage have a third root, so they never evict
    # the default coverage build.
    cov_root = COVX_OBJ_ROOT if set(kinds) - {"line"} else COV_OBJ_ROOT
    root = os.environ.get("CT_VERILATOR_OBJ") or (cov_root if coverage else "")
    if root:
        return os.path.join(os.path.expanduser(root), bench)
    # On a Windows drive (/mnt/c/...) make is slow and unreliable, so the
    # object files go to the Linux home instead.
    if re.match(r"^/mnt/[a-z]/", REPO):
        return os.path.expanduser("~/.cache/commontrader-verilator/" + bench)
    return "verif/build/verilator/%s/obj" % bench


def verilator_build(vexe, bench, top, cc_jobs, logf, verbose=False, tag="",
                    coverage=False, kinds=("line",)):
    objdir = verilator_objdir(bench, coverage, kinds)
    os.makedirs(os.path.join(REPO, objdir) if not os.path.isabs(objdir) else objdir,
                exist_ok=True)
    files = [ln for ln in read_filelist(bench) if ln and not ln.startswith("#")]
    cmd = [vexe, "--binary", "--timing", "--assert", "-sv", "-Wno-fatal",
           "--timescale", "1ns/1ps", "-j", str(cc_jobs), "--top-module", top,
           "-Mdir", objdir, "-o", "sim_" + bench]
    if coverage:                     # line and branch blocks plus SVA cover points
        cmd += ["--coverage-line", "--coverage-user"]
        if "expr" in kinds:          # expression terms
            cmd += ["--coverage-expr"]
        if "toggle" in kinds:        # every signal bit, both edges
            # The widest rtl/ port is 640 bits (portfolio_state_t). Wider signals (the 10240-bit book
            # store, bench buffers) are left out, they cost build and run time.
            cmd += ["--coverage-toggle", "--coverage-max-width", str(TOGGLE_MAX_WIDTH)]
    cmd += files
    logf.write("--- verilator ---\n")
    env = dict(os.environ)
    env.update(verilator_solver()[0])
    rc = run_step(cmd, REPO, logf, verbose, tag, env)
    exe = os.path.join(objdir, "sim_" + bench)
    if not os.path.isabs(exe):
        exe = os.path.join(REPO, exe)
    return rc, exe


def verilator_run_cmd(exe, bench, plusargs):
    cmd = [exe, "+verilator+error+limit+100000"]
    cmd += VERILATOR_EXTRA_ARGS.get(bench, [])
    return cmd + list(plusargs)


#------------------------------------------------------------------------------
# xsim: building and running
#------------------------------------------------------------------------------
# Four xsim quirks this code works around (Vivado 2025.2):
#   * "xsim -testplusarg NAME=value" breaks xsim's command line parser on the
#     "=". The same arguments in a -f response file (one token per line) work.
#   * "-work name=<dir>" is ignored; only the name-only "-work work" works and the
#     library always lands in ./xsim.dir of the current folder. So every bench
#     runs inside its own fresh work dir.
#   * xelab takes the top as a positional argument; there is no -top flag.
#   * "xsim --xsimdir" is ignored too, so xsim also runs inside the work dir.
#     Testbenches open "verif/..." paths, hence the "verif" link in the work dir.

class Xsim:
    def __init__(self, synth):
        self.xvlog = find_xilinx_tool("xvlog")
        self.xelab = find_xilinx_tool("xelab")
        self.xsim = find_xilinx_tool("xsim")
        self.synth = synth
        glbl = os.path.normpath(os.path.join(
            os.path.dirname(self.xvlog), "..", "data", "verilog", "src", "glbl.v"))
        self.glbl = glbl if os.path.isfile(glbl) else None
        self.no_glbl = "error: glbl.v not found at %s" % glbl
        if synth and not self.glbl:
            sys.exit(self.no_glbl)

    def write_filelist(self, bench, wd):
        rel = rel_to_root(wd)
        with open(os.path.join(wd, "files.f"), "w") as f:
            for ln in read_filelist(bench):
                if ln and not ln.startswith("#") and not ln.startswith("/"):
                    ln = rel + "/" + ln
                f.write(ln + "\n")
        return rel

    def compile(self, bench, top, wd, logf, verbose=False, tag="", debug=False, synth=None):
        """xvlog + xelab inside wd. Returns the first non-zero exit code, else 0.

        synth None means self.synth."""
        if synth is None:
            synth = self.synth
        if synth and not self.glbl:          # an exception, a bench may run in a worker thread
            raise RuntimeError(self.no_glbl)
        rel = self.write_filelist(bench, wd)
        snap = top + "_snap"
        xvlog = [self.xvlog, "-sv", "-work", "work", "-i", rel + "/rtl/common",
                 "-f", "files.f"]
        xelab = [self.xelab, "--timescale", "1ns/1ps", "-s", snap, "work." + top]
        if synth:
            # The real MMCM model needs Xilinx's glbl module (global set/reset).
            xvlog += ["-d", "SYNTHESIS", "-d", "SIM_PRIMITIVES", self.glbl]
            xelab += ["work.glbl", "-L", "unisims_ver", "-L", "unimacro_ver",
                      "-L", "secureip"]
        if debug:
            xelab += ["--debug", "typical"]
        logf.write("--- xvlog ---\n")
        rc = run_step(xvlog + ["-log", "xvlog.log"], wd, logf, verbose, tag)
        if rc:
            return rc
        logf.write("--- xelab ---\n")
        return run_step(xelab + ["-log", "xelab.log"], wd, logf, verbose, tag)

    def run(self, top, wd, tokens, logf, verbose=False, tag="", log_name="xsim.log",
            extra=None):
        """xsim on the snapshot; tokens are xsim response-file lines."""
        with open(os.path.join(wd, "xsim_args.f"), "w") as f:
            f.write("\n".join(tokens) + "\n")
        logf.write("--- xsim ---\n")
        cmd = [self.xsim, top + "_snap", "-f", "xsim_args.f", "-log", log_name]
        return run_step(cmd, wd, logf, verbose, tag)


def plusarg_tokens(plusargs):
    toks = []
    for a in plusargs:
        toks += ["-testplusarg", a.lstrip("+")]
    return toks


#------------------------------------------------------------------------------
# One bench
#------------------------------------------------------------------------------

class Result(object):
    def __init__(self, status, checks="-", fails="-", note="", secs=0, pre=""):
        self.status, self.checks, self.fails = status, checks, fails
        self.note, self.secs, self.pre = note, secs, pre


def run_bench(name, ctx):
    t0 = time.time()
    pre = ""
    logp = log_path(ctx.sim, name)
    os.makedirs(os.path.dirname(logp), exist_ok=True)
    tag = "[%s] " % name if ctx.jobs > 1 else ""
    rc = 0
    try:
        with open(logp, "w", encoding="utf-8") as logf:
            if name == "replay":
                os.makedirs(os.path.join(REPO, "verif", "build", "replay"), exist_ok=True)
                p = subprocess.run(
                    [sys.executable, "verif/tools/csv_to_itch.py", "--events", "400",
                     "--out", "verif/build/replay/replay"], cwd=REPO,
                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                    universal_newlines=True, encoding="utf-8", errors="replace")
                pre = p.stdout.rstrip("\n")
                logf.write(p.stdout)
                if p.returncode:                 # pre is shown only for this failure
                    return Result("ERROR", secs=int(time.time() - t0), pre=pre)
            if ctx.sim == "xsim":
                rc = bench_xsim(name, ctx, logf, tag)
            else:
                rc = bench_verilator(name, ctx, logf, tag)
    except Exception as e:                       # never let one bench kill the run
        with open(logp, "a", encoding="utf-8") as logf:
            logf.write("\nrun_tb.py: %s: %s\n" % (type(e).__name__, e))
        return Result("ERROR", secs=int(time.time() - t0))
    secs = int(time.time() - t0)
    if rc is None:                               # build failed
        return Result("ERROR", secs=secs)
    status, c, f, note = parse_log(read_text(logp))
    if rc != 0:
        if status == "NOSUM":
            return Result("ERROR", secs=secs)
        if status == "PASS":                     # clean summary but bad exit code
            status, f, note = "FAIL", 1, "exit code %d" % rc
    return Result(status, c, f, note, secs)


def bench_xsim(name, ctx, logf, tag):
    """Returns None on a build failure, else the xsim exit code."""
    synth = name.endswith(SYNTH_SUFFIX)
    bench = name[:-len(SYNTH_SUFFIX)] if synth else name
    top = ctx.top[bench]
    wd = os.path.join(REPO, "verif", "build", "xsim", name)
    fresh_workdir(wd)
    x = ctx.xsim
    if x.compile(bench, top, wd, logf, ctx.verbose, tag, synth=True if synth else None):
        return None
    return x.run(top, wd, plusarg_tokens(ctx.plusargs) + ["-runall"], logf,
                 ctx.verbose, tag)


def bench_verilator(name, ctx, logf, tag):
    top = ctx.top[name]
    wd = os.path.join(REPO, "verif", "build", "verilator", name)
    keep_workdir(wd)
    rc, exe = verilator_build(ctx.vexe, name, top, ctx.cc_jobs, logf, ctx.verbose, tag,
                              ctx.coverage, ctx.cov_kinds)
    if rc:
        return None
    dat = os.path.join(wd, "coverage.dat")       # the --binary main writes it into the cwd
    saved = os.path.join(COV_DIR, "dat", name + ".dat")
    if ctx.coverage:
        for stale in (dat, saved):
            if os.path.lexists(stale):
                os.remove(stale)
    plus = list(ctx.plusargs)
    if name in ctx.crv:
        plus = verilator_solver()[1] + plus
    logf.write("--- run ---\n")
    env = dict(os.environ)
    env.update(verilator_solver()[0] if name in ctx.crv else {})
    rc = run_step(verilator_run_cmd(exe, name, plus), wd, logf, ctx.verbose, tag, env)
    if ctx.coverage and os.path.isfile(dat):
        os.makedirs(os.path.dirname(saved), exist_ok=True)
        shutil.move(dat, saved)
    elif ctx.coverage:
        logf.write("run_tb.py: no coverage.dat written\n")
    return rc


#------------------------------------------------------------------------------
# Table
#------------------------------------------------------------------------------

ROW = "  %-*s %9s %7s %7s   %s"          # bench, checks, fails, time, result
NAME_MIN = 16


def table_rule(width):
    return paint("  " + "-" * (width + 40), 90)


def result_text(name, res):
    """Plain result words and note, and the colour code of the result word."""
    if res.status == "PASS":
        word, code = "pass", 32
    elif res.status == "FAIL":
        word, code = "FAIL", 31
    else:
        word, code = {"ERROR": "build/run error", "NOSUM": "no summary line",
                      "LOST": "no result"}[res.status], 31
        if res.pre:
            word = "generator error"
    return word, code


def report(name, res, quiet, sim, width):
    """Print one table row. Returns (checks, fails, ok)."""
    word, code = result_text(name, res)
    cell = paint(word, code) + ("   " + paint(res.note, 90) if res.note else "")
    say(ROW % (width, name, fmt_num(res.checks), fmt_num(res.fails),
               fmt_time(res.secs), cell))
    if res.status in ("ERROR", "NOSUM", "LOST"):
        return 0, 1, False
    return res.checks, res.fails, res.status == "PASS"


def report_failure(name, res, quiet, sim):
    """Print the failure block of one bench: result, log path, then an excerpt."""
    word, _ = result_text(name, res)
    say("  %s: %s%s" % (name, paint(word, 31), ", " + res.note if res.note else ""))
    say("      log: verif/build/logs/%s/%s.log" % (sim, name))
    if res.pre:
        for ln in res.pre.splitlines():
            say("      " + ln)
    if quiet:
        return
    logtext = read_text(log_path(sim, name))
    if res.pre:
        lines = []                       # the generator report is the excerpt
    elif res.status in ("ERROR", "NOSUM"):   # a crash or timeout shows at the end of the log
        lines = logtext.splitlines()[-15:]
    elif res.status == "FAIL":
        lines = [ln for ln in logtext.splitlines() if EXCERPT_RE.search(ln)][:20]
    else:
        lines = []
    for ln in lines:
        say("      " + ln)


#------------------------------------------------------------------------------
# Regression
#------------------------------------------------------------------------------

class Ctx(object):
    pass


def need_verilator():
    """Path of a usable Verilator. Exits with what is needed when there is none."""
    vexe = find_verilator()
    if not vexe:
        sys.exit("error: Verilator %d.%03d or newer not found (env VERILATOR, PATH, "
                 "~/verilator-*/bin). See verif/README.md." % MIN_VERILATOR)
    return vexe


def make_ctx(args, top, crv):
    ctx = Ctx()
    ctx.sim, ctx.top, ctx.crv = args.sim, top, crv
    ctx.plusargs, ctx.verbose, ctx.jobs = args.plusargs, args.verbose, args.jobs
    ctx.xsim = ctx.vexe = None
    ctx.coverage = bool(getattr(args, "coverage", False))
    ctx.cov_kinds = tuple(getattr(args, "cov_kinds", ("line",)))
    ctx.cc_jobs = max(1, (os.cpu_count() or 2) // args.jobs)
    if args.sim == "xsim":
        ctx.xsim = Xsim(args.synth)
    else:
        ctx.vexe = need_verilator()
    return ctx


def sva_checkers():
    """{checker module: set of its cover names}, read from the SVA files."""
    out = {}
    for path in sorted(glob.glob(os.path.join(SVA_DIR, "*.sv"))):
        text = read_text(path)
        mod = re.search(r"^\s*module\s+(\w+)", text, re.M)
        names = set(re.findall(r"\[SVA-COVER\] %m (\w+)", text))
        if mod and names:
            out[mod.group(1)] = names
    return out


def sva_cover_misses(texts):
    """SVA cover points that no log hit, as "checker cover" strings.

    A cover line names the checker's instance, not its module. The set of cover names an
    instance prints tells which checker it is, so every instance of one checker adds up,
    in every bench. Only checkers bound in at least one of these benches count."""
    checkers = sva_checkers()
    hits = {}
    for text in texts:
        scopes = {}
        for scope, name, count in SVA_COVER_RE.findall(text):
            scopes.setdefault(scope, {})[name] = int(count)
        for scope, covers in scopes.items():
            mods = [m for m, names in checkers.items() if names == set(covers)]
            checker = mods[0] if len(mods) == 1 else scope   # no single match, keep the instance
            for name, count in covers.items():
                hits[(checker, name)] = hits.get((checker, name), 0) + count
    return sorted("%s %s" % key for key, count in hits.items() if count == 0)


def lint(args, top, order):
    """Verilator --lint-only on each bench with the build's flags. Fails on any warning.

    A cached build prints no warnings, so this is the one place that shows them all.
    LINT_WAIVERS waives the few warnings a bench causes in rtl/."""
    vexe = need_verilator()
    names = list(args.benches) or list(order)
    say("verilator lint, %d bench%s, no build" % (len(names), "" if len(names) == 1 else "es"))
    found = {}                                   # warning text -> benches that print it
    errors = []
    for b in names:
        files = [ln for ln in read_filelist(b) if ln and not ln.startswith("#")]
        cmd = [vexe, "--lint-only", "--timing", "--assert", "-sv", "-Wno-fatal",
               "--timescale", "1ns/1ps", "--top-module", top[b], LINT_WAIVERS] + files
        res = subprocess.run(cmd, cwd=REPO, capture_output=True, text=True, errors="replace")
        text = res.stdout + res.stderr
        for kind, msg in LINT_WARN_RE.findall(text):
            found.setdefault("%%Warning-%s: %s" % (kind, msg), []).append(b)
        if res.returncode:
            errors += ["%s: %s" % (b, ln) for ln in LINT_ERROR_RE.findall(text)] or ["%s: exit code %d" % (b, res.returncode)]
    for msg in sorted(found):
        say("  %s  (%s)" % (msg, ", ".join(found[msg])))
    for line in errors:
        say("  " + line)
    for msg in sorted(found)[:GH_NOTES_MAX]:     # on GitHub, a note at the line of each warning
        m = re.match(r"%Warning-(\w+): ([^:]+):(\d+):\d+: (.*)", msg)
        if m:
            gh_error("Verilator " + m.group(1), m.group(4), m.group(2), m.group(3))
        else:
            gh_error("Verilator warning", msg)
    for line in errors[:GH_NOTES_MAX]:
        gh_error("Verilator lint error", line)
    if found or errors:
        gh_summary(["**Verilator lint FAILED:** %d warnings, %d errors. The first ones are marked on their lines."
                    % (len(found), len(errors))])
        say(paint("FAILED", 31) + ": %d warning%s, %d error%s" % (len(found), "" if len(found) == 1 else "s",
                                                                len(errors), "" if len(errors) == 1 else "s"))
        return 1
    say(paint("PASSED", 32) + ": no warnings")
    return 0


def report_suite_on_github(sim, n, failed, misses):
    """A failed suite run on the GitHub run page: a note and a summary row per failed bench."""
    rows = ["**%s suite FAILED:** %d of %d benches failed" % (sim, len(failed), n), "",
            "| Bench | Result | First error | Log |", "| --- | --- | --- | --- |"]
    for nm, res in failed:
        err = first_error(read_text(log_path(sim, nm))) or res.note or "no error line in the log"
        word = result_text(nm, res)[0]
        rows.append("| %s | %s | %s | verif/build/logs/%s/%s.log |" % (nm, word, md_cell(err), sim, nm))
    for nm, res in failed[:GH_NOTES_MAX]:
        gh_error("%s: %s" % (nm, result_text(nm, res)[0]),
                 first_error(read_text(log_path(sim, nm))) or res.note or "see its log")
    if misses:
        rows += ["", "%d SVA cover points no bench hit: %s" % (len(misses), ", ".join(misses))]
        gh_error("SVA cover points no bench hit", ", ".join(misses))
    gh_summary(rows)


def regression(args, top, order, slow, crv):
    skipped = []
    no_synth = ""
    if args.benches:
        run_list = list(args.benches)            # named benches always run
    else:
        run_list = []
        for b in order:
            if args.quick and b in slow:
                skipped.append(b)
            else:
                run_list.append(b)
        if args.sim == "xsim" and not args.synth:
            synth_runs = [b + SYNTH_SUFFIX for b in SYNTH_BENCHES]
            if args.quick:
                skipped += synth_runs
            elif args.no_synth:
                no_synth = "--no-synth, not a full regression: skipped " + " ".join(synth_runs)
            else:
                run_list += synth_runs

    covx_skipped = []
    if not args.benches and set(args.cov_kinds) - {"line"}:
        covx_skipped = [b for b in COVX_SKIP if b in run_list]
        run_list = [b for b in run_list if b not in covx_skipped]

    args.jobs = max(1, min(args.jobs, len(run_list)))   # no idle workers
    ctx = make_ctx(args, top, crv)

    n = len(run_list)
    head = args.sim + (" (real Xilinx primitives)" if args.synth else "")
    head += ", %d bench%s" % (n, "" if n == 1 else "es")
    if args.jobs > 1:
        head += ", %d at a time, results at the end" % args.jobs
    say(head)
    if args.plusargs:
        say("plusargs: " + " ".join(args.plusargs))
    if skipped:
        say("quick run, skipping slow benches: " + " ".join(skipped))
    if no_synth:
        say(no_synth)
    if covx_skipped:
        say("expr/toggle coverage: skipping " + " ".join(covx_skipped)
            + " (name it on the command line to run it)")
    if args.sim == "verilator" and any(b in crv for b in run_list):
        warn = verilator_solver()[2]
        if warn:
            say(warn)
    say()
    width = max([NAME_MIN] + [len(b) for b in run_list])
    say(paint(ROW % (width, "bench", "checks", "fails", "time", "result"), 90))
    say(table_rule(width))

    if ctx.coverage:                     # only this run's benches get merged
        shutil.rmtree(os.path.join(COV_DIR, "dat"), ignore_errors=True)
    t_start = time.time()
    total_checks = total_fails = 0
    failed = []

    def account(name, res):
        nonlocal total_checks, total_fails
        c, f, ok = report(name, res, args.quiet, ctx.sim, width)
        total_checks += c
        total_fails += f
        if not ok:
            failed.append((name, res))

    if args.jobs == 1:
        for name in run_list:
            account(name, run_bench(name, ctx))
    else:
        first = [b + SYNTH_SUFFIX for b in SYNTH_BENCHES]     # these take the longest
        first += list(slow) + (VERILATOR_LONG_RUN if args.sim == "verilator" else [])
        launch = []
        for b in first + run_list:           # long ones first, each bench once
            if b in run_list and b not in launch:
                launch.append(b)
        pool = ThreadPoolExecutor(max_workers=args.jobs)
        try:
            futs = {n: pool.submit(run_bench, n, ctx) for n in launch}
            for name in run_list:
                try:
                    res = wait_result(futs[name])
                except Exception:
                    res = Result("LOST")
                account(name, res)
        except BaseException:
            pool.shutdown(wait=False, cancel_futures=True)   # Ctrl-C drops the benches not started
            raise
        finally:
            pool.shutdown(wait=True)

    # A whole-suite run also checks that every SVA cover point happened in some bench
    misses = []
    if not args.benches:
        misses = sva_cover_misses(read_text(log_path(ctx.sim, b)) for b in run_list)

    wall = int(time.time() - t_start)
    quick = ""
    if skipped:
        quick = "QUICK RUN, not a full regression: skipped " + " ".join(skipped)
    logdir = "verif/build/logs/%s/" % args.sim
    say(table_rule(width))
    if not failed and not misses:
        say()
        say(paint("PASSED", 32) + ": %d of %d benches, %s checks, %s wall"
            % (n, n, fmt_num(total_checks), fmt_time(wall)))
        if quick:
            say(quick)
        if no_synth:
            say(no_synth)
        if not args.benches:
            say("SVA cover: every cover point happened in at least one bench")
        say("Logs: " + logdir)
        if ctx.coverage and not coverage_report(ctx, run_list):
            say(paint("FAILED", 31) + ": the coverage report is incomplete (see the coverage lines above)")
            return 1
        return 0
    say("  %d passed, %d failed    %s checks    %s wall"
        % (n - len(failed), len(failed), fmt_num(total_checks), fmt_time(wall)))
    say()
    if failed:
        say(paint("FAILED", 31) + ": " + " ".join(nm for nm, _ in failed))
    for nm, res in failed:
        report_failure(nm, res, args.quiet, ctx.sim)
    if misses:
        say(paint("FAILED", 31) + ": %d SVA cover point%s no bench hit (verif/README.md, \"Assertions (SVA)\")"
            % (len(misses), "" if len(misses) == 1 else "s"))
        for miss in misses:
            say("    " + miss)
    report_suite_on_github(args.sim, n, failed, misses)
    if quick:
        say(quick)
    if no_synth:
        say(no_synth)
    say("Logs: " + logdir)
    if ctx.coverage:
        coverage_report(ctx, run_list)
    return 1


#------------------------------------------------------------------------------
# Coverage (Verilator --coverage)
#------------------------------------------------------------------------------

def parse_lcov(text):
    """{file: (lines, branches)} from a Verilator lcov file, rtl/ files only.

    lines is {line: hits}, branches is {(line, block, branch): hits}. Paths are
    made relative to the repo root."""
    out, cur = {}, None
    for ln in text.splitlines():
        if ln.startswith("SF:"):
            path = ln[3:].strip()
            if os.path.isabs(path):
                path = os.path.relpath(path, REPO)
            path = path.replace("\\", "/")
            cur = out.setdefault(path, ({}, {})) if path.startswith("rtl/") else None
        elif cur is None:
            continue
        elif ln.startswith("DA:"):
            line, hits = ln[3:].split(",")[:2]
            cur[0][int(line)] = cur[0].get(int(line), 0) + int(hits)
        elif ln.startswith("BRDA:"):
            line, blk, br, hits = ln[5:].split(",")[:4]
            key = (int(line), blk, br)
            cur[1][key] = cur[1].get(key, 0) + (0 if hits == "-" else int(hits))
    return out


def coverage_tables(cov):
    """(summary text, unhit lines) from parse_lcov output."""
    def pct(h, t):
        return "%5.1f%%" % (100.0 * h / t) if t else "    - "
    fmt = "  %-*s %6s %6s %7s   %6s %6s %7s"
    width = max([20] + [len(f) for f in cov])
    rows = [fmt % (width, "file", "lines", "total", "pct", "branch", "total", "pct")]
    rows.append("  " + "-" * (width + 46))
    lh = lt = bh = bt = 0
    unhit = []
    for f in sorted(cov):
        lines, brs = cov[f]
        h1 = sum(1 for v in lines.values() if v > 0)
        h2 = sum(1 for v in brs.values() if v > 0)
        rows.append(fmt % (width, f, h1, len(lines), pct(h1, len(lines)),
                           h2, len(brs), pct(h2, len(brs))))
        lh, lt, bh, bt = lh + h1, lt + len(lines), bh + h2, bt + len(brs)
        src = read_text(os.path.join(REPO, f)).splitlines()
        text = lambda n: src[n - 1].strip() if 0 < n <= len(src) else ""
        for n in sorted(k for k, v in lines.items() if v == 0):
            unhit.append((f, n, 0, "%s:%d  %s" % (f, n, text(n))))
        for key in sorted(k for k, v in brs.items() if v == 0):
            unhit.append((f, key[0], 1, "%s:%d  %s  [branch %s,%s unhit]"
                          % (f, key[0], text(key[0]), key[1], key[2])))
    rows.append("  " + "-" * (width + 46))
    rows.append(fmt % (width, "total", lh, lt, pct(lh, lt), bh, bt, pct(bh, bt)))
    unhit.sort(key=lambda u: (u[0], u[1], u[2], u[3]))
    return "\n".join(rows), [u[3] for u in unhit]


#------------------------------------------------------------------------------
# Expression and toggle coverage (--coverage-kinds), a measurement beside the
# line/branch table. Both read the merged .dat file directly: lcov has no place
# for them, and its DA/BRDA records mix every point type of the file.
#------------------------------------------------------------------------------

def read_dat_points(text):
    """[(fields, hits)] from a Verilator coverage .dat text.

    fields is a dict of the record keys: f file, l line, n column, t type,
    o comment (what is counted), h hierarchy, page."""
    pts = []
    for ln in text.splitlines():
        if not ln.startswith("C '"):
            continue
        body, _, hits = ln[3:].rpartition("' ")
        fields = {}
        for part in body.split("\x01")[1:]:
            key, _, val = part.partition("\x02")
            fields[key] = val
        try:
            pts.append((fields, int(hits)))
        except ValueError:
            pass
    return pts


def strip_comments(text):
    """Source text with comments blanked out (newlines kept, so line numbers hold)."""
    return re.sub(r"//[^\n]*|/\*.*?\*/",
                  lambda m: re.sub(r"[^\n]", " ", m.group(0)), text, flags=re.S)


def parse_ports(text):
    """[(module, first line, last line, {port: direction})] from SystemVerilog text.

    Reads the ANSI header of every module: module name import ...; #(...) ( ports );"""
    clean = strip_comments(text)

    def close(i):                        # index of the bracket matching clean[i]
        depth = 0
        for j in range(i, len(clean)):
            if clean[j] in "([{":
                depth += 1
            elif clean[j] in ")]}":
                depth -= 1
                if depth == 0:
                    return j
        return len(clean) - 1

    out = []
    for m in re.finditer(r"^[ \t]*module\s+(?:automatic\s+)?(\w+)", clean, re.M):
        i = m.end()
        imp = re.compile(r"\s*import\s[^;]*;")        # package imports before the ports
        while True:
            k = imp.match(clean, i)
            if not k:
                break
            i = k.end()
        while clean[i:i + 1].isspace():
            i += 1
        if clean[i:i + 1] == "#":
            i = close(clean.index("(", i)) + 1
            while clean[i:i + 1].isspace():
                i += 1
        if clean[i:i + 1] != "(":
            continue
        end = close(i)
        items, depth, cur = [], 0, ""
        for ch in clean[i + 1:end]:
            if ch in "([{":
                depth += 1
            elif ch in ")]}":
                depth -= 1
            if ch == "," and depth == 0:
                items.append(cur)
                cur = ""
            else:
                cur += ch
        items.append(cur)
        ports, direction = {}, "?"
        for it in items:
            it = re.sub(r"=.*", "", it, flags=re.S)
            d = re.match(r"\s*(input|output|inout)\b", it)
            if d:
                direction = d.group(1)
            while re.search(r"\[[^\[\]]*\]", it):
                it = re.sub(r"\[[^\[\]]*\]", "", it)
            words = re.findall(r"\w+", it)
            if words:
                ports[words[-1]] = direction
        first = clean.count("\n", 0, m.start(1)) + 1
        last = clean.count("\n", 0, end) + 1
        out.append((m.group(1), first, last, ports))
    return out


def norm_term(text):
    """Term text without the width Verilator puts after a constant expression.

    The same RTL term of a module built with different parameters reads
    "(N - 32'sh1)[7:0]" in one instance and "[17:0]" in the other."""
    return re.sub(r"\)\[\d+:0\]", ")", text)


def expr_tables(pts):
    """(summary text, unhit lines) for the expression points of rtl/ files.

    A point is one term outcome such as "(full==0) => 1"; instances are merged,
    so a point is hit when any instance hit it."""
    agg = {}
    for f, hits in pts:
        if f.get("t") != "expr" or not f.get("f", "").startswith("rtl/"):
            continue
        key = (f["f"], int(f["l"]), int(f.get("n", 0)), norm_term(f.get("o", "")))
        agg[key] = agg.get(key, 0) + hits
    per = {}
    for key, hits in agg.items():
        h, t = per.get(key[0], (0, 0))
        per[key[0]] = (h + (hits > 0), t + 1)
    width = max([20] + [len(k) for k in per])
    fmt = "  %-*s %6s %6s %7s"
    rows = [fmt % (width, "file", "hit", "total", "pct"), "  " + "-" * (width + 22)]
    th = tt = 0
    for f in sorted(per):
        h, t = per[f]
        rows.append(fmt % (width, f, h, t, "%5.1f%%" % (100.0 * h / t)))
        th, tt = th + h, tt + t
    rows.append("  " + "-" * (width + 22))
    rows.append(fmt % (width, "total", th, tt, "%5.1f%%" % (100.0 * th / tt if tt else 0)))
    unhit = []
    srcs = {}
    for key in sorted(k for k, v in agg.items() if v == 0):
        src = srcs.setdefault(key[0], read_text(os.path.join(REPO, key[0])).splitlines())
        text = src[key[1] - 1].strip() if 0 < key[1] <= len(src) else ""
        unhit.append("%s:%d  %s  [term %s]" % (key[0], key[1], text, key[3]))
    return "\n".join(rows), unhit


def toggle_tables(pts):
    """(summary text, unhit lines, all-signal totals) for the toggle points of rtl/.

    Which toggle points are module ports: a toggle record names the file and line
    where the signal is declared and the signal (and bit), but not whether it is a
    port. So the port names come from the ANSI module headers in the rtl/ sources
    (parse_ports). A point is a port point when its line lies inside a module
    header and the first name of its signal is a port of that module. Instances
    and benches are merged: an edge is hit when any instance toggled it. A bit
    counts as toggled when both edges were seen."""
    heads = {}
    sigs = {}                            # (file, signal) -> {edge: hits}
    for f, hits in pts:
        if f.get("t") != "toggle" or not f.get("f", "").startswith("rtl/"):
            continue
        m = re.match(r"^(.*):(\d->\d)$", f.get("o", ""))
        if not m:
            continue
        e = sigs.setdefault((f["f"], int(f["l"]), m.group(1)), {})
        e[m.group(2)] = e.get(m.group(2), 0) + hits
    mods = {}                            # module -> {(sig, bit label): (dir, edges)}
    for (path, line, sig), edges in sigs.items():
        if path not in heads:
            heads[path] = parse_ports(read_text(os.path.join(REPO, path)))
        name = re.match(r"\w+", sig)
        for mod, first, last, ports in heads[path]:
            if first <= line <= last and name and name.group(0) in ports:
                mods.setdefault((path, mod), {})[sig] = (ports[name.group(0)], edges)
    bits_all = sum(1 for e in sigs.values())
    hit_all = sum(1 for e in sigs.values() if e.get("0->1", 0) and e.get("1->0", 0))
    edge_all = 2 * len(sigs)
    edge_hit_all = sum(1 for e in sigs.values() for k in ("0->1", "1->0") if e.get(k, 0))
    width = max([20] + [len(m[1]) for m in mods])
    fmt = "  %-*s %7s %6s %7s   %7s %6s %7s"
    rows = [fmt % (width, "module", "bits", "total", "pct", "edges", "total", "pct"),
            "  " + "-" * (width + 46)]
    unhit = []
    tb = tt = eh = et = 0
    for (path, mod) in sorted(mods, key=lambda k: k[1]):
        sg = mods[(path, mod)]
        b = sum(1 for d, e in sg.values() if e.get("0->1", 0) and e.get("1->0", 0))
        h = sum(1 for d, e in sg.values() for k in ("0->1", "1->0") if e.get(k, 0))
        rows.append(fmt % (width, mod, b, len(sg), "%5.1f%%" % (100.0 * b / len(sg)),
                           h, 2 * len(sg), "%5.1f%%" % (100.0 * h / (2 * len(sg)))))
        tb, tt, eh, et = tb + b, tt + len(sg), eh + h, et + 2 * len(sg)
        for sig in sorted(sg):
            d, e = sg[sig]
            miss = [k for k in ("0->1", "1->0") if not e.get(k, 0)]
            if miss:
                unhit.append("%s  %s  %s  %s  never %s" % (mod, sig.split("[")[0], sig,
                             d, " or ".join(miss)))
    rows.append("  " + "-" * (width + 46))
    rows.append(fmt % (width, "ports total", tb, tt, "%5.1f%%" % (100.0 * tb / tt if tt else 0),
                       eh, et, "%5.1f%%" % (100.0 * eh / et if et else 0)))
    rows.append(fmt % (width, "all signals", hit_all, bits_all,
                       "%5.1f%%" % (100.0 * hit_all / bits_all if bits_all else 0),
                       edge_hit_all, edge_all,
                       "%5.1f%%" % (100.0 * edge_hit_all / edge_all if edge_all else 0)))
    return "\n".join(rows), unhit


def coverage_report(ctx, benches):
    """Merge the benches' coverage.dat files, write the reports under verif/build/coverage.

    Returns True when every report was written from every bench. False when a bench has no
    coverage.dat, there is nothing to merge or verilator_coverage fails."""
    say()
    dats = [os.path.join(COV_DIR, "dat", b + ".dat") for b in benches]
    missing = [b for b, d in zip(benches, dats) if not os.path.isfile(d)]
    dats = [d for d in dats if os.path.isfile(d)]
    if missing:
        say("coverage: no coverage.dat from: " + " ".join(missing))
    if not dats:
        say("coverage: nothing to merge")
        return False
    tool = os.path.join(os.path.dirname(os.path.realpath(ctx.vexe)), "verilator_coverage")
    if not os.path.isfile(tool):
        tool = shutil.which("verilator_coverage") or tool
    merged = os.path.join(COV_DIR, "merged.dat")
    info = os.path.join(COV_DIR, "merged.info")
    annot = os.path.join(COV_DIR, "annotated")
    shutil.rmtree(annot, ignore_errors=True)
    kinds = ctx.cov_kinds
    extra = bool(set(kinds) - {"line"})
    lcov_src = merged                    # what the lcov file and annotation are made from
    if extra:
        lcov_src = os.path.join(COV_DIR, "merged_line.dat")
    steps = [[tool, "--write", merged] + dats]
    with open(os.path.join(COV_DIR, "merge.log"), "w", encoding="utf-8") as logf:
        if run_step(steps[0], REPO, logf):
            say("coverage: verilator_coverage failed, see %s/merge.log" % os.path.relpath(COV_DIR, REPO))
            return False
        if extra:
            # The lcov file would mix in the expr and toggle points (extra DA and
            # BRDA records), so the line/branch/user points go to their own file.
            text = read_text(merged)
            keep = [ln for ln in text.splitlines()
                    if not ln.startswith("C '")
                    or not re.search(r"\x01t\x02(expr|toggle)\x01", ln)]
            with open(lcov_src, "w", encoding="utf-8", newline="\n") as f:
                f.write("\n".join(keep) + "\n")
        for cmd in ([tool, "--write-info", info, lcov_src],
                    [tool, "--annotate", annot, "--annotate-min", "1",
                     "--annotate-points", lcov_src]):
            if run_step(cmd, REPO, logf):
                say("coverage: verilator_coverage failed, see %s/merge.log" % os.path.relpath(COV_DIR, REPO))
                return False
    summary, unhit = coverage_tables(parse_lcov(read_text(info)))
    with open(os.path.join(COV_DIR, "summary.txt"), "w", encoding="utf-8") as f:
        f.write(summary + "\n")
    with open(os.path.join(COV_DIR, "unhit.txt"), "w", encoding="utf-8") as f:
        f.write("\n".join(unhit) + ("\n" if unhit else ""))
    say("Coverage of rtl/ (%d benches merged), line and branch%s:"
        % (len(dats), "" if extra else ", no toggle"))
    say(summary)
    say()
    say("Merged data, lcov, annotated sources, summary.txt and unhit.txt "
        "(%d points) in %s/" % (len(unhit), os.path.relpath(COV_DIR, REPO)))
    if extra:
        extra_report(read_text(merged), kinds)
    return not missing


def extra_report(dat_text, kinds):
    """Expression and toggle tables from the merged .dat, a measurement and not a gate."""
    pts = read_dat_points(dat_text)
    for name, wanted in (("expr", "expr" in kinds), ("toggle", "toggle" in kinds)):
        if not wanted:
            continue
        if name == "expr":
            table, unhit = expr_tables(pts)
            title = "Expression coverage of rtl/ (terms hit out of total)"
        else:
            table, unhit = toggle_tables(pts)
            title = ("Toggle coverage of rtl/ module ports (a bit counts when both edges "
                     "were seen), all signals for comparison")
        with open(os.path.join(COV_DIR, "summary_%s.txt" % name), "w", encoding="utf-8") as f:
            f.write(table + "\n")
        with open(os.path.join(COV_DIR, "unhit_%s.txt" % name), "w", encoding="utf-8") as f:
            f.write("\n".join(unhit) + ("\n" if unhit else ""))
        say()
        say(title + ":")
        say(table)
        say("%d unhit points in %s/unhit_%s.txt" % (len(unhit), os.path.relpath(COV_DIR, REPO), name))


#------------------------------------------------------------------------------
# Seed sweep (replaces regression_crv.sh)
#------------------------------------------------------------------------------

def num(s):
    m = re.match(r"\s*(-?[0-9.]+)", s)
    return float(m.group(1)) if m else 0.0


def print_xcrg_report(rpt):
    """Score per covergroup, then every coverpoint/cross some bin of which no seed hit."""
    rows, gaps, in_total = [], [], False
    for ln in read_text(rpt).splitlines():
        fld = ln.split(",")
        if "Total Summary" in ln:
            in_total = True
        if "CoverGroups Summary" in ln:
            in_total = False
        if in_total and re.search(r"[A-Za-z0-9_]::[A-Za-z0-9_]", fld[0]):
            rows.append("    %-40s %s%%" % (fld[0].replace(" ", ""), fld[1].replace(" ", "")))
        if (len(fld) > 8 and re.search(r"[A-Za-z]", fld[1])
                and re.match(r"^[0-9 ]+$", fld[2]) and num(fld[3]) > 0 and num(fld[7]) > 0):
            gaps.append("    %-40s %d of %d bins never hit"
                        % (fld[1].replace(" ", ""), num(fld[3]), num(fld[2])))
    return rows, gaps


def seeds_label(seeds):
    """The seeds as a range when they are consecutive, else as a list."""
    if len(seeds) > 1 and seeds[-1] - seeds[0] + 1 == len(seeds) and list(seeds) == sorted(seeds):
        return "seeds %d..%d" % (seeds[0], seeds[-1])
    if len(seeds) > SEEDS_SHOWN:                 # random seeds, printed in full once at the start
        return "%d random seeds (listed above)" % len(seeds)
    return "seeds " + " ".join(str(s) for s in seeds)


def run_one_seed(ctx, b, t, wd, wd_show, exe, s, plusargs, tag=None):
    """One seed of one built bench. Returns (printed line, failure entry or None).

    tag starts the printed line, such as "[2/4 alpha_engine_crv] seed 37/100 1685736396".
    A failure entry is (seed, text, bench, first error line of its log)."""
    head = "  " + (tag or "seed %-4d %-17s" % (s, b))
    logp = os.path.join(wd, "run_seed%d.log" % s)
    with open(logp, "w", encoding="utf-8") as logf:
        if ctx.sim == "xsim":
            toks = plusarg_tokens(["SEED=%d" % s] + plusargs)
            toks += ["-cov_db_name", "seed%d" % s, "-runall"]
            rc = ctx.xsim.run(t, wd, toks, logf, log_name="run_seed%d.xsim.log" % s)
        else:
            plus = verilator_solver()[1] + ["+SEED=%d" % s] + plusargs
            env = dict(os.environ)
            env.update(verilator_solver()[0])
            rc = run_step(verilator_run_cmd(exe, b, plus), wd, logf, env=env)
    text = read_text(logp)
    sums = SUMMARY_RE.findall(text)
    cov = COV_TOTAL_RE.findall(text)
    err = first_error(text)
    if not sums:
        err = err or "no summary line and no error line, a crash or timeout"
        line = "%s %s  %s  (log %s/run_seed%d.log)" % (head, paint("NO SUMMARY", 31), err, wd_show, s)
        return line, (s, "seed %d  %s  NO-SUMMARY" % (s, b), b, err)
    summary = "%s checks, %s failures" % sums[-1]
    if cov:
        summary += ", coverage " + cov[-1]
    f = int(sums[-1][1])
    sva_f = sum(1 for ln in text.splitlines() if SVA_FAIL_RE.search(ln))
    if sva_f:
        summary += ", %d SVA failures" % sva_f
        f += sva_f
    if rc != 0:
        summary += ", exit code %d" % rc
        f += 1
    _, _, log_fails, note = parse_log(text)
    if not f and log_fails:                      # a clean count that still fails, 0 checks
        summary += ", " + note
        f = log_fails
    if f:
        line = "%s %s  (%s)%s" % (head, paint("FAIL", 31), summary, "  " + err if err else "")
        return line, (s, "seed %d  %s  (%s)" % (s, b, summary), b, err or summary)
    return "%s %s    (%s)" % (head, paint("ok", 32), summary), None


def wait_result(fut, tick=None):
    """fut.result() that still sees Ctrl-C on Windows, where a bare wait ignores it before Python 3.14.

    tick, if given, is called on every wait, so the caller can print progress."""
    while True:
        try:
            return fut.result(timeout=0.5)
        except FutureTimeout:
            if fut.done():             # finished, so this can be the worker's own TimeoutError
                return fut.result()
            if tick:
                tick()


def run_seeds(args, top, crv, seeds):
    benches = list(dict.fromkeys(args.benches or crv))   # a bench named twice runs once
    fails_list = []
    runs = 0
    say("CRV regression: %s, benches: %s (%s)" % (seeds_label(seeds), " ".join(benches), args.sim))
    if args.plusargs:
        say("extra plusargs: " + " ".join(args.plusargs))
    # xsim runs of one bench share its work dir (xsim.dir, coverage db), so they
    # go one at a time. Verilator runs only read the work dir, so they overlap.
    par = args.jobs if args.sim == "verilator" else 1
    if par < args.jobs:
        say("note: xsim runs the seeds one at a time (they share the work folder), -j %d ignored" % args.jobs)
    elif par > 1:
        say("%d seeds at a time" % par)
    say()
    ctx = make_ctx(args, top, crv)         # same Verilator -j as the suite, so its object files and ccache hit
    if args.sim == "verilator":
        warn = verilator_solver()[2]
        if warn:
            say(warn)
    wds = {}
    for b in benches:                      # every bench gets a fresh work dir before any build starts
        wds[b] = os.path.join(REPO, "verif", "build", "crv", args.sim, b)
        fresh_workdir(wds[b])
        say(">>> building %s (%s) ..." % (b, top[b]))

    def build_one(b):
        """Build one bench. Returns (built ok, Verilator executable or None)."""
        t_build = time.time()
        with open(os.path.join(wds[b], "build.log"), "w", encoding="utf-8") as logf:
            try:
                if args.sim == "xsim":
                    built_ok, exe = ctx.xsim.compile(b, top[b], wds[b], logf) == 0, None
                else:
                    rc, exe = verilator_build(ctx.vexe, b, top[b], ctx.cc_jobs, logf)
                    built_ok = rc == 0
            except Exception as e:         # a crashed build shows as BUILD FAILED, not a traceback
                logf.write("\nbuild crashed: %s: %s\n" % (type(e).__name__, e))
                built_ok, exe = False, None
        say("    %s %s (%s)" % ("built" if built_ok else "BUILD FAILED", b, fmt_time(time.time() - t_build)))
        return built_ok, exe

    # Progress across every queued run, whatever order they finish in
    bench_width = max(len(b) for b in benches)
    seed_width = len(str(len(seeds)))
    progress_at = [time.time()]
    runs_start = [None]

    def progress():
        if time.time() - progress_at[0] < PROGRESS_SECONDS or runs_start[0] is None:
            return
        progress_at[0] = time.time()
        flat = [f for b in benches for f in futs.get(b, [])]
        done = [f for f in flat if f.done()]
        bad = sum(1 for f in done if f.exception() or f.result()[1])
        spent = time.time() - runs_start[0]
        left = "about %s left" % fmt_time(spent / len(done) * (len(flat) - len(done))) if done else "time left not known yet"
        say("progress: %d/%d runs done, %d failed, %s elapsed, %s"
            % (len(done), len(flat), bad, fmt_time(spent), left))
        say("          " + ", ".join("%s %d/%d" % (b, sum(1 for f in futs[b] if f.done()), len(futs[b]))
                                     for b in benches if b in futs))

    # all builds first, then all runs, so slow runs of one bench overlap runs of another
    futs = {}
    pool = ThreadPoolExecutor(max_workers=par)
    try:
        build_futs = [pool.submit(build_one, b) for b in benches]
        built = dict(zip(benches, [wait_result(f) for f in build_futs]))
        say()
        runs_start[0] = progress_at[0] = time.time()
        for bi, b in enumerate(benches, 1):
            if built[b][0]:
                futs[b] = [pool.submit(run_one_seed, ctx, b, top[b], wds[b],
                                       "verif/build/crv/%s/%s" % (args.sim, b), built[b][1],
                                       s, args.plusargs,
                                       "[%d/%d %-*s] seed %*d/%d %-10d" % (bi, len(benches), bench_width, b,
                                                                          seed_width, si, len(seeds), s))
                           for si, s in enumerate(seeds, 1)]
        for b in benches:                  # printed in bench then seed order, not finishing order
            wd_show = "verif/build/crv/%s/%s" % (args.sim, b)
            if not built[b][0]:
                say("    BUILD FAILED -- see %s/build.log (xvlog.log, xelab.log)" % wd_show)
                for s in seeds:
                    fails_list.append((s, "seed %d  %s  BUILD-ERROR" % (s, b), b,
                                       "build failed, see %s/build.log" % wd_show))
                continue
            for s, fut in zip(seeds, futs[b]):
                try:
                    line, fail = wait_result(fut, progress)
                except Exception as e:     # a crashed run shows as LOST and the sweep goes on
                    line = "  seed %-4d %-17s %s  (%s: %s)" % (s, b, paint("LOST", 31), type(e).__name__, e)
                    fail = (s, "seed %d  %s  LOST" % (s, b), b, "%s: %s" % (type(e).__name__, e))
                runs += 1
                say(line)
                if fail:
                    fails_list.append(fail)
            if args.sim == "xsim":
                merge_coverage(ctx, wds[b], wd_show, seeds)
    except BaseException:
        pool.shutdown(wait=False, cancel_futures=True)   # Ctrl-C drops the queued runs at once
        raise
    finally:
        pool.shutdown(wait=True)
    if args.sim == "verilator":
        say("  merged coverage across seeds: xsim only. Each run still checks its own covergroups.")
    say()
    say(paint("-" * 24 + " CRV REGRESSION SUMMARY " + "-" * 24, 90))
    say("%s  benches: %s  (%d runs, %s)" % (seeds_label(seeds), " ".join(benches), runs, args.sim))
    where = "logs in verif/build/crv/%s/<bench>/run_seed<N>.log" % args.sim
    report_seeds_on_github(args, benches, seeds, fails_list)
    if not fails_list:
        say(paint("PASSED", 32) + ": all %d runs" % runs)
        say(where)
        return 0
    report_seed_failures(args, fails_list)
    say(where)
    return 1


def replay_cmd(args, bench, seed):
    return " ".join(["python verif/run_tb.py --sim", args.sim, bench, "+SEED=%d" % seed] + args.plusargs)


def failure_groups(fails_list):
    """{(bench, first error): seeds}, in the order the failures came.

    Errors that differ only in their numbers, such as a count or a time, are one group,
    shown with the first one's text."""
    groups, text_of = {}, {}
    for s, _, b, err in fails_list:
        key = (b, re.sub(r"\d+", "N", err))
        text_of.setdefault(key, err)
        groups.setdefault((b, text_of[key]), []).append(s)
    return groups


def report_seed_failures(args, fails_list):
    """Print the failures grouped by bench and first error, with one replay command a group.

    A short list also prints each failing run, a long one only the groups."""
    groups = failure_groups(fails_list)
    say(paint("FAILED", 31) + ": %d failed run%s, %d different error%s"
        % (len(fails_list), "" if len(fails_list) == 1 else "s", len(groups), "" if len(groups) == 1 else "s"))
    if len(fails_list) <= SEEDS_SHOWN:
        for _, text, _, _ in fails_list:
            say("  " + text)
        say()
    for (b, err), ss in groups.items():
        say("  %d seed%s of %s: %s" % (len(ss), "" if len(ss) == 1 else "s", b, err))
        say("      replay the first: " + replay_cmd(args, b, ss[0]))
    say()
    say("failing seeds: " + " ".join(str(s) for s in sorted(set(f[0] for f in fails_list))))


def report_seeds_on_github(args, benches, seeds, fails_list):
    """The seed sweep on the GitHub run page: a summary row a bench, a note a failure group."""
    groups = failure_groups(fails_list)
    label = seeds_label(seeds).replace(" (listed above)", "")
    rows = ["**Random benches, %s:** %s" % (label, "FAILED" if fails_list else "all runs passed"),
            "", "| Bench | Runs | Failed | First error | Replay the first |", "| --- | --- | --- | --- | --- |"]
    for b in benches:
        mine = [(err, ss) for (gb, err), ss in groups.items() if gb == b]
        if not mine:
            rows.append("| %s | %d | 0 | | |" % (b, len(seeds)))
        for err, ss in mine:
            rows.append("| %s | %d | %d | %s | `%s` |" % (b, len(seeds), len(ss), md_cell(err),
                                                        replay_cmd(args, b, ss[0])))
    gh_summary(rows)
    for (b, err), ss in list(groups.items())[:GH_NOTES_MAX]:
        gh_error("%s: %d of %d seeds failed" % (b, len(ss), len(seeds)),
                 "%s. Replay: %s" % (err, replay_cmd(args, b, ss[0])))


def merge_coverage(ctx, wd, wd_show, seeds):
    dbs = []
    for s in seeds:
        if os.path.isdir(os.path.join(wd, "xsim.covdb", "seed%d" % s)):
            dbs += ["-cov_db_name", "seed%d" % s]
    if not dbs:
        say("  merged coverage: no coverage databases written")
        return
    xcrg = find_xilinx_tool("xcrg")
    cmd = [xcrg, "-cov_db_dir", "."] + dbs + [
        "-merge_dir", "xcrg_merged", "-merge_db_name", "merged", "-report_format", "text",
        "-report_dir", "xcrg_report", "-log", "xcrg.log"]
    with open(os.devnull, "w") as dn:
        rc = run_step(cmd, wd, dn)
    if rc:
        say("  merged coverage: xcrg failed, see %s/xcrg.log" % wd_show)
        return
    rpt = os.path.join(wd, "xcrg_report", "functionalCoverageReport",
                       "xcrg_func_cov_report.txt")
    rows, gaps = print_xcrg_report(rpt)
    say("  merged coverage (%d seeds), xcrg score per covergroup:" % (len(dbs) // 2))
    for r in rows:
        say(r)
    if gaps:
        say("  not covered by any seed:")
        for g in gaps:
            say(g)
    else:
        say("  every bin covered by at least one seed")


#------------------------------------------------------------------------------
# Windows -> WSL for Verilator
#------------------------------------------------------------------------------

def wsl_distros():
    try:
        raw = subprocess.check_output(["wsl.exe", "-l", "-q"], stderr=subprocess.DEVNULL)
    except (OSError, subprocess.CalledProcessError):
        return []
    text = raw.decode("utf-16-le", errors="replace").replace("\ufeff", "")
    names = [ln.strip().replace("\x00", "") for ln in text.splitlines()]
    return [n for n in names if n and not n.startswith("docker-desktop")]


def wsl_cmd(distro, script_args, script="verif/run_tb.py"):
    cmd = ["wsl.exe"]
    if distro:
        cmd += ["-d", distro]
    return cmd + ["--cd", REPO, "--exec", "python3", script] + script_args


def run_in_wsl(argv, script="verif/run_tb.py"):
    """Run a script of verif/ again inside the WSL distro that has Verilator."""
    if not shutil.which("wsl.exe"):
        sys.exit("error: Verilator runs inside WSL and wsl.exe was not found. See verif/README.md.")
    forced = os.environ.get("WSL_DISTRO")
    if forced:
        distro = forced
    else:
        # Probing a distro takes several seconds, so the one that worked last
        # time is remembered in verif/build and tried first.
        memo = os.path.join(REPO, "verif", "build", "wsl_distro.txt")
        names = wsl_distros()
        if os.path.isfile(memo):
            last = read_text(memo).strip()
            if last in names:
                names.remove(last)
                names.insert(0, last)
        distro = None
        for d in names:
            r = subprocess.run(wsl_cmd(d, ["--probe", "verilator"]),
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if r.returncode == 0:
                distro = d
                break
        if distro:
            os.makedirs(os.path.dirname(memo), exist_ok=True)
            with open(memo, "w") as f:
                f.write(distro + "\n")
        if not distro:
            sys.exit("error: no WSL distro has Verilator %d.%03d or newer with python3. "
                     "How to install it: verif/README.md. (env WSL_DISTRO picks a distro.)"
                     % MIN_VERILATOR)
    print("verilator: re-running inside WSL distro " + distro)
    sys.stdout.flush()
    return subprocess.call(wsl_cmd(distro, argv, script))


#------------------------------------------------------------------------------
# Command line
#------------------------------------------------------------------------------

def jobs_type(text):
    try:
        n = int(text)
    except ValueError:
        raise argparse.ArgumentTypeError("needs a number from 1 to %d" % MAX_JOBS)
    if n < 1:
        raise argparse.ArgumentTypeError("needs a number from 1 to %d" % MAX_JOBS)
    if n > MAX_JOBS:
        raise argparse.ArgumentTypeError(
            "%d refused: at most %d benches at once (each is several simulator "
            "processes; more would swamp a small PC)" % (n, MAX_JOBS))
    return n


def parse_args(argv):
    ap = argparse.ArgumentParser(
        prog="run_tb.py", description="Run the testbenches on xsim or Verilator.",
        epilog="Anything starting with + is a plusarg for every bench "
               "(e.g. +SEED=42). Other bare words are bench names.")
    ap.add_argument("items", nargs="*", metavar="bench|+plusarg")
    ap.add_argument("--sim", choices=["xsim", "verilator"], default="xsim")
    ap.add_argument("-q", "--quiet", action="store_true", help="no failure excerpts")
    ap.add_argument("-v", "--verbose", action="store_true",
                    help="also stream the simulator output")
    ap.add_argument("--quick", action="store_true", help="skip the slow benches")
    ap.add_argument("--lint", action="store_true",
                    help="Verilator lint of every bench (or the named ones), no build, fails on any warning")
    ap.add_argument("-j", "--jobs", type=jobs_type, default=None, metavar="N",
                    help="benches at once, and in a seed sweep seeds at once "
                         "(Verilator only, xsim runs one seed at a time) (1 to %d); "
                         "default 1 on xsim, automatic (cpus/2, at most %d) on Verilator" % (MAX_JOBS, MAX_JOBS))
    ap.add_argument("--gui", action="store_true", help="xsim waveform GUI (one bench)")
    ap.add_argument("--synth", action="store_true",
                    help="every bench that runs uses the real Xilinx primitives, xsim only "
                         "(env SYNTH=1 too)")
    ap.add_argument("--no-synth", action="store_true",
                    help="full xsim run without the added integration_synth and "
                         "board_mirror_synth runs (not a full regression)")
    ap.add_argument("--seeds", nargs=2, type=int, metavar=("LO", "HI"),
                    help="seed sweep of the random benches")
    ap.add_argument("--random-seeds", type=int, metavar="N",
                    help="N fresh random seeds for the random benches, printed for replay")
    ap.add_argument("--coverage", action="store_true",
                    help="Verilator line and branch coverage of rtl/, merged "
                         "into verif/build/coverage")
    ap.add_argument("--cov-dir", default=None, metavar="DIR",
                    help="write coverage results to DIR (repo-relative) instead of "
                         "verif/build/coverage, so parallel runs do not collide")
    ap.add_argument("--coverage-kinds", default=None, metavar="LIST",
                    help="with --coverage (implied): comma list of line, expr, toggle "
                         "(default line). expr and toggle are an extra measurement of "
                         "rtl/ with its own object cache, line/branch numbers unchanged")
    ap.add_argument("--clean", action="store_true",
                    help="empty verif/build (keeps wsl_distro.txt and the ~/.cache simulator caches)")
    ap.add_argument("--clean-all", action="store_true",
                    help="--clean, and delete ~/.cache/commontrader-verilator* in WSL too "
                         "(the next run rebuilds every simulator, takes minutes)")
    ap.add_argument("--clean-caches", action="store_true", help=argparse.SUPPRESS)
    ap.add_argument("--dry-run", action="store_true", help=argparse.SUPPRESS)
    ap.add_argument("--list", action="store_true", help="print the bench names")
    ap.add_argument("--probe", choices=["verilator"], help=argparse.SUPPRESS)
    args = ap.parse_args(argv)
    args.plusargs = [i for i in args.items if i.startswith("+")]
    args.benches = [i for i in args.items if not i.startswith("+")]
    args.jobs_auto = args.jobs is None
    if args.jobs is None:
        args.jobs = (min(MAX_JOBS, max(1, (os.cpu_count() or 2) // 2))
                     if args.sim == "verilator" else 1)
    if os.environ.get("SYNTH") == "1":
        args.synth = True
    kinds = [k for k in (args.coverage_kinds or "line").split(",") if k]
    bad = [k for k in kinds if k not in COV_KINDS]
    if bad or not kinds:
        ap.error("--coverage-kinds takes a comma list of %s" % ", ".join(COV_KINDS))
    args.cov_kinds = tuple(k for k in COV_KINDS if k in kinds or k == "line")
    if args.coverage_kinds:
        args.coverage = True
    return ap, args


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    try:
        sys.stdout.reconfigure(errors="replace")
    except AttributeError:
        pass
    os.chdir(REPO)
    setup_color()
    ap, args = parse_args(argv)
    if args.cov_dir:
        global COV_DIR
        COV_DIR = os.path.join(REPO, args.cov_dir)

    if args.probe:
        v = find_verilator()
        if v:
            print(v)
        return 0 if v else 1

    top, order, slow, crv = read_manifest()

    if args.list:
        print("\n".join(order))
        return 0
    if args.clean_caches:                # run inside WSL by --clean-all
        clean_caches(args.dry_run)
        return 0
    if args.clean or args.clean_all:
        clean_build(args.dry_run)
        if args.clean_all:
            if IS_WIN:
                if shutil.which("wsl.exe"):
                    return run_in_wsl(["--clean-caches"] + (["--dry-run"] if args.dry_run else []))
                print("wsl.exe not found, no WSL caches to clean")
            else:
                clean_caches(args.dry_run)
        return 0

    for b in args.benches:
        if b not in top:
            sys.stderr.write("unknown bench '%s'\nbenches: %s\n" % (b, " ".join(order)))
            return 2
    if args.no_synth and args.synth:
        ap.error("--no-synth and --synth (or env SYNTH=1) do not combine")
    if args.no_synth and args.sim == "verilator":
        ap.error("--no-synth works only with --sim xsim")
    if args.sim == "verilator":
        if args.gui:
            ap.error("--gui works only with --sim xsim (Verilator has no waveform window here)")
        if args.synth:
            ap.error("--synth works only with --sim xsim (the real Xilinx primitives "
                     "exist only in xsim)")
    if args.coverage:
        if args.sim != "verilator":
            ap.error("--coverage works only with --sim verilator")
        if args.seeds:
            ap.error("--coverage and --seeds do not combine (run the benches once)")
        if args.random_seeds is not None:
            ap.error("--coverage and --random-seeds do not combine (run the benches once)")
    if args.gui:
        if len(args.benches) != 1:
            ap.error("--gui needs exactly one bench name")
        if args.seeds:
            ap.error("--gui and --seeds do not combine")
        if args.random_seeds is not None:
            ap.error("--gui and --random-seeds do not combine")
    if args.seeds and args.seeds[0] > args.seeds[1]:
        ap.error("--seeds LO HI needs LO <= HI")
    if args.random_seeds is not None:
        if args.random_seeds < 1:
            ap.error("--random-seeds needs N of at least 1")
        if args.seeds:
            ap.error("--seeds and --random-seeds do not combine")

    if args.lint:
        args.sim = "verilator"
    if args.sim == "verilator" and IS_WIN:
        return run_in_wsl(argv)

    try:
        if args.lint:
            return lint(args, top, order)
        if args.gui:
            return run_gui(args, top)
        if args.random_seeds is not None:
            # 31 bits so both simulators parse the seed the same way
            rng = random.SystemRandom()
            seeds = []
            while len(seeds) < args.random_seeds:
                s = rng.randint(1, 2**31 - 1)
                if s not in seeds:
                    seeds.append(s)
            say("random seeds: " + " ".join(str(s) for s in seeds))
            return run_seeds(args, top, crv, seeds)
        if args.seeds:
            return run_seeds(args, top, crv, list(range(args.seeds[0], args.seeds[1] + 1)))
        return regression(args, top, order, slow, crv)
    except KeyboardInterrupt:
        stop_children()
        sys.stderr.write("\ninterrupted\n")
        return 130
    except RuntimeError as e:
        sys.stderr.write("error: %s\n" % e)
        return 1


def run_gui(args, top):
    """xsim waveform window, paused at time 0."""
    name = args.benches[0]
    x = Xsim(args.synth)
    wd = os.path.join(REPO, "verif", "build", "xsim", name)
    fresh_workdir(wd)
    with open(os.devnull, "w") as dn:
        rc = x.compile(name, top[name], wd, dn, True, "", debug=True)
    if rc:
        return 1
    toks = plusarg_tokens(args.plusargs) + ["--gui", "--onfinish", "stop"]
    with open(os.path.join(wd, "xsim_args.f"), "w") as f:
        f.write("\n".join(toks) + "\n")
    return subprocess.call([x.xsim, top[name] + "_snap", "-f", "xsim_args.f",
                            "-log", "xsim.log"], cwd=wd)


if __name__ == "__main__":
    sys.exit(main())
