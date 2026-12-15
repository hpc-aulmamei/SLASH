#!/bin/bash
# Run tb_nic_rxq_rate (nic_rxq throughput, back-to-back frames) in xsim.
#   run_tb_nic_rxq_rate.sh <work dir> [frame length ...]
set -e
here=$(cd "$(dirname "$0")" && pwd)
work=${1:?work dir}; shift
export PYTHONPATH="${PYTHONPATH:-}" LD_LIBRARY_PATH="${LD_LIBRARY_PATH:-}"
source /nfs/amd/2025.1/Vivado/settings64.sh
mkdir -p "$work"
cd "$work"
r=${RXQ_RTL:-$here/../rtl/nic_core.sv}
xvlog "$here/../shell/rtl/qnoc_lib.v" > xvlog.log 2>&1 || { grep -E "ERROR" xvlog.log | head -30; exit 1; }
xvlog -sv "$r" "$here/tb_nic_rxq_rate.sv" >> xvlog.log 2>&1 || { grep -E "ERROR|WARNING: \[VRFC" xvlog.log | head -30; exit 1; }
for len in "${@:-9014}"; do
  xelab -generic_top "LEN=$len" -snapshot tb_rate_$len work.tb_nic_rxq_rate > xelab.log 2>&1; if grep -q ERROR xelab.log; then grep ERROR xelab.log | head -30; exit 1; fi
  xsim tb_rate_$len -R > xsim_$len.log 2>&1 || true
  grep -E "RATE|FAIL|Fatal" xsim_$len.log
done
