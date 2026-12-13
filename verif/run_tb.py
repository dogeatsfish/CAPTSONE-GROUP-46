#!/usr/bin/env python3
"""Run the testbenches on Vivado xsim or on Verilator.

    python verif/run_tb.py                          all benches, xsim, summary table
    python verif/run_tb.py --sim verilator          same on Verilator
    python verif/run_tb.py parser order_book        only these benches
    python verif/run_tb.py --quick -j 2 +SEED=42    skip slow benches; 2 at once;
                                                  a +plusarg goes to every bench
    python verif/run_tb.py -q                       no failure excerpts
    python verif/run_tb.py parser -v                also stream the simulator output
    python verif/run_tb.py parser --gui             xsim waveform window (xsim only)
    python verif/run_tb.py --synth integration      xsim with the real Xilinx primitives
    python verif/run_tb.py --seeds 1 20             seed sweep of the random benches
    python verif/run_tb.py --clean                  delete verif/build
    python verif/run_tb.py --list                   bench names

The same command works in Git Bash, PowerShell, cmd, Linux and WSL, from any
folder (use python3 where python is not found).

Everything generated goes under verif/build/ (gitignored):
    xsim/<bench>/            xsim work dir (one fresh dir per run)
    verilator/<bench>/       Verilator work dir (obj/ inside is kept, so a rerun
                             without source changes only relinks)
    logs/<sim>/<bench>.log   simulator output of the last run
    replay/replay_*.hex      stimulus for the replay bench
    tools/                   board_mirror.sh binaries
    crv/<sim>/<bench>/       seed-sweep work dirs

The benches, their top modules and the slow/random ones are listed in
verif/benches.sh; their source lists are in verif/filelists/<bench>.f.

A bench passes when it prints "<name> : N checks, M failures" with M = 0 and the
log has no "[SVA-FAIL]" and no "Assertion failed" line. No summary line is a
failure. Exit code 0 only if everything passed, 1 on a failure, 2 on bad usage.

Verilator only exists inside WSL on the Windows laptop: on Windows,
--sim verilator re-runs this script in WSL (env WSL_DISTRO picks the distro,
otherwise the first one with Verilator 5.054 or newer is used).
"""

import argparse
import glob
import os
import re
import shutil
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor

REPO = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
IS_WIN = os.name == "nt"

BUILD = "verif/build"
MAX_JOBS = 4
MIN_VERILATOR = (5, 54)          # Verilator 5.054

# Extra run-time arguments for one Verilator bench.
#   clk_rst_gen: Verilator has no X, and two reset flops of this bench have no
#   initial value. The bench needs them to start NONZERO (xsim starts them at X).
#   "+verilator+rand+reset+1" starts every uninitialised flop at all ones: 58/58
#   pass, and it does not depend on a seed. ("+rand+reset+2", random values, only
#   passes for some seeds: with the default seed 12 checks fail, with
#   +verilator+seed+7 all pass.)
VERILATOR_EXTRA_ARGS = {
    "clk_rst_gen": ["+verilator+rand+reset+1"],
}

# Verilator benches whose run phase is long: launched first with -j, so they
# overlap everything else (after BENCH_SLOW).
VERILATOR_LONG_RUN = ["board_mirror", "clk_rst_gen"]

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
EXCERPT_RE = re.compile(r"\[FAIL\]|\[SVA-FAIL\]|Assertion failed")
COV_TOTAL_RE = re.compile(r"coverage total: ([0-9.]+%)")

_procs = set()                   # running child processes, stopped on Ctrl-C
_procs_lock = threading.Lock()
_print_lock = threading.Lock()


def say(text=""):
    with _print_lock:
        print(text)
        sys.stdout.flush()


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
# Manifest (verif/benches.sh, also read by vivado/scripts/create_sim_sets.tcl)
#------------------------------------------------------------------------------

def read_manifest():
    path = os.path.join(REPO, "verif", "benches.sh")
    with open(path, encoding="utf-8", errors="replace") as f:
        text = re.sub(r"#[^\n]*", "", f.read())          # drop comments

    def block(name):
        m = re.search(name + r"=\(([^)]*)\)", text)
        if not m:
            sys.exit("verif/benches.sh: no %s=( ... ) block found" % name)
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


def make_sim_link(workdir, target):
    """Create workdir/sim pointing at the real verif/ folder."""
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
    make_sim_link(path, os.path.join(REPO, "verif"))


def keep_workdir(path):
    """Work dir that is reused between runs (Verilator, keeps obj/)."""
    os.makedirs(path, exist_ok=True)
    link = os.path.join(path, "verif")
    target = os.path.join(REPO, "verif")
    if os.path.lexists(link) and not link_is_good(link, target):
        remove_link(link)
    if not os.path.lexists(link):
        make_sim_link(path, target)


def clean_build():
    build = os.path.join(REPO, "verif", "build")
    if not os.path.lexists(build):
        print("verif/build does not exist, nothing to clean")
        return
    # Every work dir loses its "verif" link first.
    for pattern in ("xsim/*", "verilator/*", "crv/*/*"):
        for wd in glob.glob(os.path.join(build, *pattern.split("/"))):
            if os.path.isdir(wd):
                remove_workdir(wd)
    shutil.rmtree(build, onerror=_force_remove)
    print("removed verif/build")
    if not IS_WIN:
        cache = os.path.expanduser("~/.cache/commontrader-verilator")
        if os.path.isdir(cache):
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

    status is PASS, FAIL or NOSUM (no summary line)."""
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
    note = "SVA %d/%d" % (hit, len(cov)) if cov else ""
    fails += sva_f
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


def verilator_objdir(bench):
    # On a Windows drive (/mnt/c/...) make is slow and unreliable, so the
    # object files go to the Linux home instead.
    if re.match(r"^/mnt/[a-z]/", REPO):
        return os.path.expanduser("~/.cache/commontrader-verilator/" + bench)
    return "verif/build/verilator/%s/obj" % bench


def verilator_build(vexe, bench, top, cc_jobs, logf, verbose=False, tag=""):
    objdir = verilator_objdir(bench)
    os.makedirs(os.path.join(REPO, objdir) if not os.path.isabs(objdir) else objdir,
                exist_ok=True)
    files = [ln for ln in read_filelist(bench) if ln and not ln.startswith("#")]
    cmd = [vexe, "--binary", "--timing", "--assert", "-sv", "-Wno-fatal",
           "--timescale", "1ns/1ps", "-j", str(cc_jobs), "--top-module", top,
           "-Mdir", objdir, "-o", "sim_" + bench] + files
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
        self.glbl = None
        if synth:
            self.glbl = os.path.normpath(os.path.join(
                os.path.dirname(self.xvlog), "..", "data", "verilog", "src", "glbl.v"))
            if not os.path.isfile(self.glbl):
                sys.exit("error: glbl.v not found at %s" % self.glbl)

    def write_filelist(self, bench, wd):
        rel = rel_to_root(wd)
        with open(os.path.join(wd, "files.f"), "w") as f:
            for ln in read_filelist(bench):
                if ln and not ln.startswith("#") and not ln.startswith("/"):
                    ln = rel + "/" + ln
                f.write(ln + "\n")
        return rel

    def compile(self, bench, top, wd, logf, verbose=False, tag="", debug=False):
        """xvlog + xelab inside wd. Returns the first non-zero exit code, else 0."""
        rel = self.write_filelist(bench, wd)
        snap = top + "_snap"
        xvlog = [self.xvlog, "-sv", "-work", "work", "-i", rel + "/rtl/common",
                 "-f", "files.f"]
        xelab = [self.xelab, "--timescale", "1ns/1ps", "-s", snap, "work." + top]
        if self.synth:
            # The real MMCM model needs Xilinx's glbl module (global set/reset).
            xvlog += ["-d", "SYNTHESIS", self.glbl]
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
                    [sys.executable, "verif/csv_to_itch.py", "--events", "400",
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
    top = ctx.top[name]
    wd = os.path.join(REPO, "verif", "build", "xsim", name)
    fresh_workdir(wd)
    x = ctx.xsim
    if x.compile(name, top, wd, logf, ctx.verbose, tag):
        return None
    return x.run(top, wd, plusarg_tokens(ctx.plusargs) + ["-runall"], logf,
                 ctx.verbose, tag)


def bench_verilator(name, ctx, logf, tag):
    top = ctx.top[name]
    wd = os.path.join(REPO, "verif", "build", "verilator", name)
    keep_workdir(wd)
    rc, exe = verilator_build(ctx.vexe, name, top, ctx.cc_jobs, logf, ctx.verbose, tag)
    if rc:
        return None
    plus = list(ctx.plusargs)
    if name in ctx.crv:
        plus = verilator_solver()[1] + plus
    logf.write("--- run ---\n")
    env = dict(os.environ)
    env.update(verilator_solver()[0] if name in ctx.crv else {})
    return run_step(verilator_run_cmd(exe, name, plus), wd, logf, ctx.verbose, tag, env)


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
    elif res.status == "ERROR":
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


def make_ctx(args, top, crv):
    ctx = Ctx()
    ctx.sim, ctx.top, ctx.crv = args.sim, top, crv
    ctx.plusargs, ctx.verbose, ctx.jobs = args.plusargs, args.verbose, args.jobs
    ctx.xsim = ctx.vexe = None
    ctx.cc_jobs = max(1, (os.cpu_count() or 2) // args.jobs)
    if args.sim == "xsim":
        ctx.xsim = Xsim(args.synth)
    else:
        ctx.vexe = find_verilator()
        if not ctx.vexe:
            sys.exit("error: Verilator %d.%03d or newer not found (env VERILATOR, PATH, "
                     "~/verilator-*/bin). See verif/README.md." % MIN_VERILATOR)
    return ctx


def regression(args, top, order, slow, crv):
    skipped = []
    if args.benches:
        run_list = list(args.benches)            # named benches always run
    else:
        run_list = []
        for b in order:
            if args.quick and b in slow:
                skipped.append(b)
            else:
                run_list.append(b)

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
    if args.sim == "verilator" and any(b in crv for b in run_list):
        warn = verilator_solver()[2]
        if warn:
            say(warn)
    say()
    width = max([NAME_MIN] + [len(b) for b in run_list])
    say(paint(ROW % (width, "bench", "checks", "fails", "time", "result"), 90))
    say(table_rule(width))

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
        first = list(slow) + (VERILATOR_LONG_RUN if args.sim == "verilator" else [])
        launch = []
        for b in first + run_list:           # long ones first, each bench once
            if b in run_list and b not in launch:
                launch.append(b)
        with ThreadPoolExecutor(max_workers=args.jobs) as pool:
            futs = {n: pool.submit(run_bench, n, ctx) for n in launch}
            for name in run_list:
                try:
                    res = futs[name].result()
                except Exception:
                    res = Result("LOST")
                account(name, res)

    wall = int(time.time() - t_start)
    quick = ""
    if skipped:
        quick = "QUICK RUN, not a full regression: skipped " + " ".join(skipped)
    logdir = "verif/build/logs/%s/" % args.sim
    say(table_rule(width))
    if not failed:
        say()
        say(paint("PASSED", 32) + ": %d of %d benches, %s checks, %s wall"
            % (n, n, fmt_num(total_checks), fmt_time(wall)))
        if quick:
            say(quick)
        say("Logs: " + logdir)
        return 0
    say("  %d passed, %d failed    %s checks    %s wall"
        % (n - len(failed), len(failed), fmt_num(total_checks), fmt_time(wall)))
    say()
    say(paint("FAILED", 31) + ": " + " ".join(nm for nm, _ in failed))
    for nm, res in failed:
        report_failure(nm, res, args.quiet, ctx.sim)
    if quick:
        say(quick)
    say("Logs: " + logdir)
    return 1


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


def run_seeds(args, top, crv):
    lo, hi = args.seeds
    benches = args.benches or list(crv)
    fails_list = []
    runs = 0
    say("CRV regression: seeds %d..%d, benches: %s (%s)" % (lo, hi, " ".join(benches), args.sim))
    if args.plusargs:
        say("extra plusargs: " + " ".join(args.plusargs))
    say()
    ctx = make_ctx(args, top, crv)
    ctx.jobs = 1
    ctx.cc_jobs = max(1, os.cpu_count() or 2)
    if args.sim == "verilator":
        warn = verilator_solver()[2]
        if warn:
            say(warn)
    for b in benches:
        t = top[b]
        wd = os.path.join(REPO, "verif", "build", "crv", args.sim, b)
        wd_show = "verif/build/crv/%s/%s" % (args.sim, b)
        fresh_workdir(wd)
        say(">>> building %s (%s) ..." % (b, t))
        exe = None
        with open(os.path.join(wd, "build.log"), "w", encoding="utf-8") as logf:
            if args.sim == "xsim":
                ok = ctx.xsim.compile(b, t, wd, logf) == 0
            else:
                rc, exe = verilator_build(ctx.vexe, b, t, ctx.cc_jobs, logf)
                ok = rc == 0
        if not ok:
            say("    BUILD FAILED -- see %s/build.log (xvlog.log, xelab.log)" % wd_show)
            for s in range(lo, hi + 1):
                fails_list.append((s, "seed %d  %s  BUILD-ERROR" % (s, b)))
            continue
        for s in range(lo, hi + 1):
            runs += 1
            logp = os.path.join(wd, "run_seed%d.log" % s)
            with open(logp, "w", encoding="utf-8") as logf:
                if args.sim == "xsim":
                    toks = plusarg_tokens(["SEED=%d" % s] + args.plusargs)
                    toks += ["-cov_db_name", "seed%d" % s, "-runall"]
                    ctx.xsim.run(t, wd, toks, logf, log_name="run_seed%d.xsim.log" % s)
                else:
                    plus = verilator_solver()[1] + ["+SEED=%d" % s] + args.plusargs
                    env = dict(os.environ)
                    env.update(verilator_solver()[0])
                    run_step(verilator_run_cmd(exe, b, plus), wd, logf, env=env)
            text = read_text(logp)
            sums = SUMMARY_RE.findall(text)
            cov = COV_TOTAL_RE.findall(text)
            if not sums:
                say("  seed %-4d %-17s NO SUMMARY (crash/timeout? see %s/run_seed%d.log)"
                    % (s, b, wd_show, s))
                fails_list.append((s, "seed %d  %s  NO-SUMMARY" % (s, b)))
                continue
            summary = "%s checks, %s failures" % sums[-1]
            if cov:
                summary += ", coverage " + cov[-1]
            f = int(sums[-1][1])
            sva_f = sum(1 for ln in text.splitlines() if SVA_FAIL_RE.search(ln))
            if sva_f:
                summary += ", %d SVA failures" % sva_f
                f += sva_f
            if f:
                say("  seed %-4d %-17s %s  (%s)" % (s, b, paint("FAIL", 31), summary))
                fails_list.append((s, "seed %d  %s  (%s)" % (s, b, summary)))
            else:
                say("  seed %-4d %-17s %s    (%s)" % (s, b, paint("ok", 32), summary))
        if args.sim == "xsim":
            merge_coverage(ctx, wd, wd_show, lo, hi)
        else:
            say("  merged coverage: not available on Verilator (use --sim xsim)")
    say()
    say(paint("-" * 24 + " CRV REGRESSION SUMMARY " + "-" * 24, 90))
    say("seeds %d..%d  benches: %s  (%d runs, %s)" % (lo, hi, " ".join(benches), runs, args.sim))
    where = "logs in verif/build/crv/%s/<bench>/run_seed<N>.log" % args.sim
    if not fails_list:
        say(paint("PASSED", 32) + ": all %d runs" % runs)
        say(where)
        return 0
    say(paint("FAILED", 31) + ": %d failure%s" % (len(fails_list), "" if len(fails_list) == 1 else "s"))
    for _, text in fails_list:
        say("  " + text)
    say()
    say("failing seeds: " + " ".join(str(s) for s in sorted(set(s for s, _ in fails_list))))
    say(where)
    return 1


def merge_coverage(ctx, wd, wd_show, lo, hi):
    dbs = []
    for s in range(lo, hi + 1):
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


def wsl_cmd(distro, script_args):
    cmd = ["wsl.exe"]
    if distro:
        cmd += ["-d", distro]
    return cmd + ["--cd", REPO, "--exec", "python3", "verif/run_tb.py"] + script_args


def run_in_wsl(argv):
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
    return subprocess.call(wsl_cmd(distro, argv))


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
    ap.add_argument("-j", "--jobs", type=jobs_type, default=None, metavar="N",
                    help="benches at once (1 to %d); default 1 on xsim, "
                         "automatic (cpus/2, at most %d) on Verilator" % (MAX_JOBS, MAX_JOBS))
    ap.add_argument("--gui", action="store_true", help="xsim waveform GUI (one bench)")
    ap.add_argument("--synth", action="store_true",
                    help="xsim with the real Xilinx primitives (env SYNTH=1 too)")
    ap.add_argument("--seeds", nargs=2, type=int, metavar=("LO", "HI"),
                    help="seed sweep of the random benches")
    ap.add_argument("--clean", action="store_true", help="delete verif/build")
    ap.add_argument("--all", action="store_true",
                    help="with --clean: accepted, changes nothing (the replay data "
                         "is inside verif/build too)")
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

    if args.probe:
        v = find_verilator()
        if v:
            print(v)
        return 0 if v else 1

    top, order, slow, crv = read_manifest()

    if args.list:
        print("\n".join(order))
        return 0
    if args.clean:
        clean_build()
        return 0

    for b in args.benches:
        if b not in top:
            sys.stderr.write("unknown bench '%s'\nbenches: %s\n" % (b, " ".join(order)))
            return 2
    if args.sim == "verilator":
        if args.gui:
            ap.error("--gui works only with --sim xsim (Verilator has no waveform window here)")
        if args.synth:
            ap.error("--synth works only with --sim xsim (the real Xilinx primitives "
                     "exist only in xsim)")
    if args.gui:
        if len(args.benches) != 1:
            ap.error("--gui needs exactly one bench name")
        if args.seeds:
            ap.error("--gui and --seeds do not combine")
    if args.seeds and args.seeds[0] > args.seeds[1]:
        ap.error("--seeds LO HI needs LO <= HI")

    if args.sim == "verilator" and IS_WIN:
        return run_in_wsl(argv)

    try:
        if args.gui:
            return run_gui(args, top)
        if args.seeds:
            return run_seeds(args, top, crv)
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
