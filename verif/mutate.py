#!/usr/bin/env python3
"""Mutation testing of the benches (see verif/README.md, Mutation testing).

Each mutant in verif/mutants.txt is one small edit of an RTL file. The edited file replaces the
original in the bench's file list, the benches named by the mutant run on Verilator, and at least
one must fail (rtl/ and verif/ are never touched):

  CAUGHT      a bench failed (a check, an SVA or a crash)
  SURVIVED    every bench passed: the checks missed the edit. With verif/build/coverage/merged.info
              the result says "(line ran)" or "(line never ran)" for the mutated line
  EQUIVALENT  the mutant has an "equivalent:" reason in the list and survived: not a real gap
  BROKEN      the mutant does not compile (a mistake in the list) or its build ran out of time
  STALE       the find text is not in the file exactly once (the RTL changed, fix the list)
  TIMEOUT     a run gave no answer in time, counted as caught (a mutant can hang the chip)

Before any mutant runs, each bench that the selected mutants need runs once on the unmodified
RTL (the baseline, cached and logged as mutant _baseline). If one does not pass, no mutant runs
and the script exits 1, because a failing bench would count every mutant as caught.

  python verif/mutate.py --check        no simulation: every find text occurs once, benches exist
  python verif/mutate.py --list         names, benches and files
  python verif/mutate.py                run all mutants (hours the first time), -j N at once (4)
  python verif/mutate.py t_len_late a_cash       just these
  python verif/mutate.py --keep ...     keep the mutated source and the run folders
  python verif/mutate.py --rebuild ...  ignore the cache, build every simulator again
  python verif/mutate.py --out DIR ...  report and logs go to DIR (default verif/build/mutants)
  python verif/mutate.py --shard 2/4    every 4th mutant from the 2nd on, so 4 machines share the list

Build once, rerun cheaply: the finished simulator of each (mutant, bench) is kept in
~/.cache/commontrader-verilator-mut/<mutant>/<bench>/ (the executable and a fingerprint file,
object files are deleted after the build). The fingerprint is a sha256 over the mutant, every file
of the bench's file list, the bench data (board_mirror hex and golden, the replay csv and its
generated stimulus), the build flags and the Verilator version. If it matches, the next run skips
the build and runs the saved executable. env CT_MUT_CACHE picks another cache root.
A build starts from an empty object dir (seeding it from the normal object cache was measured and
did not help: Verilator rewrites every generated file, so make recompiles all of it; ccache is what
makes a build fast).
A mutant's benches run cheapest first (units, integration, integration_crv, replay, board_mirror)
and the mutant stops at the first failing one.

On Windows a run re-launches this script inside WSL (env WSL_DISTRO picks the distro),
as run_tb.py does. --check and --list run anywhere. Exit 1 on SURVIVED, STALE, BROKEN or a
failed baseline.
Format of mutants.txt: see the comment at its top. Not called by run_tb.py.
"""

import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from concurrent.futures import wait as wait_futures

REPO = os.path.abspath(os.environ.get("CT_MUTATE_REPO") or
                       os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
IS_WIN = os.name == "nt"
LIST_FILE = os.path.join(REPO, "verif", "mutants.txt")
DEFAULT_OUT = os.path.join("verif", "build", "mutants")
BASELINE = "_baseline"            # pseudo mutant with no edits, the unmodified RTL
PROGRESS_SECONDS = 60             # a progress line this often while mutants run
COV_INFO = os.path.join(REPO, "verif", "build", "coverage", "merged.info")
FAIL_RE = re.compile(r"\[FAIL\]|\[SVA-FAIL\]|Assertion failed")
LAST_BENCHES = ["integration", "integration_crv", "replay", "board_mirror"]   # dearest, run last
REPLAY_EVENTS = "400"                      # the same as run_tb.py
REPLAY_CSV = "sw/data_pipeline/data/synthetic_mbo_stream.csv"
BM_FILES = ["frames.hex", "lens.hex", "gaps.hex", "golden.txt"]   # in verif/board_mirror/

_rt = None                                 # run_tb as a module, loaded on first use
_vexe = []                                 # [path, version text] of the Verilator
_lock = threading.Lock()
_procs = set()                             # running builds and simulators, killed on Ctrl-C
_procs_lock = threading.Lock()
_stopping = threading.Event()              # set on Ctrl-C, so no worker starts another one


def run_tb():
    global _rt
    if _rt is None:
        sys.path.insert(0, os.path.join(REPO, "verif"))
        import run_tb as module
        _rt = module
    return _rt


class Mutant(object):
    def __init__(self, name):
        self.name = name
        self.benches = []
        self.file = ""
        self.edits = []          # (find, replace) pairs
        self.caught_by = ""
        self.equivalent = ""     # reason, when the edit cannot change any behaviour
        self.line = 0


def unescape(value):
    return value.replace("\\n", "\n")


def parse_list(path=LIST_FILE):
    mutants, cur = [], None
    with open(path, encoding="utf-8") as f:
        lines = f.read().splitlines()
    pending_find = None
    for no, raw in enumerate(lines + [""], 1):
        text = raw.strip()
        if text.startswith("#"):
            continue
        if not text:
            if cur is not None:
                if pending_find is not None:
                    sys.exit("%s: mutant %s: find without replace" % (path, cur.name))
                mutants.append(cur)
                cur = None
            continue
        key, _, value = raw.partition(":")
        key, value = key.strip(), value.strip()
        if key == "name":
            cur = Mutant(value)
            cur.line = no
            continue
        if cur is None:
            sys.exit("%s:%d: text outside a mutant block" % (path, no))
        if key == "bench":
            cur.benches = value.split()
        elif key == "file":
            cur.file = value
        elif key == "find":
            pending_find = unescape(value)
        elif key == "replace":
            if pending_find is None:
                sys.exit("%s:%d: replace without find" % (path, no))
            cur.edits.append((pending_find, unescape(value)))
            pending_find = None
        elif key == "caught by":
            cur.caught_by = value
        elif key == "equivalent":
            cur.equivalent = value or "equivalent"
        else:
            sys.exit("%s:%d: unknown key '%s'" % (path, no, key))
    seen = set()
    for m in mutants:
        if m.name in seen:
            sys.exit("%s: duplicate mutant name %s" % (path, m.name))
        seen.add(m.name)
        if not (m.benches and m.file and m.edits):
            sys.exit("%s: mutant %s needs bench, file, find and replace" % (path, m.name))
    return mutants


def bench_names():
    with open(os.path.join(REPO, "verif", "tools", "benches.txt"), encoding="utf-8", errors="replace") as f:
        text = re.sub(r"#[^\n]*", "", f.read())
    m = re.search(r"BENCH_ORDER=\(([^)]*)\)", text)
    return m.group(1).split()


def run_order(m, benches):
    """The mutant's benches cheapest first: units in manifest order, then LAST_BENCHES."""
    units = [b for b in benches if b in m.benches and b not in LAST_BENCHES]
    tail = [b for b in LAST_BENCHES if b in m.benches]
    return units + tail


def apply_edits(text, edits):
    """Returns (new text, error). Each find must occur exactly once at its turn."""
    for find, repl in edits:
        n = text.count(find)
        if n != 1:
            return text, "find text occurs %d times (needs 1): %s" % (n, find.replace("\n", "\\n")[:60])
        text = text.replace(find, repl)
    return text, ""


def read_lf(path):
    with open(path, "rb") as f:
        return f.read().decode("utf-8", errors="replace").replace("\r\n", "\n")


def filelist(bench):
    """Source paths of a bench, as run_tb.py reads them."""
    return [ln for ln in run_tb().read_filelist(bench) if ln and not ln.startswith("#")]


def check_mutant(m, benches):
    """No copy: the source file is read in place. Returns an error text or ''."""
    for b in m.benches:
        if b not in benches:
            return "unknown bench '%s'" % b
    path = os.path.join(REPO, m.file)
    if not os.path.isfile(path):
        return "file not found: " + m.file
    _, err = apply_edits(read_lf(path), m.edits)
    if err:
        return err
    for b in m.benches:
        if m.file not in filelist(b):
            return "%s is not in verif/filelists/%s.f (the mutant would change nothing)" % (m.file, b)
    return ""


def do_check(mutants):
    benches = bench_names()
    bad = 0
    for m in mutants:
        err = check_mutant(m, benches)
        if err:
            bad += 1
            print("  STALE  %-18s %s" % (m.name, err))
    print("%d mutants checked, %d not well-formed" % (len(mutants), bad))
    return 1 if bad else 0


# ----------------------------------------------------------------------------- coverage

def load_coverage():
    """{repo-relative file: {line: hits}} from the merged lcov file, or None when there is none."""
    if not os.path.isfile(COV_INFO):
        return None
    cov, cur = {}, None
    for ln in read_lf(COV_INFO).splitlines():
        if ln.startswith("SF:"):
            path = ln[3:].strip()
            if os.path.isabs(path):
                path = os.path.relpath(path, REPO)
            cur = cov.setdefault(path.replace("\\", "/"), {})
        elif ln.startswith("DA:") and cur is not None:
            line, hits = ln[3:].split(",")[:2]
            cur[int(line)] = cur.get(int(line), 0) + int(hits)
    return cov


def line_class(m, cov):
    """' (line ran)', ' (line never ran)' or ' (line has no coverage point)' for a survivor."""
    if cov is None:
        return ""
    text = read_lf(os.path.join(REPO, m.file))
    pos = text.find(m.edits[0][0])
    if pos < 0:
        return ""
    line = text.count("\n", 0, pos) + 1
    hits = cov.get(m.file, {}).get(line)
    if hits is None:
        return " (line has no coverage point)"
    return " (line ran)" if hits > 0 else " (line never ran)"


# ----------------------------------------------------------------------------- build and run

def cache_root():
    return os.path.expanduser(os.environ.get("CT_MUT_CACHE") or "~/.cache/commontrader-verilator-mut")


def verilator():
    """[path, version line] of Verilator, found as run_tb.py does."""
    with _lock:
        if not _vexe:
            rt = run_tb()
            exe = rt.find_verilator()
            if not exe:
                sys.exit("error: Verilator %d.%03d or newer not found (see verif/README.md)."
                         % rt.MIN_VERILATOR)
            ver = subprocess.check_output([exe, "--version"], universal_newlines=True).strip()
            _vexe.extend([exe, ver])
    return _vexe


def sha_file(h, path):
    h.update(path.encode() + b"\0")
    try:
        with open(path, "rb") as f:
            h.update(hashlib.sha256(f.read()).digest())
    except OSError:
        h.update(b"missing")


def replay_data():
    """Directory with the replay stimulus (generated once, kept in the cache by csv hash)."""
    with _lock:
        h = hashlib.sha256()
        sha_file(h, os.path.join(REPO, REPLAY_CSV))
        sha_file(h, os.path.join(REPO, "verif", "tools", "csv_to_itch.py"))
        d = os.path.join(cache_root(), "_replay", h.hexdigest()[:16])
        if not os.path.isfile(os.path.join(d, "replay_tob.hex")):
            shutil.rmtree(d, ignore_errors=True)
            os.makedirs(d)
            p = subprocess.run([sys.executable, "verif/tools/csv_to_itch.py", "--events", REPLAY_EVENTS,
                                "--out", os.path.join(d, "replay")], cwd=REPO,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               universal_newlines=True, errors="replace")
            if p.returncode:
                shutil.rmtree(d, ignore_errors=True)
                raise RuntimeError("csv_to_itch.py failed: " + p.stdout.strip()[-200:])
        return d


def fingerprint(m, bench, top):
    h = hashlib.sha256()
    h.update(repr((m.file, m.edits)).encode())
    h.update(verilator()[1].encode())
    h.update(repr((bench, top, BUILD_FLAGS)).encode())
    files = filelist(bench)
    h.update("\n".join(files).encode())
    for rel in files:
        sha_file(h, os.path.join(REPO, rel))
    if bench == "board_mirror":
        for n in BM_FILES:
            sha_file(h, os.path.join(REPO, "verif", "board_mirror", n))
    if bench == "replay":
        d = replay_data()
        for n in sorted(os.listdir(d)):
            sha_file(h, os.path.join(d, n))
    return h.hexdigest()


BUILD_FLAGS = ["--binary", "--timing", "--assert", "-sv", "-Wno-fatal", "--timescale", "1ns/1ps"]


class Timeout(Exception):
    pass


class Stopped(BaseException):
    """Ctrl-C. Not an Exception, so nothing reports it as a broken bench."""


def kill_group(p):
    """Kill a process of run_proc and everything it started."""
    try:
        os.killpg(p.pid, 9)
    except OSError:
        pass


def stop_children():
    """Kill every running build and simulator, and let no worker start another one."""
    with _procs_lock:
        _stopping.set()
        for p in _procs:
            kill_group(p)


def run_proc(cmd, cwd, env, logf, deadline):
    """Run cmd with its output appended to logf. Returns the exit code, raises Timeout or Stopped."""
    for attempt in range(20):             # a freshly written executable can be "text file busy"
        try:
            with _procs_lock:
                if _stopping.is_set():
                    raise Stopped()
                p = subprocess.Popen(cmd, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=logf,
                                     stderr=subprocess.STDOUT, start_new_session=True)
                _procs.add(p)
            break
        except OSError as e:
            if e.errno != 26 or attempt == 19:
                raise
            time.sleep(0.5)
    try:
        p.wait(timeout=max(1, deadline - time.time()))
    except subprocess.TimeoutExpired:
        kill_group(p)
        p.wait()
        raise Timeout()
    finally:
        with _procs_lock:
            _procs.discard(p)
    if _stopping.is_set():
        raise Stopped()
    return p.returncode


def build_bench(m, bench, top, srcfile, work, exe, logf, args):
    """Build the mutant's simulator for one bench into exe. Returns '' or an error text."""
    rt, (vexe, _) = run_tb(), verilator()
    objdir = os.path.join(work, "obj")
    files = [srcfile if f == m.file else f for f in filelist(bench)]
    cc_jobs = max(1, (os.cpu_count() or 2) // args.jobs)
    cmd = [vexe] + BUILD_FLAGS + ["-j", str(cc_jobs), "--top-module", top,
                                  "-Mdir", objdir, "-o", "sim_" + bench] + files
    env = dict(os.environ)
    env.update(rt.verilator_solver()[0])
    shutil.rmtree(objdir, ignore_errors=True)
    logf.write("--- verilator ---\n")
    logf.flush()
    try:
        rc = run_proc(cmd, REPO, env, logf, time.time() + args.timeout)
        built = os.path.join(objdir, "sim_" + bench)
        ok = rc == 0 and os.path.isfile(built)
        if ok:
            shutil.copy2(built, exe)
    finally:
        shutil.rmtree(objdir, ignore_errors=True)
    return "" if ok else "build failed"


def first_error(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for ln in f:
                if "%Error" in ln or "error" in ln.lower():
                    return " ".join(ln.split())[:90]
    except OSError:
        pass
    return "see log"


def run_bench(m, bench, top, srcfile, outdir, args, stats):
    """Build if needed, run. Returns ('PASS'|'FAIL'|'BROKEN', detail, logpath)."""
    rt = run_tb()
    cdir = os.path.join(cache_root(), m.name, bench)
    os.makedirs(cdir, exist_ok=True)
    exe, fpf = os.path.join(cdir, "sim"), os.path.join(cdir, "fingerprint")
    logp = os.path.join(outdir, bench + ".log")
    fp = fingerprint(m, bench, top)
    cached = False
    if not args.rebuild and os.path.isfile(exe) and os.path.isfile(fpf):
        with open(fpf) as f:
            cached = f.read().strip() == fp
    with open(logp, "w", encoding="utf-8") as logf:
        if cached:
            logf.write("--- cached simulator ---\n")
            stats["cached"] += 1
        else:
            for stale in (exe, fpf):
                if os.path.lexists(stale):
                    os.remove(stale)
            try:
                err = build_bench(m, bench, top, srcfile, cdir, exe, logf, args)
            except Timeout:                 # only a hang of the run counts as caught
                return "BROKEN", "bench %s: build took longer than %d s" % (bench, args.timeout), logp
            stats["built"] += 1
            if err:
                logf.flush()
                return "BROKEN", "bench %s: %s: %s" % (bench, err, first_error(logp)), logp
            with open(fpf, "w") as f:
                f.write(fp + "\n")
        # the run, the same command, env and cwd shape as run_tb.bench_verilator
        wd = os.path.join(outdir, "run_" + bench)
        os.makedirs(wd, exist_ok=True)
        link = os.path.join(wd, "verif")
        if not os.path.lexists(link):
            os.symlink(os.path.join(REPO, "verif"), link)
        plus = []
        if bench in CRV:
            plus = rt.verilator_solver()[1] + plus
        if bench == "replay":
            d = replay_data()
            plus += ["+FRAMES=" + os.path.join(d, "replay_frames.hex"),
                     "+LENS=" + os.path.join(d, "replay_lens.hex"),
                     "+TOB=" + os.path.join(d, "replay_tob.hex")]
        env = dict(os.environ)
        env.update(rt.verilator_solver()[0] if bench in CRV else {})
        logf.write("--- run ---\n")
        logf.flush()
        rc = run_proc(rt.verilator_run_cmd(exe, bench, plus), wd, env, logf, time.time() + args.timeout)
    status = rt.parse_log(rt.read_text(logp))[0]
    if status == "PASS" and rc == 0:
        return "PASS", "", logp
    line = first_fail_line([logp])
    return "FAIL", "bench %s: %s" % (bench, line or "failed (exit %d, no check line)" % rc), logp


CRV = []                                    # filled in main from the manifest


def first_fail_line(logs):
    for path in logs:
        try:
            with open(path, encoding="utf-8", errors="replace") as f:
                for ln in f:
                    if FAIL_RE.search(ln):
                        return " ".join(ln.split())[:110]
        except OSError:
            pass
    return ""


def run_mutant(m, args, benches, tops, cov):
    """Returns (result text, detail, seconds, tag)."""
    t0 = time.time()
    stats = {"built": 0, "cached": 0}

    def done(res, detail=""):
        tag = "/".join("%s %d" % (k, v) for k, v in (("built", stats["built"]),
                                                      ("cached", stats["cached"])) if v)
        return res, detail, int(time.time() - t0), tag

    err = check_mutant(m, benches)
    if err:
        return done("STALE", err)
    outdir = os.path.join(args.out, m.name)
    shutil.rmtree(outdir, ignore_errors=True)
    os.makedirs(os.path.join(outdir, "src", os.path.dirname(m.file)))
    srcfile = os.path.join(outdir, "src", m.file)
    new, _ = apply_edits(read_lf(os.path.join(REPO, m.file)), m.edits)
    with open(srcfile, "wb") as f:
        f.write(new.encode("utf-8"))
    res, detail = "SURVIVED", ""
    try:
        for b in run_order(m, benches):
            status, detail, _ = run_bench(m, b, tops[b], srcfile, outdir, args, stats)
            if status == "BROKEN":
                res = "BROKEN"
                break
            if status == "FAIL":
                res = "CAUGHT"
                break
            detail = ""
    except Timeout:
        res, detail = "TIMEOUT", "a run gave no result in %d s" % args.timeout
    if res == "SURVIVED":
        if m.equivalent:
            res, detail = "EQUIVALENT", m.equivalent
        else:
            res += line_class(m, cov)
    elif res in ("CAUGHT", "TIMEOUT") and m.equivalent:
        detail = "WARNING not equivalent after all (" + m.equivalent + "): " + detail
    if not args.keep:                          # logs stay for a survivor or a broken one
        clean_outdir(outdir, m.benches, res not in ("CAUGHT", "TIMEOUT"))
    return done(res, detail)


def clean_outdir(outdir, benches, keep_logs):
    """Delete a work folder, or only its source and run folders when the logs stay."""
    if not keep_logs:
        shutil.rmtree(outdir, ignore_errors=True)
        return
    shutil.rmtree(os.path.join(outdir, "src"), ignore_errors=True)
    for b in benches:
        wd = os.path.join(outdir, "run_" + b)
        if os.path.islink(os.path.join(wd, "verif")):
            os.unlink(os.path.join(wd, "verif"))
        shutil.rmtree(wd, ignore_errors=True)


# ----------------------------------------------------------------------------- baseline

def run_baseline(mutants, args, benches, tops):
    """Run every bench the mutants need on the unmodified RTL. Returns True when all pass."""
    m = Mutant(BASELINE)
    needed = set()
    for mut in mutants:
        if not check_mutant(mut, benches):     # a stale mutant runs no bench
            needed.update(mut.benches)
    m.benches = [b for b in benches if b in needed]
    names = run_order(m, benches)
    if not names:
        return True
    outdir = os.path.join(args.out, m.name)
    shutil.rmtree(outdir, ignore_errors=True)
    os.makedirs(outdir)
    width = max(len(b) for b in names)
    print("baseline: %d bench%s on the unmodified RTL" % (len(names), "" if len(names) == 1 else "es"))
    sys.stdout.flush()

    def one(bench):
        t0 = time.time()
        logp = os.path.join(outdir, bench + ".log")
        try:
            status, detail, _ = run_bench(m, bench, tops[bench], "", outdir, args,
                                          {"built": 0, "cached": 0})
        except Timeout:
            status, detail = "TIMEOUT", "bench %s: no result in %d s" % (bench, args.timeout)
        except Exception as e:                  # a broken harness must not hide as a pass
            status, detail = "BROKEN", "bench %s: %s: %s" % (bench, type(e).__name__, e)
        with _lock:
            print("  %-*s  %-7s %5ds" % (width, bench, status, int(time.time() - t0)))
            sys.stdout.flush()
        return bench, status, detail, logp

    ex = ThreadPoolExecutor(max_workers=args.jobs)
    try:
        results = list(ex.map(one, names))
    except BaseException:
        stop_children()
        ex.shutdown(wait=False, cancel_futures=True)     # drops the benches not started
        raise
    finally:
        ex.shutdown(wait=True)
    bad = [r for r in results if r[1] != "PASS"]
    if not args.keep:
        clean_outdir(outdir, names, bool(bad))
    if bad:
        report_baseline(bad)
    return not bad


def report_baseline(bad):
    """List the benches that fail without a mutant, also on the GitHub run page."""
    rt = run_tb()
    head = "baseline failed on the unmodified RTL, mutant results would mean nothing"
    print("\n" + head + ":")
    rows = ["**Mutants:** " + head, "", "| Bench | Result | Detail | Log |", "| --- | --- | --- | --- |"]
    for bench, status, detail, logp in bad:
        print("  %s  %s  %s  (log %s)" % (bench, status, detail, logp))
        rows.append("| %s | %s | %s | %s |" % (bench, status, rt.md_cell(detail),
                                              rt.md_cell(os.path.relpath(logp, REPO))))
    sys.stdout.flush()
    rt.gh_summary(rows)
    for bench, status, detail, _ in bad[:rt.GH_NOTES_MAX]:
        rt.gh_error("mutant baseline %s %s" % (bench, status), detail)


# ----------------------------------------------------------------------------- run all

def run_all(mutants, args):
    benches = bench_names()
    rt = run_tb()
    tops, _, _, crv = rt.read_manifest()
    CRV[:] = crv
    verilator()
    os.makedirs(args.out, exist_ok=True)
    if not run_baseline(mutants, args, benches, tops):
        return 1
    cov = load_coverage()
    width = max(len(m.name) for m in mutants)
    bw = max(len(" ".join(m.benches)) for m in mutants)
    nw = len(str(len(mutants)))
    results = []
    live = {"done": 0}                          # finished mutants by result, for the progress line
    t_start = time.time()

    def one(m):
        try:
            res, detail, secs, tag = run_mutant(m, args, benches, tops, cov)
        except Exception as e:                  # a broken harness must not hide as a pass
            res, detail, secs, tag = "BROKEN", "%s: %s" % (type(e).__name__, e), 0, ""
        line = "  %-*s  %-*s  %-30s %5ds  %-13s %s" % (width, m.name, bw, " ".join(m.benches),
                                                       res, secs, tag, detail)
        with _lock:
            live["done"] += 1
            kind = res.split(" ")[0]
            live[kind] = live.get(kind, 0) + 1
            print("  [%*d/%d]%s" % (nw, live["done"], len(mutants), line.rstrip()))
            sys.stdout.flush()
        return res, line.rstrip(), m, detail

    def progress():
        with _lock:
            done = live["done"]
            caught = live.get("CAUGHT", 0) + live.get("TIMEOUT", 0)
            survived = live.get("SURVIVED", 0)
        spent = time.time() - t_start
        left = "about %s left" % fmt_secs(spent / done * (len(mutants) - done)) if done else "time left not known yet"
        print("progress: %d/%d mutants done, %d caught, %d survived, %s elapsed, %s"
              % (done, len(mutants), caught, survived, fmt_secs(spent), left))
        sys.stdout.flush()

    ex = ThreadPoolExecutor(max_workers=args.jobs)
    try:
        futs = [ex.submit(one, m) for m in mutants]
        while wait_futures(futs, timeout=PROGRESS_SECONDS)[1]:
            progress()
        results = [f.result() for f in futs]
    except BaseException:
        stop_children()
        ex.shutdown(wait=False, cancel_futures=True)     # drops the mutants not started
        raise
    finally:
        ex.shutdown(wait=True)
    counts = {}
    for res, _, _, _ in results:
        key = res.split(" ")[0]
        counts[key] = counts.get(key, 0) + 1
    caught = counts.get("CAUGHT", 0) + counts.get("TIMEOUT", 0)
    n, b, e = len(mutants), counts.get("BROKEN", 0), counts.get("EQUIVALENT", 0)
    score = "%d/%d = %.1f %%" % (caught, n - b - e, 100.0 * caught / (n - b - e)) \
        if n - b - e > 0 else "n/a"
    summary = "%d mutants: %d caught, %d survived, %d equivalent, %d broken, %d stale" % (
        n, caught, counts.get("SURVIVED", 0), e, b, counts.get("STALE", 0))
    if counts.get("TIMEOUT"):
        summary += "  (%d of the caught are timeouts)" % counts["TIMEOUT"]
    summary += "\nscore C/(N-B-E) = " + score
    print(summary)
    report_problems(results, summary)
    with open(os.path.join(args.out, "report.txt"), "w", encoding="utf-8") as f:
        f.write("\n".join(line for _, line, _, _ in results) + "\n" + summary + "\n")
    bad = counts.get("SURVIVED", 0) + b + counts.get("STALE", 0)
    return 1 if bad else 0


def report_problems(results, summary):
    """List every mutant that survived, broke or went stale, and show them on the GitHub run page."""
    rt = run_tb()
    bad = [(res, m, detail) for res, _, m, detail in results
           if res.split(" ")[0] in ("SURVIVED", "BROKEN", "STALE")]
    rows = ["**Mutants:** " + summary.replace("\n", ", "), ""]
    if bad:
        print("\nneeds a look:")
        rows += ["| Mutant | Result | Bench | Expected to be caught by | Detail |",
                 "| --- | --- | --- | --- | --- |"]
    for res, m, detail in bad:
        print("  %s  %s  (%s) expected: %s%s" % (m.name, res, " ".join(m.benches),
                                                m.caught_by or "not written down", "  " + detail if detail else ""))
        rows.append("| %s | %s | %s | %s | %s |" % (m.name, res, " ".join(m.benches),
                                                   rt.md_cell(m.caught_by), rt.md_cell(detail)))
    sys.stdout.flush()
    rt.gh_summary(rows)
    for res, m, detail in bad[:rt.GH_NOTES_MAX]:
        rt.gh_error("mutant %s %s" % (m.name, res.split(" ")[0]),
                    "%s. Expected to be caught by %s. Replay: python verif/mutate.py %s"
                    % (" ".join(m.benches), m.caught_by or "(not written down)", m.name))


def fmt_secs(secs):
    """38s under a minute, m:ss above."""
    secs = int(secs)
    return "%ds" % secs if secs < 60 else "%d:%02d" % (secs // 60, secs % 60)


def shard_of(mutants, spec):
    """The mutants of shard K of N ("K/N"): every Nth one, from the Kth on."""
    m = re.fullmatch(r"(\d+)/(\d+)", spec)
    if not m or not 1 <= int(m.group(1)) <= int(m.group(2)):
        sys.exit("--shard wants K/N with 1 <= K <= N, such as 2/4")
    k, n = int(m.group(1)), int(m.group(2))
    return [mut for i, mut in enumerate(mutants) if i % n == k - 1]


def at_least_one(text):
    """The argparse type of -j and --timeout."""
    try:
        n = int(text)
    except ValueError:
        n = 0
    if n < 1:
        raise argparse.ArgumentTypeError("needs a whole number, 1 or more")
    return n


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    ap = argparse.ArgumentParser(prog="mutate.py", description="Mutation testing of the benches.")
    ap.add_argument("names", nargs="*", metavar="mutant")
    ap.add_argument("--check", action="store_true", help="verify the list, no simulation")
    ap.add_argument("--list", action="store_true", help="print the mutants")
    ap.add_argument("--keep", action="store_true", help="keep the mutated source and run folders")
    ap.add_argument("--rebuild", action="store_true", help="ignore the cached simulators")
    ap.add_argument("--file", default=None, metavar="LIST",
                    help="mutant list to read (verif/mutants.txt), repo-relative")
    ap.add_argument("--out", default=DEFAULT_OUT, metavar="DIR",
                    help="report and logs folder (%s)" % DEFAULT_OUT)
    ap.add_argument("-j", "--jobs", type=at_least_one, default=4, metavar="N", help="mutants at once (4)")
    ap.add_argument("--timeout", type=at_least_one, default=600, metavar="S", help="seconds for each build and each run (600)")
    ap.add_argument("--shard", default=None, metavar="K/N",
                    help="run only shard K of N (every Nth mutant from the Kth on)")
    args = ap.parse_args(argv)
    args.out = os.path.abspath(os.path.join(REPO, args.out))

    mutants = parse_list(os.path.join(REPO, args.file) if args.file else LIST_FILE)
    if args.names:
        known = {m.name: m for m in mutants}
        for n in args.names:
            if n not in known:
                sys.exit("unknown mutant '%s' (see --list)" % n)
        mutants = [known[n] for n in args.names]
    if args.shard:
        mutants = shard_of(mutants, args.shard)
    if args.list:
        for m in mutants:
            print("%-18s %-28s %s" % (m.name, " ".join(m.benches), m.file))
        return 0
    if args.check:
        return do_check(mutants)
    try:
        if IS_WIN:
            return run_tb().run_in_wsl(argv, "verif/mutate.py")
        return run_all(mutants, args)
    except KeyboardInterrupt:
        sys.stderr.write("\ninterrupted\n")
        return 130


if __name__ == "__main__":
    sys.exit(main())
