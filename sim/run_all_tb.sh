#!/usr/bin/env bash
#==============================================================================
# Full regression: every unit testbench plus the full-chip integration bench.
#
#   ./sim/run_all_tb.sh                        all benches under Vivado xsim
#   ./sim/run_all_tb.sh -q                     summary only, no failure excerpts
#   ./sim/run_all_tb.sh +SEED=42               forward a plusarg to every bench
#   ./sim/run_all_tb.sh order_book_crv +NTXN=50000
#                                              run only the named bench(es)
#   ./sim/run_all_tb.sh --quick                skip the slow benches (BENCH_SLOW in
#                                              sim/benches.sh, today board_mirror);
#                                              the summary lists what was skipped
#   ./sim/run_all_tb.sh -j 2                   run up to 2 benches at once (default 1,
#                                              maximum 4)
#
# Usage: run_all_tb.sh [--sim xsim] [-q] [--quick] [-j N] [+PLUSARG=v ...] [bench ...]
#
# --quick and -j combine: "--quick -j 2" is the fast everyday check. A bench named
# on the command line always runs, even a slow one, with or without --quick.
#
# -j N is for a small machine: every bench is a separate xvlog/xelab/xsim process
# chain of roughly 0.5-1 GB, so more than 3 at once on an 8 GB laptop starts to
# swap and gets slower, not faster. Benches never share a writable file (each
# works in sim/xsim_<bench>/, writes its own log, and only `replay` regenerates
# sim/replay_*.hex, which no other bench reads), so any order is safe. With -j the
# table is printed at the end, in the normal bench order, and the slow benches
# start first so they overlap the short ones.
#
# The table has a SECS column (wall time per bench) and ends with the total wall
# time of the whole run.
#
# Any +NAME=value argument is forwarded verbatim to every bench. Benches that do
# not read a given plusarg simply ignore it, so a global +SEED is safe even
# though only the two constrained-random benches act on it.
#
# Bare arguments are treated as bench names, which is how you soak one bench
# without sitting through the whole regression.
#
# Bench list, top modules and source lists all come from sim/benches.sh and
# sim/filelists/.
#
# Exits non-zero if any bench fails or fails to build, so this is safe to gate
# a merge on.
#
# Every bench prints a line of the form
#   <name> : <N> checks, <M> failures
# and this script keys off that. A bench that builds and runs but prints no
# summary line is treated as a FAILURE, not a pass -- otherwise a silently
# broken bench would look green. Any SVA failure in the log ("[SVA-FAIL]",
# from the bind files in tb/sva/) also fails the bench.
#==============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"
source sim/benches.sh

SIM="xsim"
QUIET=0
QUICK=0
JOBS=1
MAX_JOBS=4
PLUSARGS=()
SELECTED=()
SKIPPED=()
USAGE="usage: $0 [--sim xsim] [-q] [--quick] [-j N] [+PLUSARG=v ...] [bench ...]"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --sim)   SIM="${2:-}"; shift 2 ;;
    -q)      QUIET=1; shift ;;
    --quick) QUICK=1; shift ;;
    -j)      JOBS="${2:-}"; shift 2 ;;
    -j[0-9]*) JOBS="${1#-j}"; shift ;;
    +*)      PLUSARGS+=("$1"); shift ;;
    -*)      echo "$USAGE" >&2
             exit 2 ;;
    *)       SELECTED+=("$1"); shift ;;
  esac
done

if ! [[ "$JOBS" =~ ^[0-9]+$ ]] || [[ "$JOBS" -lt 1 ]]; then
  echo "-j needs a number from 1 to $MAX_JOBS" >&2
  exit 2
fi
if [[ "$JOBS" -gt "$MAX_JOBS" ]]; then
  echo "-j $JOBS refused: at most $MAX_JOBS benches at once (each is several simulator processes; more would swamp a small PC)" >&2
  exit 2
fi

# Validate any explicitly named benches before running anything, so a typo fails
# immediately instead of after the rest of the regression has gone by.
if [[ ${#SELECTED[@]} -gt 0 ]]; then
  for b in "${SELECTED[@]}"; do
    if [[ -z "${BENCH_TOP[$b]:-}" ]]; then
      echo "unknown bench '$b'" >&2
      echo "benches: ${BENCH_ORDER[*]}" >&2
      exit 2
    fi
  done
  RUN_LIST=("${SELECTED[@]}")     # named benches always run, slow or not
else
  RUN_LIST=()
  SKIPPED=()
  for b in "${BENCH_ORDER[@]}"; do
    if [[ $QUICK -eq 1 && " ${BENCH_SLOW[*]} " == *" $b "* ]]; then
      SKIPPED+=("$b")
    else
      RUN_LIST+=("$b")
    fi
  done
fi

# --sim is kept only so old docs and habits still work; xsim is the only simulator.
case "$SIM" in
  xsim) RUNNER="sim/run_xsim.sh" ;;
  *)    echo "only xsim is supported (Verilator was retired)" >&2; exit 2 ;;
esac

LOG_DIR="sim/logs/$SIM"
mkdir -p "$LOG_DIR"

total_checks=0
total_fails=0
failed_benches=()
t_start=$(date +%s)

# Each bench leaves one result file here ("status|checks|fails|note|secs"), so
# benches running side by side never write to the same place and the table can
# be printed afterwards in bench order.
RES_DIR="$(mktemp -d)"
trap 'rm -rf "$RES_DIR"' EXIT

# run_bench NAME -- build and run one bench, then write its result file.
# status is ERROR (build or run failed), NOSUM (no summary line), PASS or FAIL.
run_bench() {
  local name="$1"
  local log="$LOG_DIR/${name}.log"
  local t0 status c f summary sva_f cov_n cov_hit note=""
  t0=$(date +%s)

  if [[ "$name" == "replay" ]]; then
    python3 sim/csv_to_itch.py --events 400 --out sim/replay >"$RES_DIR/${name}.pre" 2>&1
  fi

  # ${PLUSARGS[@]+...} guards against an unbound empty array under `set -u`.
  if ! bash "$RUNNER" "$name" ${PLUSARGS[@]+"${PLUSARGS[@]}"} >"$log" 2>&1; then
    status=ERROR; c="-"; f="-"
  else
    # "<name> : N checks, M failures"
    summary=$(grep -oE '[0-9]+ checks, [0-9]+ failures' "$log" | tail -1)
    if [[ -z "$summary" ]]; then
      status=NOSUM; c="?"; f="?"
    else
      c=$(awk '{print $1}' <<<"$summary")
      f=$(awk '{print $3}' <<<"$summary")

      # SVA (tb/sva/, bound from the filelists). A failing assertion prints
      # "[SVA-FAIL]" (or xsim's default "Assertion failed" for a property
      # without an action block) but does not change the bench's own summary
      # line, so it is counted here and fails the bench. Covers print
      # "[SVA-COVER] <scope> <name> <hits>"; the status shows how many were hit.
      sva_f=$(grep -cE '\[SVA-FAIL\]|Assertion failed' "$log")
      cov_n=$(grep -c '\[SVA-COVER\]' "$log")
      cov_hit=$(awk '/\[SVA-COVER\]/ && $NF > 0 { n++ } END { print n + 0 }' "$log")
      f=$((f + sva_f))
      [[ $cov_n -gt 0 ]] && note="  (SVA covers ${cov_hit}/${cov_n} hit)"
      if [[ "$f" -eq 0 ]]; then
        status=PASS
      else
        status=FAIL
        [[ $sva_f -gt 0 ]] && note="  (${sva_f} SVA failures)"
      fi
    fi
  fi
  printf '%s|%s|%s|%s|%s\n' "$status" "$c" "$f" "$note" "$(( $(date +%s) - t0 ))" \
    >"$RES_DIR/${name}.res"
}

# report_bench NAME -- print the table row (and failure excerpt) for one bench
# from its result file and add it to the totals.
report_bench() {
  local name="$1"
  local log="$LOG_DIR/${name}.log"
  local status c f note secs text

  # A missing result file means the bench job died before finishing (killed,
  # Ctrl-C); that is a failure, never a silent pass.
  if ! IFS='|' read -r status c f note secs 2>/dev/null <"$RES_DIR/${name}.res"; then
    status=LOST; c="-"; f="-"; note=""; secs="-"
  fi

  [[ -f "$RES_DIR/${name}.pre" ]] && cat "$RES_DIR/${name}.pre"

  case "$status" in
    ERROR) text="BUILD/RUN ERROR" ;;
    NOSUM) text="NO SUMMARY LINE" ;;
    LOST)  text="NO RESULT (job did not finish)" ;;
    PASS)  text="PASS${note}" ;;
    *)     text="FAIL${note}" ;;
  esac
  printf '%-28s %10s %8s %6s   %s\n' "$name" "$c" "$f" "$secs" "$text"

  case "$status" in
    ERROR|NOSUM|LOST)
      failed_benches+=("$name")
      total_fails=$((total_fails + 1))
      [[ $status == ERROR && $QUIET -eq 0 ]] && tail -15 "$log" | sed 's/^/    /'
      ;;
    *)
      total_checks=$((total_checks + c))
      total_fails=$((total_fails + f))
      if [[ $status == FAIL ]]; then
        failed_benches+=("$name")
        [[ $QUIET -eq 0 ]] && grep -E '\[FAIL\]|\[SVA-FAIL\]|Assertion failed' "$log" | head -20 | sed 's/^/    /'
      fi
      ;;
  esac
}

echo "simulator: $SIM"
[[ ${#PLUSARGS[@]} -gt 0 ]] && echo "plusargs : ${PLUSARGS[*]}"
[[ $JOBS -gt 1 ]] && echo "parallel : up to $JOBS benches at a time; the table is printed when all are done"
[[ ${#SKIPPED[@]} -gt 0 ]] && echo "QUICK RUN: skipping slow bench(es): ${SKIPPED[*]}"
echo
printf '%-28s %10s %8s %6s   %s\n' "BENCH" "CHECKS" "FAILS" "SECS" "STATUS"
printf '%s\n' "-----------------------------------------------------------------------"

if [[ $JOBS -eq 1 ]]; then
  for name in "${RUN_LIST[@]}"; do
    run_bench "$name"
    report_bench "$name"
  done
else
  # Slow benches first, so they overlap the short ones instead of being left
  # as the last job running alone.
  LAUNCH=()
  for name in "${RUN_LIST[@]}"; do
    [[ " ${BENCH_SLOW[*]} " == *" $name "* ]] && LAUNCH+=("$name")
  done
  for name in "${RUN_LIST[@]}"; do
    [[ " ${BENCH_SLOW[*]} " == *" $name "* ]] || LAUNCH+=("$name")
  done
  for name in "${LAUNCH[@]}"; do
    while [[ $(jobs -r | wc -l) -ge $JOBS ]]; do wait -n; done
    run_bench "$name" &
  done
  wait
  for name in "${RUN_LIST[@]}"; do
    report_bench "$name"
  done
fi

wall=$(( $(date +%s) - t_start ))
printf '%s\n' "-----------------------------------------------------------------------"
printf '%-28s %10s %8s %6s\n' "TOTAL" "$total_checks" "$total_fails" "$wall"
echo "wall time: ${wall} s (-j $JOBS)"

quick_note=""
[[ ${#SKIPPED[@]} -gt 0 ]] && quick_note="  -- QUICK RUN, NOT A FULL REGRESSION: skipped ${SKIPPED[*]}"

if [[ ${#failed_benches[@]} -eq 0 ]]; then
  echo
  echo "REGRESSION PASSED  ($total_checks checks across ${#RUN_LIST[@]} benches, $SIM)${quick_note}"
  echo "Logs in $LOG_DIR/"
  exit 0
else
  echo
  echo "REGRESSION FAILED  -> ${failed_benches[*]}${quick_note}"
  echo "Logs in $LOG_DIR/"
  exit 1
fi
