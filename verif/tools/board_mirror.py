#!/usr/bin/env python3
"""
board_mirror.py -- stimulus, golden file and profit tools of the board_mirror bench

    python verif/tools/board_mirror.py stimulus [itch_dump options]
        Build verif/tools/itch_dump and write verif/board_mirror/{frames,lens,gaps}.hex
        and meta.txt from $BIN (default: the first 60 records of
        sw/data_pipeline/data/synthetic_mbo_stream.bin, SCALE 1.0, gaps capped
        at 50 us). Options go straight to itch_dump: --count N --skip K
        --scale S --max-gap-us G.

    python verif/tools/board_mirror.py golden
        Build verif/tools/ouch_decode, decode the capture of the last bench run
        ($CAPTURE) with the software's from_ouch() and write
        verif/board_mirror/golden.txt. Refuses if any frame fails to decode, or if a
        file in rtl/ or the input frames are newer than the capture (unless you set
        $CAPTURE).

    python verif/tools/board_mirror.py check
        Decode $CAPTURE and diff it against golden.txt (exit 1 on a difference).

    python verif/tools/board_mirror.py pnl [--verbose]
        Build verif/tools/board_pnl and fill the orders of $CAPTURE in the
        software's order book, with the arithmetic of the online run. Prints
        fills, position and profit for three ways of treating the unfilled part
        of an order (verif/README.md, "Profit"). The records are the ones in
        $OUT_DIR/meta.txt. --verbose lists every order.

    python verif/tools/board_mirror.py model [--skip K] [--count N] [--verbose]
        Run verif/tools/board_model.py, the fast software model of the chip, on $BIN
        (default the checked-in file, for another one BIN=... python verif/tools/board_mirror.py model).
        It writes the orders to $BUILD_DIR/model_orders.txt and then runs board_pnl on them
        with the same records. The default is the whole file. --verbose goes to both tools.
        No simulation, and it runs on the whole 61,348 records in seconds.

    python verif/tools/board_mirror.py model-check
        Decode $CAPTURE as pnl does, run the model on the records in $OUT_DIR/meta.txt
        and compare the two order lists line by line. Exit 0 with one summary line when
        they are identical, otherwise print the first 10 differing lines (model against
        chip) and exit 1. Run it after a bench run to prove the model again.

    python verif/tools/board_mirror.py prove [--skip K] [--count N]
        The model proof in one command, about 2 minutes. It writes the stimulus for
        2,000 records from the market open (skip 20684, the burstiest part of the file)
        to verif/build/board_mirror_prove, runs the board_mirror bench on it with
        Verilator, keeps the capture there and runs model-check. It exits 0 only when
        the bench passes and the model gives the same orders.

$CAPTURE defaults to the capture of the newer run, xsim or Verilator (by file time).
golden, check, pnl and model-check first say on stderr which file they read and when it
was written. To pick the Verilator run yourself use
  CAPTURE=verif/build/verilator/board_mirror/board_mirror_capture.txt
The bench writes the name of its frames file into the capture. These four modes stop when
that is not $OUT_DIR/frames.hex.
$OUT_DIR (default verif/board_mirror) is where stimulus writes and where pnl
and the bench read meta.txt and the hex files. A long run, outside the
checked-in files (the bench needs +NO_GOLDEN=1, there is no golden for it):
  OUT_DIR=verif/build/board_mirror_long python verif/tools/board_mirror.py stimulus --count 5000
  python verif/run_tb.py --sim verilator board_mirror +NO_GOLDEN=1 \\
    +FRAMES=verif/build/board_mirror_long/frames.hex \\
    +LENS=verif/build/board_mirror_long/lens.hex +GAPS=verif/build/board_mirror_long/gaps.hex \\
    +CAPTURE=verif/build/board_mirror_long/capture.txt
  OUT_DIR=verif/build/board_mirror_long CAPTURE=verif/build/board_mirror_long/capture.txt \\
    python verif/tools/board_mirror.py pnl

Typical regeneration after an intended change (RTL behaviour, or the wire
protocol in sw/engine/network/src/protocol.cpp):
  python verif/tools/board_mirror.py stimulus      # only if the input side changed
  python verif/run_tb.py board_mirror              # M7 fails against the old golden
  python verif/tools/board_mirror.py golden
  python verif/run_tb.py board_mirror              # passes

The tools compile sources of sw/engine in read-only, nothing
is written under sw/. Binaries go to $BUILD_DIR (default verif/build/tools,
gitignored). With g++ on PATH (Linux, macOS, WSL) it is used directly. On
Windows, which has no g++, the compile and the runs go through
WSL (wsl.exe, distro $WSL_DISTRO or the default one), which needs g++
installed there (sudo apt install g++).

Runs the same from PowerShell, cmd, Git Bash, Linux and macOS, from any folder.
Exit codes: 0 pass, 1 failure, 2 usage error, 127 no compiler.
Standard library only.
"""

import difflib
import os
import re
import shutil
import subprocess
import sys
import time

REPO = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))

MODES = ("stimulus", "golden", "check", "pnl", "model", "model-check", "prove")

BUILD_DIR = "verif/build/tools"
BIN = "sw/data_pipeline/data/synthetic_mbo_stream.bin"
CAPTURES = ("verif/build/xsim/board_mirror/board_mirror_capture.txt",
            "verif/build/verilator/board_mirror/board_mirror_capture.txt")
CAPTURE = CAPTURES[0]
OUT_DIR = "verif/board_mirror"

RUN = []          # command prefix, empty for a native g++, wsl.exe words otherwise
BD = BUILD_DIR    # BUILD_DIR as the compiler and the tools see it


class Fail(Exception):
    """An error to print on stderr, then exit with code."""

    def __init__(self, msg, code=1):
        Exception.__init__(self, msg)
        self.msg = msg
        self.code = code


def say_err(msg):
    sys.stdout.flush()
    print(msg, file=sys.stderr)
    sys.stderr.flush()


def run(argv, **kw):
    """Run a command natively or through WSL, return the CompletedProcess."""
    sys.stdout.flush()
    sys.stderr.flush()
    return subprocess.run(RUN + [str(a) for a in argv], **kw)


def wsl_base():
    cmd = ["wsl.exe"]
    if os.environ.get("WSL_DISTRO"):
        cmd += ["-d", os.environ["WSL_DISTRO"]]
    return cmd + ["--cd", REPO, "--exec"]


def wsl_path(path):
    """A Windows path as WSL sees it (wslpath -a)."""
    out = subprocess.check_output(wsl_base() + ["wslpath", "-a", path])
    return out.decode("utf-8", "replace").replace("\r", "").strip()


def is_abs(path):
    return os.path.isabs(path) or re.match(r"^[A-Za-z]:[\\/]", path) is not None


def tool_path(path):
    """A path handed to a tool, translated when the tool runs in WSL."""
    if RUN and is_abs(path):
        return wsl_path(path)
    return path


def setup_compiler():
    global RUN, BD
    if shutil.which("g++"):
        RUN = []
        BD = BUILD_DIR
    elif shutil.which("wsl.exe"):
        RUN = wsl_base()
        probe = subprocess.run(RUN + ["sh", "-c", "command -v g++"],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if probe.returncode != 0:
            raise Fail("error: no g++ in WSL distro '%s'.\n"
                       "  Install it there, or pick a distro that has it: "
                       "WSL_DISTRO=Ubuntu-24.04 python verif/tools/board_mirror.py ...\n"
                       "  (wsl.exe -l -v lists them)"
                       % (os.environ.get("WSL_DISTRO") or "<default>"), 127)
        BD = wsl_path(BUILD_DIR) if is_abs(BUILD_DIR) else BUILD_DIR
    else:
        raise Fail("error: no g++ on PATH and no wsl.exe", 127)


def build(name):
    os.makedirs(BUILD_DIR, exist_ok=True)
    inc = ["-Isw/engine/network/include", "-Isw/engine/shared/include"]
    src = ["verif/tools/%s.cpp" % name]
    if name == "board_pnl":
        inc += ["-Isw/engine/exchange/include", "-Isw/engine/simcore/include"]
        extra = ["sw/engine/exchange/src/orderbook.cpp", "sw/engine/simcore/src/account.cpp"]
    else:
        extra = []
    cmd = (["g++", "-std=c++17", "-O2", "-Wall", "-Wextra"] + inc + src + extra
           + ["sw/engine/network/src/protocol.cpp", "-o", "%s/%s" % (BD, name)])
    rc = run(cmd).returncode
    if rc != 0:
        raise Fail(None, rc)


def read_bytes(path):
    with open(path, "rb") as f:
        return f.read()


def write_bytes(path, data):
    with open(path, "wb") as f:
        f.write(data)


def text_lines(data):
    """Bytes to text lines, carriage returns removed, no line ends."""
    text = data.decode("utf-8", "replace").replace("\r", "")
    lines = text.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    return lines


def decode_capture(capture):
    """Run ouch_decode on a capture, return its stdout bytes, or raise Fail."""
    r = run(["%s/ouch_decode" % BD, tool_path(capture)], stdout=subprocess.PIPE)
    if r.returncode != 0:
        for ln in r.stdout.decode("utf-8", "replace").splitlines():
            if "REJECTED" in ln:
                say_err(ln)
        raise Fail(None, 1)
    return r.stdout


def records_selection(out_dir):
    """The --count N --skip K words from meta.txt, as a list."""
    meta = os.path.join(out_dir, "meta.txt")
    for ln in text_lines(read_bytes(meta)):
        m = re.match(r"^records *: *([0-9]*) \(skip ([0-9]*)\).*", ln)
        if m:
            return ["--count", m.group(1), "--skip", m.group(2)]
    raise Fail("error: no records line in %s/meta.txt" % out_dir)


def need_capture(capture, hint=True):
    if not os.path.isfile(capture):
        raise Fail("error: no capture at %s%s"
                   % (capture, "; run the board_mirror bench first" if hint else ""))


def newest_capture():
    """The capture of the newer run, xsim or Verilator, the xsim path when neither exists."""
    found = [p for p in CAPTURES if os.path.isfile(p)]
    return max(found, key=os.path.getmtime) if found else CAPTURES[0]


def need_fresh_capture(capture):
    """Stop when the RTL or the input frames are newer than a capture that $CAPTURE did not name."""
    if os.environ.get("CAPTURE"):
        return
    sources = [os.path.join(d, n) for d, _, names in os.walk("rtl") for n in names if n.endswith(".sv")]
    sources += [p for p in (OUT_DIR + "/frames.hex",) if os.path.isfile(p)]
    newest = max(sources, key=os.path.getmtime)
    if os.path.getmtime(newest) > os.path.getmtime(capture):
        raise Fail("error: %s is newer than the capture; run the board_mirror bench again, "
                   "or name the capture with CAPTURE" % newest.replace(os.sep, "/"))


def say_capture(capture):
    written = time.strftime("%Y-%m-%d %H:%M", time.localtime(os.path.getmtime(capture)))
    say_err("capture: %s, written %s" % (capture, written))


def need_own_frames(capture):
    """Stop when the bench read a frames file other than OUT_DIR/frames.hex. The name is compared."""
    want = OUT_DIR + "/frames.hex"
    used = ""
    for ln in text_lines(read_bytes(capture)):
        if ln.startswith("# frames "):
            used = ln[len("# frames "):]
            break
    # Verilator in WSL knows an absolute Windows path by its /mnt name
    names = [os.path.normcase(os.path.abspath(p)) for p in (want, tool_path(want))]
    if os.path.normcase(os.path.abspath(used)) not in names:
        raise Fail("error: this capture was made from %s, not from %s; run the board_mirror bench again, "
                   "or name another capture with CAPTURE" % (used or "unknown frames", want))


def need_meta(out_dir):
    if not os.path.isfile(os.path.join(out_dir, "meta.txt")):
        raise Fail("error: no %s/meta.txt; run the stimulus mode first" % out_dir)


def run_model(model_out, extra):
    sys.stdout.flush()
    rc = subprocess.run([sys.executable, "verif/tools/board_model.py", BIN, model_out]
                        + extra).returncode
    if rc != 0:
        raise Fail(None, rc)


#------------------------------------------------------------------------------
# Modes
#------------------------------------------------------------------------------

def mode_stimulus(args, out_dir=None, quiet=False):
    out_dir = out_dir or OUT_DIR
    build("itch_dump")
    os.makedirs(out_dir, exist_ok=True)
    if not args:
        args = ["--count", "60"]
    r = run(["%s/itch_dump" % BD, tool_path(BIN), tool_path(out_dir) + "/"] + args,
            stdout=subprocess.DEVNULL if quiet else None)
    if r.returncode != 0:
        raise Fail(None, r.returncode)
    if not quiet:
        sys.stdout.flush()
        sys.stdout.buffer.write(read_bytes(os.path.join(out_dir, "meta.txt")))
        sys.stdout.buffer.flush()
    return 0


def mode_golden(args):
    golden = OUT_DIR + "/golden.txt"
    need_capture(CAPTURE)
    say_capture(CAPTURE)
    need_own_frames(CAPTURE)
    need_fresh_capture(CAPTURE)
    build("ouch_decode")
    try:
        data = decode_capture(CAPTURE)
    except Fail:
        raise Fail("error: some frames did not decode; golden.txt not written")
    head = ("# board_mirror golden: OUCH orders as the software decodes them\n"
            "# (verif/tools/ouch_decode.cpp, protocol::from_ouch). Written by\n"
            "# verif/tools/board_mirror.py golden; stimulus described in meta.txt.\n"
            "# in=<index of the last ITCH frame sent before the order started>\n")
    os.makedirs(OUT_DIR, exist_ok=True)
    write_bytes(golden, head.encode("ascii") + data.replace(b"\r", b""))
    n = len([ln for ln in text_lines(read_bytes(golden)) if not ln.startswith("#")])
    print("wrote %s (%d orders)" % (golden, n))
    return 0


def mode_check(args):
    golden = OUT_DIR + "/golden.txt"
    need_capture(CAPTURE, hint=False)
    say_capture(CAPTURE)
    need_own_frames(CAPTURE)
    build("ouch_decode")
    if not os.path.isfile(golden):
        raise Fail("error: no %s" % golden)
    want = [ln for ln in text_lines(read_bytes(golden)) if not ln.startswith("#")]
    r = run(["%s/ouch_decode" % BD, tool_path(CAPTURE)], stdout=subprocess.PIPE)
    got = text_lines(r.stdout)
    diff = list(difflib.unified_diff(want, got, golden, CAPTURE, lineterm=""))
    if diff:
        print("\n".join(diff))
        return 1
    print("capture matches %s" % golden)
    return 0


def mode_pnl(args):
    need_capture(CAPTURE)
    say_capture(CAPTURE)
    need_own_frames(CAPTURE)
    need_meta(OUT_DIR)
    sel = records_selection(OUT_DIR)
    build("ouch_decode")
    build("board_pnl")
    name = "board_pnl_orders.%d.txt" % os.getpid()
    tmp = "%s/%s" % (BUILD_DIR, name)    # inside BUILD_DIR, so WSL sees it too
    try:
        try:
            data = decode_capture(CAPTURE)
        except Fail:
            raise Fail("error: some frames did not decode; no report")
        write_bytes(tmp, data)
        rc = run(["%s/board_pnl" % BD, tool_path(BIN), "%s/%s" % (BD, name)]
                 + sel + args).returncode
        if rc != 0:
            return 1
    finally:
        if os.path.exists(tmp):
            os.remove(tmp)
    return 0


def mode_model(args):
    sel = []
    verbose = []
    i = 0
    while i < len(args):
        a = args[i]
        if a in ("--skip", "--count"):
            if len(args) - i < 2:
                raise Fail("error: %s needs a value" % a, 2)
            sel += [a, args[i + 1]]
            i += 2
        elif a == "--verbose":
            verbose.append(a)
            i += 1
        else:
            raise Fail("error: unknown option %s (model takes --skip K --count N --verbose)" % a, 2)
    os.makedirs(BUILD_DIR, exist_ok=True)
    run_model("%s/model_orders.txt" % BUILD_DIR, sel + verbose)
    build("board_pnl")
    # board_pnl runs in WSL, which needs a /mnt path for a Windows one
    rc = run(["%s/board_pnl" % BD, tool_path(BIN), "%s/model_orders.txt" % BD]
             + sel + verbose).returncode
    return rc


def mode_model_check(args):
    need_capture(CAPTURE)
    say_capture(CAPTURE)
    need_own_frames(CAPTURE)
    need_meta(OUT_DIR)
    sel = records_selection(OUT_DIR)
    build("ouch_decode")
    os.makedirs(BUILD_DIR, exist_ok=True)
    chip_txt = "%s/model_check_chip.txt" % BUILD_DIR
    model_txt = "%s/model_check_model.txt" % BUILD_DIR
    try:
        data = decode_capture(CAPTURE)
    except Fail:
        raise Fail("error: some frames did not decode; no comparison")
    write_bytes(chip_txt, data)
    run_model(model_txt, sel)
    chip = [ln for ln in text_lines(read_bytes(chip_txt)) if not ln.startswith("#")]
    model = [ln for ln in text_lines(read_bytes(model_txt)) if not ln.startswith("#")]
    for path, lines in ((chip_txt + ".cmp", chip), (model_txt + ".cmp", model)):
        write_bytes(path, "".join(ln + "\n" for ln in lines).encode("utf-8"))
    nc, nm = len(chip), len(model)
    n = max(nc, nm)
    bad = 0
    for i in range(n):
        c = chip[i] if i < nc else "<none>"
        m = model[i] if i < nm else "<none>"
        if c != m:
            bad += 1
            if bad <= 10:
                print("order %d\n  model: %s\n  chip : %s" % (i + 1, m, c))
    if bad:
        print("model-check: %d of %d lines differ (model %d orders, chip %d orders)"
              % (bad, n, nm, nc))
        return 1
    print("model-check: identical, %d orders (%s)" % (nc, " ".join(sel)))
    return 0


def mode_prove(args):
    global OUT_DIR, CAPTURE
    skip = "20684"    # the market open
    count = "2000"
    i = 0
    while i < len(args):
        a = args[i]
        if a in ("--skip", "--count"):
            if len(args) - i < 2:
                raise Fail("error: %s needs a value" % a, 2)
            if a == "--skip":
                skip = args[i + 1]
            else:
                count = args[i + 1]
            i += 2
        else:
            raise Fail("error: unknown option %s (prove takes --skip K --count N)" % a, 2)
    d = "verif/build/board_mirror_prove"   # inside verif/, so the bench finds it from its build folder
    mode_stimulus(["--skip", skip, "--count", count], out_dir=d, quiet=True)
    print("prove: %s records from record %s, stimulus in %s" % (count, skip, d))
    sys.stdout.flush()
    OUT_DIR = d
    CAPTURE = "%s/capture.txt" % d         # its own file, so golden never picks up this run
    if os.path.isfile(CAPTURE):
        os.remove(CAPTURE)                 # an old one must not pass for this run
    rc = subprocess.run([sys.executable, "verif/run_tb.py", "--sim", "verilator", "board_mirror",
                         "+NO_GOLDEN=1", "+FRAMES=%s/frames.hex" % d, "+LENS=%s/lens.hex" % d,
                         "+GAPS=%s/gaps.hex" % d, "+CAPTURE=%s" % CAPTURE]).returncode
    if rc != 0:
        raise Fail("prove: the board_mirror bench failed, see "
                   "verif/build/logs/verilator/board_mirror.log")
    return mode_model_check([])


HANDLERS = {
    "stimulus": mode_stimulus,
    "golden": mode_golden,
    "check": mode_check,
    "pnl": mode_pnl,
    "model": mode_model,
    "model-check": mode_model_check,
    "prove": mode_prove,
}


def usage():
    print(__doc__.strip("\n").split("\n", 2)[2].strip("\n"))


def main(argv=None):
    global BUILD_DIR, BIN, CAPTURE, OUT_DIR
    argv = sys.argv[1:] if argv is None else argv
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(errors="replace", newline="\n")
        except AttributeError:
            pass
    os.chdir(REPO)
    BUILD_DIR = os.environ.get("BUILD_DIR") or BUILD_DIR
    BIN = os.environ.get("BIN") or BIN
    CAPTURE = os.environ.get("CAPTURE") or newest_capture()
    OUT_DIR = os.environ.get("OUT_DIR") or OUT_DIR
    cmd = argv[0] if argv else ""
    args = argv[1:]
    if cmd in ("-h", "--help"):
        usage()
        return 0
    if cmd not in MODES:
        usage()
        return 2
    try:
        setup_compiler()
        return HANDLERS[cmd](args)
    except Fail as e:
        if e.msg:
            say_err(e.msg)
        return e.code


if __name__ == "__main__":
    sys.exit(main())
