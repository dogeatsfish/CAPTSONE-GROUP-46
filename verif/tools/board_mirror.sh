#!/usr/bin/env bash
#==============================================================================
# Stimulus and golden file for the board_mirror bench.
#
#   ./verif/tools/board_mirror.sh stimulus [itch_dump options]
#       Build verif/tools/itch_dump and write verif/board_mirror/{frames,lens,gaps}.hex
#       and meta.txt from $BIN (default: the first 60 records of
#       sw/data_pipeline/data/synthetic_mbo_stream.bin, SCALE 1.0, gaps capped
#       at 50 us). Options go straight to itch_dump: --count N --skip K
#       --scale S --max-gap-us G.
#
#   ./verif/tools/board_mirror.sh golden
#       Build verif/tools/ouch_decode, decode the capture of the last bench run
#       ($CAPTURE) with the software's from_ouch() and write
#       verif/board_mirror/golden.txt. Refuses if any frame fails to decode.
#
#   ./verif/tools/board_mirror.sh check
#       Decode $CAPTURE and diff it against golden.txt (exit 1 on a difference).
#
# Typical regeneration after an intended change (RTL behaviour, or the wire
# protocol in sw/engine/network/src/protocol.cpp):
#   ./verif/tools/board_mirror.sh stimulus      # only if the input side changed
#   python verif/run_tb.py board_mirror          # M7 fails against the old golden
#   ./verif/tools/board_mirror.sh golden
#   python verif/run_tb.py board_mirror          # passes
#
# Both tools compile sw/engine/network/src/protocol.cpp in read-only; nothing
# is written under sw/. Binaries go to $BUILD_DIR (default verif/build/tools,
# gitignored). With g++ on PATH (Linux, macOS, WSL) it is used directly. From
# Git Bash on Windows, which has no g++, the compile and the runs go through
# WSL (`wsl.exe`, distro $WSL_DISTRO or the default one), which needs g++
# installed there (`sudo apt install g++`).
#==============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

BUILD_DIR="${BUILD_DIR:-verif/build/tools}"
BIN="${BIN:-sw/data_pipeline/data/synthetic_mbo_stream.bin}"
CAPTURE="${CAPTURE:-verif/build/xsim/board_mirror/board_mirror_capture.txt}"
OUT_DIR="verif/board_mirror"
GOLDEN="$OUT_DIR/golden.txt"

# Run a command natively or through WSL. Paths handed to it are relative to
# the repo root (wsl.exe keeps the current directory), except BUILD_DIR, which
# may be absolute and is translated once below.
if command -v g++ >/dev/null 2>&1; then
  RUN=()
  BD="$BUILD_DIR"
elif command -v wsl.exe >/dev/null 2>&1; then
  RUN=(wsl.exe ${WSL_DISTRO:+-d "$WSL_DISTRO"} --)
  if ! "${RUN[@]}" sh -c 'command -v g++' >/dev/null 2>&1; then
    echo "error: no g++ in WSL distro '${WSL_DISTRO:-<default>}'." >&2
    echo "  Install it there, or pick a distro that has it: WSL_DISTRO=Ubuntu-24.04 $0 ..." >&2
    echo "  (wsl.exe -l -v lists them)" >&2
    exit 127
  fi
  if [[ "$BUILD_DIR" = /* ]]; then
    BD="$(wsl.exe ${WSL_DISTRO:+-d "$WSL_DISTRO"} -- wslpath -a "$(cygpath -w "$BUILD_DIR")" | tr -d '\r')"
  else
    BD="$BUILD_DIR"
  fi
else
  echo "error: no g++ on PATH and no wsl.exe" >&2
  exit 127
fi

# "${RUN[@]}" on an empty array trips `set -u` in bash 3.2 (macOS).
run() {
  if [[ ${#RUN[@]} -gt 0 ]]; then "${RUN[@]}" "$@"; else "$@"; fi
}

build() {
  mkdir -p "$BUILD_DIR"
  run g++ -std=c++17 -O2 -Wall -Wextra \
    -Isw/engine/network/include -Isw/engine/shared/include \
    "verif/tools/$1.cpp" sw/engine/network/src/protocol.cpp -o "$BD/$1"
}

cmd="${1:-}"
[[ $# -gt 0 ]] && shift

case "$cmd" in
  stimulus)
    build itch_dump
    mkdir -p "$OUT_DIR"
    if [[ $# -eq 0 ]]; then set -- --count 60; fi
    run "$BD/itch_dump" "$BIN" "$OUT_DIR/" "$@"
    cat "$OUT_DIR/meta.txt"
    ;;
  golden)
    [[ -f "$CAPTURE" ]] || { echo "error: no capture at $CAPTURE; run the board_mirror bench first" >&2; exit 1; }
    build ouch_decode
    tmp="$(mktemp)"
    if ! run "$BD/ouch_decode" "$CAPTURE" > "$tmp"; then
      grep REJECTED "$tmp" >&2 || true
      rm -f "$tmp"
      echo "error: some frames did not decode; golden.txt not written" >&2
      exit 1
    fi
    {
      echo "# board_mirror golden: OUCH orders as the software decodes them"
      echo "# (verif/tools/ouch_decode.cpp, protocol::from_ouch). Written by"
      echo "# verif/tools/board_mirror.sh golden; stimulus described in meta.txt."
      echo "# in=<index of the last ITCH frame sent before the order started>"
      tr -d '\r' < "$tmp"
    } > "$GOLDEN"
    rm -f "$tmp"
    echo "wrote $GOLDEN ($(grep -vc '^#' "$GOLDEN") orders)"
    ;;
  check)
    [[ -f "$CAPTURE" ]] || { echo "error: no capture at $CAPTURE" >&2; exit 1; }
    build ouch_decode
    rc=0
    diff -u <(grep -v '^#' "$GOLDEN") <(run "$BD/ouch_decode" "$CAPTURE" | tr -d '\r') || rc=1
    [[ $rc -eq 0 ]] && echo "capture matches $GOLDEN"
    exit $rc
    ;;
  *)
    sed -n '3,18p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
    ;;
esac
