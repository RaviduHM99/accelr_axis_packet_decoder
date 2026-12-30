module axis_fifo_wrapper #(
    parameter int DATA_WIDTH = 32,
    parameter int DEPTH      = 512
) (
    // Clock and Reset
    input  logic                  clk,
    input  logic                  rst, 

    // Write Interface
    input  logic                  wr_en,
    input  logic [DATA_WIDTH-1:0] din,
    output logic                  almost_full,

    // Read Interface
    input  logic                  rd_en,
    output logic [DATA_WIDTH-1:0] dout
);

    xpm_fifo_sync #(
        .FIFO_MEMORY_TYPE  ("auto"),  // "auto", "block", "distributed", "ultra"
        .FIFO_WRITE_DEPTH  (DEPTH),     // Must be a power of 2 (min 16)
        .WRITE_DATA_WIDTH  (DATA_WIDTH),
        .READ_DATA_WIDTH   (DATA_WIDTH),      // Must match WRITE_DATA_WIDTH if MEMORY_TYPE == "auto"
        .READ_MODE         ("fwft"),  // "fwft" or "std"
        .FIFO_READ_LATENCY (0),       // Must be 0 for "fwft"; >= 1 for "std"
        .USE_ADV_FEATURES  ("0808"),  // Bit 3 = almost_full, Bit 11 = almost_empty
        .SIM_ASSERT_CHK    (1)        // Enable simulation misuse checks (0 to disable)
    ) u_xpm_fifo_sync (
        // Clock & Reset
        .wr_clk        (clk),
        .rst           (rst),

        // Write Interface 
        .wr_en         (wr_en),
        .din           (din),
        .almost_full   (almost_full),

        // Read Interface
        .rd_en         (fifo_rd_en),
        .dout          (wire_dout),
        .empty         (empty),

        // Unused Inputs 
        .sleep         (1'b0),
        .injectsbiterr (1'b0),
        .injectdbiterr (1'b0)
    );

    logic                  empty;
    logic [DATA_WIDTH-1:0] wire_dout;
    logic                  out_valid;
    logic                  fifo_rd_en;

    // Pop from FIFO only when output register is empty or being read
    assign fifo_rd_en = (~empty) && ((~out_valid) || rd_en);

    always_ff @(posedge clk) begin
        if (rst) begin
            dout      <= '0;
            out_valid <= 1'b0;
        end else if (fifo_rd_en) begin
            dout      <= wire_dout;
            out_valid <= 1'b1;
        end else if (rd_en) begin
            dout      <= '0;
            out_valid <= 1'b0;
        end
        // When (out_valid && !rd_en): hold dout and out_valid unchanged
    end

endmodule