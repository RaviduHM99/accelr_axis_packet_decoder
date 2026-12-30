`timescale 1ns / 1ps

module accelr_axis_packet_decoder #(
    FIFO_OUT_DATA_WIDTH = 21,
    FIFO_DEPTH          = 512,
    DATA_WIDTH          = 16
)
(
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

    // -------------------------------------------------------------------------
    // Internal Signals
    // -------------------------------------------------------------------------
    logic [DATA_WIDTH-1:0]          reg_decoded_out_fifo_tdata;
    logic [1:0]                     reg_decoded_out_fifo_tkeep;
    logic                           reg_decoded_out_fifo_tvalid,
                                    reg_decoded_out_fifo_tlast,
                                    reg_decoded_out_fifo_tuser;

    logic                           wire_out_fifo_al_full;
    logic [FIFO_OUT_DATA_WIDTH-1:0] wire_out_fifo_din, wire_out_fifo_dout;

    typedef enum logic [1:0]{
            IDLE    = 2'b00,
            DECODE  = 2'b01,
            DISCARD = 2'b10,
            VERDICT = 2'b11
        } state_t;

    state_t state, next_state;

    // Track the given length of the payload decoded from the packet header
    logic [7:0] reg_decode_payload_length;
    // Track the number of valid payload bytes decoded
    logic [7:0] reg_decoded_valid_payload_bytes_counter;

    // -------------------------------------------------------------------------
    // Combinational Logic
    // -------------------------------------------------------------------------
    always_comb begin
        // Choose next FSM state from current state, header type, and tlast
        unique case (state)
            IDLE: begin
                // Multi-beat packet: decode supported type (0x01), else discard
                // Single-beat packet (tlast=1) or idle: drop immediately and stay in IDLE
                if (s_axis_tvalid && !s_axis_tlast)
                    next_state = (s_axis_tdata[15:8] == 8'd1) ? DECODE : DISCARD;
                else
                    next_state = IDLE;
            end

            DECODE: begin
                // Keep decoding payload until final beat triggers VERDICT
                next_state = DECODE;
                if (s_axis_tvalid && s_axis_tlast) begin
                    next_state = VERDICT;
                end
            end

            DISCARD: begin
                // Keep dropping beats until end of unsupported packet
                next_state = DISCARD;
                if (s_axis_tvalid && s_axis_tlast) begin
                    next_state = IDLE;
                end
            end

            VERDICT: begin
                // Return to IDLE after packet ends
                next_state = IDLE;
            end

            default: begin
                // Safe fallback from any unknown state at t=0ns
                next_state = IDLE;
            end
        endcase
    end

    // -------------------------------------------------------------------------
    // Sequential Logic
    // -------------------------------------------------------------------------
    always_ff @(posedge clk) begin
        if (rst) begin
            state                                   <= IDLE;
            reg_decode_payload_length               <= 8'd0;
            reg_decoded_valid_payload_bytes_counter <= 8'd0;
            reg_decoded_out_fifo_tdata              <= '0;
            reg_decoded_out_fifo_tkeep              <= '0;
            reg_decoded_out_fifo_tvalid             <= '0;
            reg_decoded_out_fifo_tlast              <= '0;
            reg_decoded_out_fifo_tuser              <= '0;

        end else begin
            // VERDICT finishes in the same cycle, so jump straight back to IDLE
            // Or it will add one more extra cycle to assert tlast & tuser will mismatch with tdata.
            state <= (next_state == VERDICT) ? IDLE : next_state;

            // Hold packet tracking registers by default
            reg_decode_payload_length               <= reg_decode_payload_length;
            reg_decoded_valid_payload_bytes_counter <= reg_decoded_valid_payload_bytes_counter;

            // Default output to invalid so non-forwarded/trailer beats are suppressed
            reg_decoded_out_fifo_tdata  <= '0;
            reg_decoded_out_fifo_tkeep  <= '0;
            reg_decoded_out_fifo_tvalid <= '0;
            reg_decoded_out_fifo_tlast  <= '0;
            reg_decoded_out_fifo_tuser  <= '0;

            // Freeze state when output FIFO cannot accept new data (backpressure)
            if (wire_out_fifo_al_full) begin
                state <= state;
            end else if (s_axis_tvalid) begin
                if (state == IDLE) begin
                    // Register declared length from header and reset byte count for new packet
                    reg_decode_payload_length <= s_axis_tdata[7:0];
                    reg_decoded_valid_payload_bytes_counter <= 8'd0;
                end else if (next_state == DECODE) begin
                    if (reg_decode_payload_length == 8'd0) begin
                        // Zero-length packet: forward beats so caller gets them with tuser=0 at tlast
                        reg_decoded_out_fifo_tdata  <= s_axis_tdata;
                        reg_decoded_out_fifo_tvalid <= 1'b1;
                        reg_decoded_out_fifo_tkeep  <= s_axis_tkeep;
                    // Ignore extra trailer beats once declared payload length is already reached
                    // Forward any payload without counting valid bytes if tkeep is 2'b00
                    end else if ((s_axis_tkeep != 2'b00) && (reg_decoded_valid_payload_bytes_counter != reg_decode_payload_length)) begin
                        reg_decoded_valid_payload_bytes_counter <= reg_decoded_valid_payload_bytes_counter + 8'd2;
                        reg_decoded_out_fifo_tdata      <= s_axis_tdata;
                        reg_decoded_out_fifo_tvalid     <= 1'b1;
                        reg_decoded_out_fifo_tkeep      <= s_axis_tkeep;
                        // Odd payload ends mid-beat: mask upper byte and mark valid packet end
                        if (reg_decoded_valid_payload_bytes_counter + 8'd1 == reg_decode_payload_length)  begin
                            reg_decoded_valid_payload_bytes_counter <= reg_decoded_valid_payload_bytes_counter + 8'd1;
                            reg_decoded_out_fifo_tkeep  <= 2'b01;
                            reg_decoded_out_fifo_tlast  <= 1'b1;
                            reg_decoded_out_fifo_tuser  <= 1'b1;
                        // Even payload ends on full beat: mark valid packet end
                        end else if ((s_axis_tkeep == 2'b11) &&(reg_decoded_valid_payload_bytes_counter + 8'd2 == reg_decode_payload_length)) begin
                            reg_decoded_valid_payload_bytes_counter <= reg_decoded_valid_payload_bytes_counter + 8'd2;
                            reg_decoded_out_fifo_tlast  <= 1'b1;
                            reg_decoded_out_fifo_tuser  <= 1'b1;
                        end else if (s_axis_tkeep == 2'b01) begin
                            reg_decoded_valid_payload_bytes_counter <= reg_decoded_valid_payload_bytes_counter + 8'd1;
                        end
                    end
                end else if (next_state == VERDICT) begin
                    // Final beat: forward with tlast=1; tuser stays 0 unless length matches
                    reg_decoded_out_fifo_tdata      <= s_axis_tdata;
                    reg_decoded_out_fifo_tvalid     <= 1'b1;
                    reg_decoded_out_fifo_tkeep      <= s_axis_tkeep;
                    reg_decoded_out_fifo_tlast      <= 1'b1;
                    // Validate exact byte count on final beat (else leave tuser=0 for truncated/zero-len)
                    if ((reg_decode_payload_length > 8'd0) && (reg_decoded_valid_payload_bytes_counter != reg_decode_payload_length)) begin
                        // Odd length completed on lower byte: mask upper byte and flag valid
                        if ((s_axis_tkeep[0]) && (reg_decoded_valid_payload_bytes_counter + 8'd1 == reg_decode_payload_length)) begin
                            reg_decoded_out_fifo_tuser  <= 1'b1;
                            reg_decoded_out_fifo_tkeep  <= 2'b01;
                        // Even length completed on both bytes: flag valid
                        end else if ((s_axis_tkeep == 2'b11) && (reg_decoded_valid_payload_bytes_counter + 8'd2 == reg_decode_payload_length)) begin
                            reg_decoded_out_fifo_tuser  <= 1'b1;
                        end
                    // Final beat is a pure trailer (payload already complete): drop it
                    end else if ((reg_decode_payload_length > 8'd0) && (reg_decoded_valid_payload_bytes_counter == reg_decode_payload_length)) begin
                        reg_decoded_out_fifo_tdata  <= 8'd0;
                        reg_decoded_out_fifo_tvalid <= 1'b0;
                        reg_decoded_out_fifo_tkeep  <= 2'd0;
                        reg_decoded_out_fifo_tlast  <= 1'b0;
                        reg_decoded_out_fifo_tuser  <= 1'b0;
                    end
                end else if (next_state == DISCARD) begin
                    // Unsupported packet beat: explicitly suppress output
                    reg_decoded_out_fifo_tdata      <= 8'd0;
                    reg_decoded_out_fifo_tvalid     <= 1'b0;
                    reg_decoded_out_fifo_tkeep      <= 2'd0;
                    reg_decoded_out_fifo_tlast      <= 1'b0;
                    reg_decoded_out_fifo_tuser      <= 1'b0;

                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // Final Outputs
    // -------------------------------------------------------------------------
    assign s_axis_tready     = ~wire_out_fifo_al_full;

    assign wire_out_fifo_din = {reg_decoded_out_fifo_tuser, reg_decoded_out_fifo_tlast, reg_decoded_out_fifo_tvalid, reg_decoded_out_fifo_tkeep, reg_decoded_out_fifo_tdata};

    assign m_axis_tdata      = wire_out_fifo_dout[15:0];
    assign m_axis_tkeep      = wire_out_fifo_dout[17:16];
    assign m_axis_tvalid     = wire_out_fifo_dout[18];
    assign m_axis_tlast      = wire_out_fifo_dout[19];
    assign m_axis_tuser      = wire_out_fifo_dout[20];

    // -------------------------------------------------------------------------
    // FIFO Instantiation
    // -------------------------------------------------------------------------

    axis_fifo_wrapper #(
        .DATA_WIDTH(FIFO_OUT_DATA_WIDTH),
        .DEPTH(FIFO_DEPTH)
    ) ip_out_fifo_inst (
        .clk(clk),
        .rst(rst),

        .wr_en(reg_decoded_out_fifo_tvalid),
        .din(wire_out_fifo_din),
        .almost_full(wire_out_fifo_al_full),

        .rd_en(m_axis_tready),
        .dout(wire_out_fifo_dout)
    );
endmodule