#!/bin/bash
# Replace the RM build's partial PDI (written from its abstract-shell run) by
# one written from the full design (full_partial.tcl), then rebuilt so that
# every SLR shuts the region's NoC ports down first. The abstract-shell one is
# kept as *_abstract.pdi, the full-design one as written as *_plain.pdi.
#   full_partial.sh <build dir>
# Environment: FULL_SHELL_DCP  routed full design of the static shell
#              (shell build: slash.runs/impl_1/top_wrapper_routed.dcp)
set -e
here=$(cd "$(dirname "$0")" && pwd)
B=$(cd "${1:?build dir}" && pwd)
: "${FULL_SHELL_DCP:?set FULL_SHELL_DCP to the routed full design of the static shell}"
source /nfs/amd/2025.1/Vivado/settings64.sh
rm_dcp=$(ls "$B"/rm/service_layer_*.runs/impl_1/top_i_service_layer_service_layer_*_rm_routed.dcp)
pdi=$(ls "$B"/images/top_i_service_layer_service_layer_*_inst_0_partial.pdi)
abstract=${pdi%.pdi}_abstract.pdi
[ -f "$abstract" ] || cp "$pdi" "$abstract"
cd "$B/images"
vivado -mode batch -nojournal -log "$B/logs/full_partial.log" -source "$here/full_partial.tcl" \
    -tclargs "$FULL_SHELL_DCP" "$rm_dcp" "$pdi" "$B/rm/full_design_assembled.dcp"

# Every SLR shuts the region's NoC ports down before anything else, as the SLASH
# linker does for its own partial images (linker/slashkit/emit/hw/noc_shutdown.py).
# write_device_image ran here, in images/, which the BIF's relative names are
# relative to. The image as written is kept as *_plain.pdi.
plain=${pdi%.pdi}_plain.pdi
cp "$pdi" "$plain"
PYTHONPATH="$here/../../linker${PYTHONPATH:+:$PYTHONPATH}" python3 - "$pdi" "$B/images" <<'EOF'
import logging, sys
from pathlib import Path
logging.basicConfig(level=logging.INFO, format="noc_shutdown: %(message)s")
from slashkit.emit.hw import noc_shutdown
sys.exit(0 if noc_shutdown.rebuild_partial(Path(sys.argv[1]), Path(sys.argv[2])) else 1)
EOF
ls -l "$pdi" "$plain" "$abstract"
