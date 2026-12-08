#!/usr/bin/env bash
#==============================================================================
# Convenience wrapper: run the 'risk_gateway' bench.
#
#   ./sim/run_risk_gateway_tb.sh [+PLUSARG=value ...]
#
# Sources live in sim/filelists/risk_gateway.f and the top module in sim/benches.sh,
# both shared with run_all_tb.sh. Same thing without the wrapper:
#
#   ./sim/run_xsim.sh risk_gateway
#==============================================================================
set -euo pipefail
exec "$(dirname "${BASH_SOURCE[0]}")/run_xsim.sh" risk_gateway "$@"
