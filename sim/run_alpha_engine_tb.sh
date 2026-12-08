#!/usr/bin/env bash
#==============================================================================
# Convenience wrapper: run the 'alpha_engine' bench.
#
#   ./sim/run_alpha_engine_tb.sh [+PLUSARG=value ...]
#
# Sources live in sim/filelists/alpha_engine.f and the top module in sim/benches.sh,
# both shared with run_all_tb.sh. Same thing without the wrapper:
#
#   ./sim/run_xsim.sh alpha_engine
#==============================================================================
set -euo pipefail
exec "$(dirname "${BASH_SOURCE[0]}")/run_xsim.sh" alpha_engine "$@"
