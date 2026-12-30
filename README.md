# 16-bit Streaming Packet Decoder (`accelr_axis_packet_decoder`)

A synthesizable SystemVerilog 16-bit AXI4-Stream packet decoder that filters packets by type, strips headers and trailing bytes, preserves output packet boundaries, and validates behavior with a self-checking testbench in Xilinx Vivado.

---

## Repository Structure

```text
accelr_axis_packet_decoder/
├── documentation/
│   ├── systemverilog_packet_decoder_case_study.pdf # Original Problem Statement
│   └── handwritten_notes_state_machine.pdf         # Handwritten Notes on Initial, Final Design and Assumptions
├── rtl/
│   ├── axis_fifo_wrapper.sv                # XPM synchronous FIFO wrapper (xpm_fifo_sync)
│   └── accelr_axis_packet_decoder.sv       # Top-level 16-bit AXI4-Stream packet decoder RTL
├── tb/
│   ├── tb_accelr_axis_packet_decoder.sv    # Self-checking SystemVerilog testbench
│   └── tb_accelr_axis_packet_decoder_behav.wcfg  # Optional Vivado waveform config
├── tcl/
│   └── lint_sim.tcl                        # Vivado batch/GUI RTL lint & simulation script
├── run.sh                                  # Linux/macOS helper wrapper for lint_sim.tcl
├── work/                                   # Generated build, lint & simulation artifacts
└── README.md
```

---

## Design Specification

### Packet Format

Both input and output interfaces are 16-bit AXI4-Stream using packed little-endian byte ordering (`D0` in `tdata[7:0]`, `D1` in `tdata[15:8]`). Only the final input beat may be partial; no zero-byte input beats are used.

| Beat | `tdata[15:8]` | `tdata[7:0]` | Description |
| :--- | :---: | :---: | :--- |
| Header (1st beat) | `Type` (8 bits) | `Length` (8 bits) | `Length` = expected payload size in bytes (`1..255`), excluding header & trailer |
| Payload | `D1` | `D0` | First two payload bytes |
| Payload | `D3` | `D2` | Next two payload bytes |
| Payload / Trailer | `...` | `...` | Remaining payload bytes followed by zero or more extra trailer bytes |

### Functional Requirements

* **`Type == 1`:** Remove the header, forward the declared `Length` payload bytes in their original order, and discard any remaining trailer bytes. Consume the complete input packet even if the output packet ends earlier.
* **`Type != 1`:** Discard the entire packet and generate no output transfers.
* **Packet boundaries & ordering:** Preserve output packet boundaries and packet order.

### Packet Validity & Invalid Packet Handling

A packet is **invalid** if:
1. Its header is incomplete (partial beat).
2. Its declared `Length` is `0`.
3. Fewer valid bytes follow the header than declared (truncated payload).
4. A complete header arrives with `tlast = 1` and no subsequent payload (header-only).

**Output signaling (`tuser` on `tlast = 1`):**
* **Valid output packet:** `m_axis_tuser = 1` on the final transferred beat.
* **Unsupported packet types (`Type != 1`):** Always discarded (no output).
* **Invalid packets (`Type == 1`):** Discarded (incomplete headers, header-only, zero-length with no payload) or forwarded ending with `m_axis_tlast = 1` and `m_axis_tuser = 0` (truncated payloads and zero-length packets carrying payload beats).

### Module Interface

*(Top-level RTL module in this repository is `accelr_axis_packet_decoder`; specification reference interface below.)*

```systemverilog
module accelr_axis_packet_decoder (
  input  logic        clk,
  input  logic        rst,
  input  logic [15:0] s_axis_tdata,
  input  logic [1:0]  s_axis_tkeep,
  input  logic        s_axis_tvalid,
  output logic        s_axis_tready,
  input  logic        s_axis_tlast,
  output logic [15:0] m_axis_tdata,
  output logic [1:0]  m_axis_tkeep,
  output logic        m_axis_tvalid,
  input  logic        m_axis_tready,
  output logic        m_axis_tlast,
  output logic        m_axis_tuser
);
```

### Interface & Timing Requirements

* **Handshake:** All transfers occur on a rising clock edge when both `tvalid` and `tready` are asserted. The source holds `tvalid` and associated signals stable until transfer.
* **Flow control:** Supports arbitrary input gaps, arbitrary downstream backpressure (including 512-depth output FIFO `almost_full`), and back-to-back input packets while preserving packet order.
* **Throughput:** Supports one payload beat per clock during uninterrupted payload forwarding when the sink is ready.
* **Latency:** No specific latency is required by the specification; this implementation exhibits a **6-cycle** latency from input header transfer to the first output beat (parameterized via `LATENCY=6` in the testbench).
* **Reset:** Synchronous and active-high. Clears pending transactions and packet state so no pre-reset data is emitted afterward.

### Example Packets (Appendix A)

All values are hexadecimal. The last listed input beat has `tlast = 1`; `XX` denotes an unspecified, invalid byte lane (`m_axis_tkeep = 2'b01`).

| Input Words | Expected Output / Result |
| :--- | :--- |
| `0104 BBAA DDCC FFEE` | `BBAA DDCC` (`tuser = 1` on `DDCC`; `FFEE` discarded) |
| `0103 BBAA DDCC` | `BBAA XXCC` (`tuser = 1, tkeep = 2'b01` on `XXCC`) |
| `0106 BBAA DDCC` | Invalid packet (truncated; `tuser = 0` on `tlast = 1` in this RTL) |
| `0204 BBAA DDCC` | No output (unsupported type) |
| `0104` | Invalid packet (header-only; discarded in this RTL) |
| `0100 BBAA` | Invalid packet (zero declared length; `tuser = 0` on `tlast = 1` in this RTL) |

---

## Running Linting & Simulation with Xilinx Vivado

The repository includes `tcl/lint_sim.tcl` (validates sources, deletes and recreates `work/`, enables `XPM_CDC`/`XPM_MEMORY`/`XPM_FIFO`, runs RTL lint via `synth_design -lint`, and/or runs behavioral simulation with `xsim.simulate.runtime` set to `1ms`) and a Linux wrapper `run.sh`.

### Modes & Optional Arguments

| Mode | Description |
| :--- | :--- |
| `all` | Run RTL lint followed by batch behavioral simulation *(default)* |
| `lint` | Run Vivado RTL lint only (`work/lint_report.rpt`) |
| `sim` | Run batch behavioral simulation only |
| `gui` | Run RTL lint (`work/lint_report.rpt`) and launch behavioral simulation in the Vivado GUI |
| `gui_sim` | Launch behavioral simulation only in the Vivado GUI (no lint) |
| `clean` | Remove the `work/` directory *(`run.sh` only; other modes auto-clean `work/` before running)* |

| Optional `KEY=VALUE` | Description |
| :--- | :--- |
| `PART=<vivado_part>` | Target FPGA part (defaults to `xc7a100tcsg324-1`, or first installed part) |
| `LATENCY=<cycles>` | Override testbench `LATENCY` plusarg (default `6`) |
| `FIFO_DEPTH=<depth>` | Override testbench `FIFO_DEPTH` plusarg (default `512`) |
| `RAND_PKTS=<count>` | Override testbench `RAND_PKTS` plusarg (default `400`) |
| `SEED=<int>` | Override testbench `SEED` plusarg |
| `NO_CLEAN=<0\|1>` | `1` keeps existing `work/` (default `0`; passed automatically by `run.sh` after pre-cleaning) |

---

### Linux (`run.sh`)

1. Source your Vivado environment (or export `VIVADO_BIN`):
   ```bash
   source /tools/Xilinx/Vivado/<version>/settings64.sh
   # or:
   export VIVADO_BIN=/tools/Xilinx/Vivado/<version>/bin/vivado
   ```

2. Ensure `run.sh` is executable and run from the repository root:
   ```bash
   chmod +x run.sh

   ./run.sh                                                       # Lint + batch simulation (default)
   ./run.sh lint                                                  # RTL lint only
   ./run.sh sim                                                   # Batch simulation only
   ./run.sh sim LATENCY=6 FIFO_DEPTH=512 RAND_PKTS=1000 SEED=42   # Custom plusargs
   ./run.sh gui                                                   # Run lint + simulation in Vivado GUI
   ./run.sh gui_sim                                               # Open simulation in Vivado GUI (no lint)
   ./run.sh clean                                                 # Remove work/ build artifacts
   ```

---

### Windows (`tcl/lint_sim.tcl`)

1. Open a **Command Prompt** (or **Vivado Tcl Shell**) and navigate to the repository root. If `vivado` is not on your `PATH`, either add `C:\AMDDesignTools\<version>\Vivado\bin` (or `C:\Xilinx\Vivado\<version>\bin`) or call `vivado.bat` by full path. Close any open Vivado session holding files in `work\` before rerunning so automatic cleanup can delete `work\`.

2. Run `tcl/lint_sim.tcl` directly with `vivado -mode batch` (or `-mode gui` for GUI mode):
   ```cmd
   :: Lint + batch simulation (default)
   vivado -mode batch -source tcl\lint_sim.tcl -tclargs all

   :: RTL lint only
   vivado -mode batch -source tcl\lint_sim.tcl -tclargs lint

   :: Batch simulation only
   vivado -mode batch -source tcl\lint_sim.tcl -tclargs sim

   :: Simulation with custom plusargs and FPGA part
   vivado -mode batch -source tcl\lint_sim.tcl -tclargs sim PART=xc7a100tcsg324-1 LATENCY=6 FIFO_DEPTH=512 RAND_PKTS=1000 SEED=42

   :: Run RTL lint and launch behavioral simulation in Vivado GUI
   vivado -mode gui -source tcl\lint_sim.tcl -tclargs gui

   :: Launch behavioral simulation only in Vivado GUI (no lint)
   vivado -mode gui -source tcl\lint_sim.tcl -tclargs gui_sim

   :: For Example if you are using Vivado 2026.2
   C:\AMDDesignTools\2026.2\Vivado\bin\vivado.bat -mode gui -source tcl\lint_sim.tcl -tclargs gui
   ```
   *(If you manually add `-log` or `-journal` pointing inside `work\`, either place those files outside `work\` or append `NO_CLEAN=1` so `lint_sim.tcl` does not try to delete an open log file. In `gui` / `gui_sim` mode, errors print in the Tcl Console and keep the Vivado window open instead of exiting.)*

---

## Generated Outputs

* **RTL lint report:** `work/lint_report.rpt` (generated directly by `synth_design -lint -file` in `lint`, `all`, and `gui` modes)
* **Simulation log:** `work/accelr_axis_packet_decoder.sim/sim_1/behav/xsim/simulate.log`
* **Vivado logs (`run.sh`, all modes except `clean`):** `work/vivado_<mode>.log` and `work/vivado_<mode>.jou`

## TODO: OOP Verification Testbench or UVM Testbench