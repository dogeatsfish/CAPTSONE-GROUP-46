#!/usr/bin/env bash
#==============================================================================
# CRV seed regression -- run BOTH constrained-random benches across many seeds
# under Vivado xsim, never stopping on a failure, then report which seeds failed.
#
#   ./sim/regression_crv.sh                    seeds 1..20 (default)
#   ./sim/regression_crv.sh --seeds 1 100      seeds 1..100
#   ./sim/regression_crv.sh +NPKT_C=400        forward extra plusargs to every run
#   ./sim/regression_crv.sh --seeds 1 50 +NTXN=20000
#
# The two CRV benches (order_book_crv, integration_crv) are the only ones that
# read +SEED, so this is the targeted version of `run_all_tb.sh +SEED=$s`.
#
# Unlike a rebuild-per-seed loop, each bench is ELABORATED ONCE and the snapshot
# is re-run per seed (seeds only change runtime plusargs, not the design), so a
# 20-seed sweep is ~2 builds + 40 fast sims instead of 40 full builds.
#
# Coverage: each bench fails a seed itself if a required covergroup bin is empty,
# and prints "coverage total: N%", which is shown per seed here. Each seed also
# writes an xsim functional-coverage database (-cov_db_name seed<N>); after the
# sweep, xcrg merges them per bench and the merged score per covergroup is
# printed, plus any coverpoint or cross that no seed fully covered. The text
# report is sim/xsim_regression_<bench>/xcrg_report/.
#
# SVA: a seed also fails if its log has any "[SVA-FAIL]" line (bind files in
# tb/sva/, listed in the bench filelists).
#
# xsim-only: uses the same xvlog/xelab/xsim incantation as sim/run_xsim.sh
# (name-only -work, ../.. relative filelist, plusargs via a -f response file to
# dodge the xsim '=' CLI bug). Requires the Vivado toolchain on PATH.
#==============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"
source sim/benches.sh

LO=1
HI=20
EXTRA=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --seeds) LO="${2:?}"; HI="${3:?}"; shift 3 ;;
    +*)      EXTRA+=("$1"); shift ;;
    -h|--help)
      echo "usage: $0 [--seeds LO HI] [+PLUSARG=v ...]" >&2; exit 0 ;;
    *) echo "usage: $0 [--seeds LO HI] [+PLUSARG=v ...]" >&2; exit 2 ;;
  esac
done

for tool in xvlog xelab xsim; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "ERROR: '$tool' not on PATH. Source Vivado's settings64.sh first." >&2
    exit 127
  }
done

BENCHES=(order_book_crv integration_crv)

FAILS=()          # human-readable "seed N  bench  detail" lines
runs=0

echo "CRV regression: seeds ${LO}..${HI}, benches: ${BENCHES[*]}"
[[ ${#EXTRA[@]} -gt 0 ]] && echo "extra plusargs: ${EXTRA[*]}"
echo

for b in "${BENCHES[@]}"; do
  TOP="${BENCH_TOP[$b]}"
  SNAP="${TOP}_snap"
  WD="sim/xsim_regression_${b}"    # sim/xsim_* is gitignored

  rm -rf "$WD"; mkdir -p "$WD"
  sed -E 's#^([^# ].*)#../../\1#' "sim/filelists/${b}.f" > "$WD/files.f"

  echo ">>> building $b ($TOP) ..."
  if ! ( cd "$WD" \
         && xvlog -sv -work work -i ../../rtl/common -f files.f -log xvlog.log >/dev/null 2>&1 \
         && xelab --timescale 1ns/1ps -s "$SNAP" "work.${TOP}" -log xelab.log >/dev/null 2>&1 ); then
    echo "    BUILD FAILED -- see $WD/xvlog.log and $WD/xelab.log"
    for s in $(seq "$LO" "$HI"); do FAILS+=("seed $s  $b  BUILD-ERROR"); done
    continue
  fi

  for s in $(seq "$LO" "$HI"); do
    runs=$((runs + 1))
    # Response file: one token per line; dodges the xsim '=' plusarg CLI bug.
    { printf -- '-testplusarg\nSEED=%s\n' "$s"
      for e in ${EXTRA[@]+"${EXTRA[@]}"}; do printf -- '-testplusarg\n%s\n' "${e#+}"; done
      printf -- '-cov_db_name\nseed%s\n-runall\n' "$s"
    } > "$WD/seed.f"

    ( cd "$WD" && xsim "$SNAP" -f seed.f -log "run_seed${s}.log" >/dev/null 2>&1 )

    summary=$(grep -oE '[0-9]+ checks, [0-9]+ failures' "$WD/run_seed${s}.log" | tail -1)
    cov=$(grep -oE 'coverage total: [0-9.]+%' "$WD/run_seed${s}.log" | tail -1 | awk '{print $3}')
    [[ -n "$cov" ]] && summary="$summary, coverage $cov"
    if [[ -z "$summary" ]]; then
      printf '  seed %-4s %-17s NO SUMMARY (crash/timeout? see %s)\n' "$s" "$b" "$WD/run_seed${s}.log"
      FAILS+=("seed $s  $b  NO-SUMMARY")
    else
      f=$(awk '{print $3}' <<<"$summary")
      # SVA failures (tb/sva/) do not change the bench's summary line; count
      # them separately and fail the seed on any (same rule as run_all_tb.sh).
      sva_f=$(grep -cE '\[SVA-FAIL\]|Assertion failed' "$WD/run_seed${s}.log")
      if [[ "$sva_f" -ne 0 ]]; then
        summary="$summary, ${sva_f} SVA failures"
        f=$((f + sva_f))
      fi
      if [[ "$f" -ne 0 ]]; then
        printf '  seed %-4s %-17s FAIL  (%s)\n' "$s" "$b" "$summary"
        FAILS+=("seed $s  $b  ($summary)")
      else
        printf '  seed %-4s %-17s ok    (%s)\n' "$s" "$b" "$summary"
      fi
    fi
  done

  # Merge this bench's per-seed coverage databases.
  dbs=()
  for s in $(seq "$LO" "$HI"); do
    [[ -d "$WD/xsim.covdb/seed${s}" ]] && dbs+=(-cov_db_name "seed${s}")
  done
  if [[ ${#dbs[@]} -eq 0 ]]; then
    echo "  merged coverage: no coverage databases written"
  elif ( cd "$WD" && xcrg -cov_db_dir . "${dbs[@]}" -merge_dir xcrg_merged \
           -merge_db_name merged -report_format text -report_dir xcrg_report \
           -log xcrg.log >/dev/null 2>&1 ); then
    rpt="$WD/xcrg_report/functionalCoverageReport/xcrg_func_cov_report.txt"
    echo "  merged coverage ($(( ${#dbs[@]} / 2 )) seeds), xcrg score per covergroup:"
    # Total Summary rows: "<covergroup>  ,<score>  ,..."
    awk -F, '/Total Summary/ {t=1} /CoverGroups Summary/ {t=0}
             t && $1 ~ /[A-Za-z0-9_]::[A-Za-z0-9_]/ {gsub(/ /, "", $1); gsub(/ /, "", $2); printf "    %-40s %s%%\n", $1, $2}' "$rpt"
    # Coverpoint/cross rows: Name, TableTag, Expected, Uncovered, Covered,
    # Percent, Goal, Weight. Weight-0 coverpoints are informational.
    gaps=$(awk -F, 'NF > 8 && $2 ~ /[A-Za-z]/ && $3 ~ /^[0-9 ]+$/ && $4 + 0 > 0 && $8 + 0 > 0 {
                      gsub(/ /, "", $1); gsub(/ /, "", $2);
                      printf "    %-40s %s of %s bins never hit\n", $2, $4 + 0, $3 + 0 }' "$rpt")
    if [[ -n "$gaps" ]]; then
      echo "  not covered by any seed:"
      echo "$gaps"
    else
      echo "  every bin covered by at least one seed"
    fi
  else
    echo "  merged coverage: xcrg failed, see $WD/xcrg.log"
  fi
done

echo
echo "================= CRV REGRESSION SUMMARY ================="
echo "seeds ${LO}..${HI}  benches: ${BENCHES[*]}  ($runs runs, xsim)"
if [[ ${#FAILS[@]} -eq 0 ]]; then
  echo "ALL PASSED"
  echo "logs in sim/xsim_regression_<bench>/run_seed<N>.log"
  exit 0
else
  echo "FAILURES (${#FAILS[@]}):"
  printf '  %s\n' "${FAILS[@]}"
  echo
  echo "failing seeds: $(printf '%s\n' "${FAILS[@]}" | awk '{print $2}' | sort -un | tr '\n' ' ')"
  echo "logs in sim/xsim_regression_<bench>/run_seed<N>.log"
  exit 1
fi
