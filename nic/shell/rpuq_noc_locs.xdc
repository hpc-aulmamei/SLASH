# ##################################################################################################
#  The MIT License (MIT)
#  Copyright (c) 2026 Advanced Micro Devices, Inc. All rights reserved.
#
#  Permission is hereby granted, free of charge, to any person obtaining a copy of this software
#  and associated documentation files (the "Software"), to deal in the Software without restriction,
#  including without limitation the rights to use, copy, modify, merge, publish, distribute,
#  sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is
#  furnished to do so, subject to the following conditions:
#
#  The above copyright notice and this permission notice shall be included in all copies or
#  substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT
# NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
# NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM,
# DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
# ##################################################################################################

# RPU QDMA mastering (nic/shell/patch_rpuq.py): NoC site locks
# PL NMU/NSU sites copied from the NIC static's routed NoC solution (NIC_BDF_BAR=1 build, impl_1/top_wrapper.ncr).
# Without them the first build with the RPU path failed NoC placement (Place 30-1866, qnoc_rm_nsu/M02_AXIS_nsu); locking keeps the known-good layout.
set_property LOC NOC_NMU512_X0Y2 [get_cells -hierarchical -filter {NAME =~ top_i/static_region/aved/base_logic/axi_noc_rpuq/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X0Y1 [get_cells -hierarchical -filter {NAME =~ top_i/static_region/aved/base_logic/axi_noc_0/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X0Y10 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/sl2noc_2/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X0Y12 [get_cells -hierarchical -filter {NAME =~ top_i/slash/qdma_slave_bridge_noc/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X0Y13 [get_cells -hierarchical -filter {NAME =~ top_i/slash/ddr_noc_3/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X0Y14 [get_cells -hierarchical -filter {NAME =~ top_i/slash/noc_virt_02/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X0Y15 [get_cells -hierarchical -filter {NAME =~ top_i/slash/hbm_vnoc_05/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X0Y16 [get_cells -hierarchical -filter {NAME =~ top_i/slash/hbm_vnoc_04/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X0Y17 [get_cells -hierarchical -filter {NAME =~ top_i/slash/noc_virt_03/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X0Y3 [get_cells -hierarchical -filter {NAME =~ top_i/static_region/aved/qnoc_nmu/inst/S02_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X0Y4 [get_cells -hierarchical -filter {NAME =~ top_i/static_region/aved/qnoc_nmu/inst/S00_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X0Y5 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/sl2noc_7/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X0Y6 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/sl2noc_0/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X0Y7 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/dummy_noc_m_1/inst/S00_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X0Y8 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/dummy_noc_m_2/inst/S00_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X0Y9 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/dummy_noc_m_6/inst/S00_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X1Y10 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/noc_virt_2/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X1Y12 [get_cells -hierarchical -filter {NAME =~ top_i/slash/noc_virt_00/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X1Y13 [get_cells -hierarchical -filter {NAME =~ top_i/slash/dcmac_axis_noc_2/inst/S00_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X1Y14 [get_cells -hierarchical -filter {NAME =~ top_i/slash/dcmac_axis_noc_6/inst/S00_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X1Y15 [get_cells -hierarchical -filter {NAME =~ top_i/slash/ddr_noc_0/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X1Y16 [get_cells -hierarchical -filter {NAME =~ top_i/slash/hbm_vnoc_02/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X1Y17 [get_cells -hierarchical -filter {NAME =~ top_i/slash/hbm_vnoc_03/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X1Y3 [get_cells -hierarchical -filter {NAME =~ top_i/static_region/aved/qnoc_nmu/inst/S01_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X1Y5 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/noc_virt_4/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X1Y6 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/sl2noc_1/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X1Y7 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/dummy_noc_m_5/inst/S00_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X1Y8 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/dummy_noc_m_3/inst/S00_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X1Y9 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/dummy_noc_m_7/inst/S00_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X2Y10 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/sl2noc_5/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X2Y11 [get_cells -hierarchical -filter {NAME =~ top_i/slash/hbm_vnoc_07/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X2Y12 [get_cells -hierarchical -filter {NAME =~ top_i/slash/ddr_noc_2/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X2Y13 [get_cells -hierarchical -filter {NAME =~ top_i/slash/dcmac_axis_noc_1/inst/S00_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X2Y14 [get_cells -hierarchical -filter {NAME =~ top_i/slash/dcmac_axis_noc_0/inst/S00_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X2Y15 [get_cells -hierarchical -filter {NAME =~ top_i/slash/axi_noc_1/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X2Y16 [get_cells -hierarchical -filter {NAME =~ top_i/slash/dcmac_axis_noc_5/inst/S00_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X2Y17 [get_cells -hierarchical -filter {NAME =~ top_i/slash/dcmac_axis_noc_7/inst/S00_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X2Y4 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/qnoc_rm_nmu/inst/S00_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X2Y5 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/noc_virt_1/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X2Y6 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/noc_virt_0/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X2Y7 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/sl2noc_4/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X2Y8 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/sl2noc_3/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X2Y9 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/dummy_noc_m_4/inst/S00_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X3Y10 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/noc_virt_3/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X3Y12 [get_cells -hierarchical -filter {NAME =~ top_i/slash/hbm_vnoc_06/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X3Y13 [get_cells -hierarchical -filter {NAME =~ top_i/slash/dcmac_axis_noc_4/inst/S00_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X3Y14 [get_cells -hierarchical -filter {NAME =~ top_i/slash/dcmac_axis_noc_3/inst/S00_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X3Y15 [get_cells -hierarchical -filter {NAME =~ top_i/slash/ddr_noc_1/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X3Y16 [get_cells -hierarchical -filter {NAME =~ top_i/slash/hbm_vnoc_00/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X3Y17 [get_cells -hierarchical -filter {NAME =~ top_i/slash/hbm_vnoc_01/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X3Y4 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/qnoc_rm_nmu/inst/S01_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X3Y5 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/qnoc_rm_nmu/inst/S02_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X3Y6 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/qnoc_rm_nmu/inst/S03_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X3Y7 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/dummy_noc_m_0/inst/S00_AXIS_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NMU512_X3Y8 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/sl2noc_6/inst/S00_AXI_nmu/*/NOC_NMU512_INST}]
set_property LOC NOC_NSU512_X0Y0 [get_cells -hierarchical -filter {NAME =~ top_i/static_region/noc/axi_noc_cips/inst/M00_AXI_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X0Y10 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/dummy_noc_1/inst/M00_AXIS_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X0Y12 [get_cells -hierarchical -filter {NAME =~ top_i/slash/dcmac_axis_noc_s_5/inst/M00_AXIS_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X0Y2 [get_cells -hierarchical -filter {NAME =~ top_i/static_region/aved/qnoc_nsu/inst/M00_AXIS_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X0Y3 [get_cells -hierarchical -filter {NAME =~ top_i/static_region/aved/qnoc_nsu/inst/M01_AXIS_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X0Y4 [get_cells -hierarchical -filter {NAME =~ top_i/static_region/aved/qnoc_nsu/inst/M03_AXIS_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X0Y6 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/dummy_noc_3/inst/M00_AXIS_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X0Y7 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/axi_noc_0/inst/M00_AXI_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X0Y9 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/dummy_noc_4/inst/M00_AXIS_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X1Y10 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/dummy_noc_5/inst/M00_AXIS_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X1Y12 [get_cells -hierarchical -filter {NAME =~ top_i/slash/dcmac_axis_noc_s_0/inst/M00_AXIS_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X1Y14 [get_cells -hierarchical -filter {NAME =~ top_i/slash/axi_noc_0/inst/M00_AXI_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X1Y16 [get_cells -hierarchical -filter {NAME =~ top_i/slash/dcmac_axis_noc_s_7/inst/M00_AXIS_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X1Y5 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/axi_noc_5/inst/M00_AXI_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X1Y6 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/qnoc_rm_nsu/inst/M02_AXIS_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X1Y7 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/dummy_noc_2/inst/M00_AXIS_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X1Y9 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/axi_noc_3/inst/M00_AXI_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X2Y1 [get_cells -hierarchical -filter {NAME =~ top_i/static_region/clk_rst_shell/axi_noc_0/inst/M00_AXI_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X2Y12 [get_cells -hierarchical -filter {NAME =~ top_i/slash/dcmac_axis_noc_s_4/inst/M00_AXIS_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X2Y13 [get_cells -hierarchical -filter {NAME =~ top_i/slash/dcmac_axis_noc_s_6/inst/M00_AXIS_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X2Y14 [get_cells -hierarchical -filter {NAME =~ top_i/slash/dcmac_axis_noc_s_3/inst/M00_AXIS_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X2Y15 [get_cells -hierarchical -filter {NAME =~ top_i/slash/dcmac_axis_noc_s_2/inst/M00_AXIS_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X2Y5 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/axi_noc_2/inst/M00_AXI_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X2Y6 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/axi_noc_1/inst/M00_AXI_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X2Y7 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/dummy_noc_6/inst/M00_AXIS_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X2Y8 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/dummy_noc_7/inst/M00_AXIS_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X3Y10 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/axi_noc_4/inst/M00_AXI_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X3Y15 [get_cells -hierarchical -filter {NAME =~ top_i/slash/dcmac_axis_noc_s_1/inst/M00_AXIS_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X3Y9 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/dummy_noc_0/inst/M00_AXIS_nsu/*/NOC_NSU512_INST}]
# h2c0/h2c1 NSUs, one per NoC column, each above its static NMU (h2c0 NMU X0Y4, h2c1 NMU X1Y3).
# On X3Y5/X3Y6 both routes crossed to column X3 over the same horizontal NoC links
# (NPS7575_X5Y0 -> X7Y0, 16000 MB/s per channel), which capped h2c at ~128 Gb/s together.
# Check a build with check_qnoc_noc.py impl_1/top_wrapper.ncr.
set_property LOC NOC_NSU512_X0Y5 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/qnoc_rm_nsu/inst/M00_AXIS_nsu/*/NOC_NSU512_INST}]
set_property LOC NOC_NSU512_X1Y8 [get_cells -hierarchical -filter {NAME =~ top_i/service_layer/qnoc_rm_nsu/inst/M01_AXIS_nsu/*/NOC_NSU512_INST}]
# cmpt NSU in column X1. In column X0 the c2h0+c2h1+cmpt requests (12500+12500+8000 MB/s) exceed the two
# vertical channels into the column (2 x 16000), and the solver put c2h0 and c2h1 on one link (hpin build 1).
set_property LOC NOC_NSU512_X1Y1 [get_cells -hierarchical -filter {NAME =~ top_i/static_region/aved/qnoc_nsu/inst/M02_AXIS_nsu/*/NOC_NSU512_INST}]
