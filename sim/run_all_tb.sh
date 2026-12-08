#!/usr/bin/env bash
#==============================================================================
# Full regression: every unit testbench plus the full-chip integration bench.
#
#   ./sim/run_all_tb.sh                        all benches under Vivado xsim
#   ./sim/run_all_tb.sh -q                     summary only, no failure excerpts
#   ./sim/run_all_tb.sh +SEED=42               forward a plusarg to every bench
#   ./sim/run_all_tb.sh order_book_crv +NTXN=50000
#                                              run only the named bench(es)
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
PLUSARGS=()
SELECTED=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --sim) SIM="${2:-}"; shift 2 ;;
    -q)    QUIET=1; shift ;;
    +*)    PLUSARGS+=("$1"); shift ;;
    -*)    echo "usage: $0 [--sim xsim] [-q] [+PLUSARG=v ...] [bench ...]" >&2
           exit 2 ;;
    *)     SELECTED+=("$1"); shift ;;
  esac
done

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
  RUN_LIST=("${SELECTED[@]}")
else
  RUN_LIST=("${BENCH_ORDER[@]}")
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

echo "simulator: $SIM"
[[ ${#PLUSARGS[@]} -gt 0 ]] && echo "plusargs : ${PLUSARGS[*]}"
echo
printf '%-28s %10s %8s   %s\n' "BENCH" "CHECKS" "FAILS" "STATUS"
printf '%s\n' "-----------------------------------------------------------------"

for name in "${RUN_LIST[@]}"; do
  log="$LOG_DIR/${name}.log"

  if [[ "$name" == "replay" ]]; then
    python3 sim/csv_to_itch.py --events 400 --out sim/replay
  fi

  # ${PLUSARGS[@]+...} guards against an unbound empty array under `set -u`.
  if ! bash "$RUNNER" "$name" ${PLUSARGS[@]+"${PLUSARGS[@]}"} >"$log" 2>&1; then
    printf '%-28s %10s %8s   %s\n' "$name" "-" "-" "BUILD/RUN ERROR"
    failed_benches+=("$name")
    total_fails=$((total_fails + 1))
    [[ $QUIET -eq 0 ]] && tail -15 "$log" | sed 's/^/    /'
    continue
  fi

  # "<name> : N checks, M failures"
  summary=$(grep -oE '[0-9]+ checks, [0-9]+ failures' "$log" | tail -1)
  if [[ -z "$summary" ]]; then
    printf '%-28s %10s %8s   %s\n' "$name" "?" "?" "NO SUMMARY LINE"
    failed_benches+=("$name")
    total_fails=$((total_fails + 1))
    continue
  fi

  c=$(awk '{print $1}' <<<"$summary")
  f=$(awk '{print $3}' <<<"$summary")

  # SVA (tb/sva/, bound from the filelists). A failing assertion prints
  # "[SVA-FAIL]" (or xsim's default "Assertion failed" for a property without
  # an action block) but does not change the bench's own summary line, so it
  # is counted here and fails the bench. Covers print
  # "[SVA-COVER] <scope> <name> <hits>"; the status shows how many were hit.
  sva_f=$(grep -cE '\[SVA-FAIL\]|Assertion failed' "$log")
  cov_n=$(grep -c '\[SVA-COVER\]' "$log")
  cov_hit=$(awk '/\[SVA-COVER\]/ && $NF > 0 { n++ } END { print n + 0 }' "$log")
  f=$((f + sva_f))
  total_checks=$((total_checks + c))
  total_fails=$((total_fails + f))
  note=""
  [[ $cov_n -gt 0 ]] && note="  (SVA covers ${cov_hit}/${cov_n} hit)"

  if [[ "$f" -eq 0 ]]; then
    printf '%-28s %10s %8s   %s\n' "$name" "$c" "$f" "PASS${note}"
  else
    [[ $sva_f -gt 0 ]] && note="  (${sva_f} SVA failures)"
    printf '%-28s %10s %8s   %s\n' "$name" "$c" "$f" "FAIL${note}"
    failed_benches+=("$name")
    [[ $QUIET -eq 0 ]] && grep -E '\[FAIL\]|\[SVA-FAIL\]|Assertion failed' "$log" | head -20 | sed 's/^/    /'
  fi
done

printf '%s\n' "-----------------------------------------------------------------"
printf '%-28s %10s %8s\n' "TOTAL" "$total_checks" "$total_fails"

if [[ ${#failed_benches[@]} -eq 0 ]]; then
  echo
  echo "REGRESSION PASSED  ($total_checks checks across ${#RUN_LIST[@]} benches, $SIM)"
  echo "Logs in $LOG_DIR/"
  exit 0
else
  echo
  echo "REGRESSION FAILED  -> ${failed_benches[*]}"
  echo "Logs in $LOG_DIR/"
  exit 1
fi
