#!/usr/bin/env bash
# =============================================================================
# Helper script to run Vivado RTL linting and behavioral simulation
# =============================================================================
# Usage:
#   ./run.sh [all|lint|sim|gui|gui_sim|clean] [KEY=VALUE ...]
#
# Examples:
#   ./run.sh                                                       # Lint + batch sim (default)
#   ./run.sh lint                                                  # RTL lint only
#   ./run.sh sim                                                   # Batch sim only
#   ./run.sh sim LATENCY=6 FIFO_DEPTH=512 RAND_PKTS=1000 SEED=42   # Custom plusargs
#   ./run.sh gui                                                   # Lint + sim in Vivado GUI
#   ./run.sh gui_sim                                               # Sim only in Vivado GUI
#   ./run.sh clean                                                 # Remove work/ artifacts
#
# Environment variables:
#   VIVADO_BIN   Path to vivado executable if not already on PATH
#                (e.g. export VIVADO_BIN=/tools/Xilinx/Vivado/2026.2/bin/vivado)
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TCL_SCRIPT="${SCRIPT_DIR}/tcl/lint_sim.tcl"
WORK_DIR="${SCRIPT_DIR}/work"

MODE="${1:-all}"
if [[ $# -gt 0 ]]; then
    shift
fi

case "$MODE" in
    clean)
        echo "Cleaning ${WORK_DIR} ..."
        rm -rf "$WORK_DIR"
        echo "Clean complete."
        exit 0
        ;;
    all|lint|sim|gui|gui_sim)
        ;;
    -h|--help|help)
        sed -n '2,19p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
        exit 0
        ;;
    *)
        echo "ERROR: Unknown mode '$MODE'. Expected: all, lint, sim, gui, gui_sim, or clean."
        echo "Run './run.sh --help' for usage."
        exit 1
        ;;
esac

# Locate Vivado binary (honor VIVADO_BIN, then PATH)
if [[ -n "${VIVADO_BIN:-}" ]]; then
    VIVADO="$VIVADO_BIN"
elif command -v vivado >/dev/null 2>&1; then
    VIVADO="vivado"
elif command -v vivado.bat >/dev/null 2>&1; then
    VIVADO="vivado.bat"
else
    echo "ERROR: 'vivado' not found on PATH."
    echo "Source Vivado's settings64.sh or set VIVADO_BIN before running ./run.sh."
    exit 1
fi

if [[ ! -f "$TCL_SCRIPT" ]]; then
    echo "ERROR: TCL script not found: $TCL_SCRIPT"
    exit 1
fi

# Delete existing work/ before creating fresh Vivado log/journal files inside it
if [[ -d "$WORK_DIR" ]]; then
    echo "Removing existing ${WORK_DIR} ..."
    rm -rf "$WORK_DIR"
fi
mkdir -p "$WORK_DIR"

# Pass NO_CLEAN=1 so lint_sim.tcl preserves the live vivado_${MODE}.log/.jou files
TCL_ARGS=("$MODE" "NO_CLEAN=1" "$@")

if [[ "$MODE" == "gui" || "$MODE" == "gui_sim" ]]; then
    if [[ "$MODE" == "gui" ]]; then
        echo "Launching Vivado GUI (lint + sim)..."
    else
        echo "Launching Vivado GUI (sim only)..."
    fi
    exec "$VIVADO" -mode gui \
        -log "${WORK_DIR}/vivado_${MODE}.log" \
        -journal "${WORK_DIR}/vivado_${MODE}.jou" \
        -source "$TCL_SCRIPT" \
        -tclargs "${TCL_ARGS[@]}"
else
    echo "Running Vivado in batch mode ($MODE)..."
    "$VIVADO" -mode batch \
        -log "${WORK_DIR}/vivado_${MODE}.log" \
        -journal "${WORK_DIR}/vivado_${MODE}.jou" \
        -source "$TCL_SCRIPT" \
        -tclargs "${TCL_ARGS[@]}"
fi
