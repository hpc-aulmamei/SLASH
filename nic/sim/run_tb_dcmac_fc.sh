#!/bin/bash
# Run tb_dcmac_fc (dcmac_rx_path / dcmac_tx_path flow control, XPM models) in xsim on the build host.
#   run_tb_dcmac_fc.sh <work dir>
set -e
here=$(cd "$(dirname "$0")" && pwd)
work=${1:?work dir}
export PYTHONPATH="${PYTHONPATH:-}" LD_LIBRARY_PATH="${LD_LIBRARY_PATH:-}"
source /nfs/amd/2025.1/Vivado/settings64.sh
mkdir -p "$work"
cd "$work"
r=$here/../rtl/dcmac
x=$XILINX_VIVADO/data/ip/xpm
xvlog -sv "$x/xpm_cdc/hdl/xpm_cdc.sv" "$x/xpm_memory/hdl/xpm_memory.sv" "$x/xpm_fifo/hdl/xpm_fifo.sv" \
    > xvlog.log 2>&1 || { grep -E "ERROR" xvlog.log | head -30; exit 1; }
xvlog "$XILINX_VIVADO/data/verilog/src/glbl.v" "$r/dcmac_rx_path.v" "$r/dcmac_tx_path.v" "$r/dcmac_tx_cdc.v" \
    >> xvlog.log 2>&1 || { grep -E "ERROR" xvlog.log | head -30; exit 1; }
xvlog -sv "$r/rx_fcs_filter.sv" "$r/axis_skid.sv" "$here/tb_dcmac_fc.sv" \
    >> xvlog.log 2>&1 || { grep -E "ERROR|WARNING: \[VRFC" xvlog.log | head -30; exit 1; }
xelab -snapshot tb_dcmac_fc work.tb_dcmac_fc work.glbl -L unisims_ver > xelab.log 2>&1
if grep -q ERROR xelab.log; then grep ERROR xelab.log | head -30; exit 1; fi
xsim tb_dcmac_fc -R > xsim.log 2>&1 || true
grep -v "^Info\|^Time\|^INFO\|^\s*$\|^#" xsim.log | tail -40
