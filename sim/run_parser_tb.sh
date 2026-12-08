#!/usr/bin/env bash
#==============================================================================
# Convenience wrapper: run the 'parser' bench.
#
#   ./sim/run_parser_tb.sh [+PLUSARG=value ...]
#
# Sources live in sim/filelists/parser.f and the top module in sim/benches.sh,
# both shared with run_all_tb.sh. Same thing without the wrapper:
#
#   ./sim/run_xsim.sh parser
#==============================================================================
set -euo pipefail
exec "$(dirname "${BASH_SOURCE[0]}")/run_xsim.sh" parser "$@"
