#!/usr/bin/env bash
#==============================================================================
# Convenience wrapper: run the 'order_book_crv' bench.
#
#   ./sim/run_order_book_crv_tb.sh [+PLUSARG=value ...]
#
# Sources live in sim/filelists/order_book_crv.f and the top module in sim/benches.sh,
# both shared with run_all_tb.sh. Same thing without the wrapper:
#
#   ./sim/run_xsim.sh order_book_crv
#==============================================================================
set -euo pipefail
exec "$(dirname "${BASH_SOURCE[0]}")/run_xsim.sh" order_book_crv "$@"
