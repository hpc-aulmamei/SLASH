#!/bin/bash
# xsim end-to-end test of the NIC RM datapath (tb_nic_e2e.sv): static bridge,
# NoC model, nic_bd (qdma_noc_rm WIDE + nic_core), cabled ports.
#   run_tb_nic_e2e.sh <work dir> [fast|stress|stall|mix ...]
# Needs Vivado 2025.1 (settings sourced here if xvlog is not on PATH).
set -e
W=${1:?work dir}; shift
MODES=${*:-fast stress stall mix}
HERE=$(cd "$(dirname "$0")" && pwd)
R=$HERE/../rtl
N=$HERE/../../rtl
command -v xvlog > /dev/null || source /nfs/amd/2025.1/Vivado/settings64.sh > /dev/null
CED=${CED:-/nfs/amd/2025.1/Vivado/data/xhub/ced/XilinxCEDStore/ced/Xilinx/IPI/Versal_CPM_QDMA_EP_Design_PartBased/cpm5_qdma_g5x8_st_perf/src/exdes}
mkdir -p "$W" && cd "$W"
xvlog $R/qnoc_lib.v $R/qnoc_crc512.v $R/qnoc_ecc57.v $R/qdma_st_pipe.v $R/qdma_noc_static.v \
      $R/qdma_noc_rm.v $R/qdma_noc_bridge.v $N/nic_bd.v > xvlog.log 2>&1 || { grep -E "ERROR" xvlog.log | head -20; exit 1; }
xvlog -sv $CED/qdma_ecc_enc.sv $N/nic_core.sv $HERE/tb_qdma_noc.sv $HERE/tb_nic_e2e.sv >> xvlog.log 2>&1 || { grep -E "ERROR" xvlog.log | head -20; exit 1; }
xelab -debug off tb_nic_e2e -s tbe > xelab.log 2>&1 || { grep -E "ERROR" xelab.log | head -20; exit 1; }
for m in $MODES; do
    xsim tbe -R --testplusarg MODE=$m > sim_$m.log 2>&1 || true
    grep -E "ERROR|PASS|FAIL|per queue|C2H_STALL|RXQ_PEAK|sent " sim_$m.log | head -40
done
