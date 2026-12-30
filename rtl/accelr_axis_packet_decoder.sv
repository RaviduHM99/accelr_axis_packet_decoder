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
    logic [7:0] reg_decoded_payload_length;
    // Track the number of valid payload bytes decoded
    logic [7:0] reg_decode_valid_payload_bytes_counter;

    // -------------------------------------------------------------------------
    // Combinational Logic
    // -------------------------------------------------------------------------
    always_comb begin
        // State Machine Combinational Logic
        unique case (state)
            IDLE: begin
                if ((s_axis_tdata[15:8] == 8'd1) && (s_axis_tvalid == 1'b1) && (s_axis_tlast == 1'b1)) begin
                    next_state = VERDICT;
                end else if ((s_axis_tdata[15:8] == 8'd1) && (s_axis_tvalid == 1'b1)) begin
                    next_state = DECODE;
                end else if ((s_axis_tdata[15:8] != 8'd1) && (s_axis_tvalid == 1'b1)) begin
                    next_state = DISCARD;
                end else begin
                    next_state = IDLE;
                end
            end

            DECODE: begin
                next_state = DECODE;
                if (s_axis_tlast) begin
                    next_state = VERDICT;
                end
            end

            DISCARD: begin
                next_state = DISCARD;
                if (s_axis_tlast) begin
                    next_state = IDLE;
                end
            end

            VERDICT: begin
                next_state = IDLE;
            end
        endcase
    end

    // -------------------------------------------------------------------------
    // Sequential Logic
    // -------------------------------------------------------------------------
    always_ff @(posedge clk) begin
        if (rst) begin
            state <= IDLE;

            reg_decoded_payload_length             <= 8'd0;
            reg_decode_valid_payload_bytes_counter <= 8'd0;

            reg_decoded_out_fifo_tdata             <= '0;
            reg_decoded_out_fifo_tkeep             <= '0;
            reg_decoded_out_fifo_tvalid            <= '0;
            reg_decoded_out_fifo_tlast             <= '0;
            reg_decoded_out_fifo_tuser             <= '0;

        end else begin
            state <= (next_state == VERDICT) ? IDLE : next_state;

            reg_decoded_payload_length             <= reg_decoded_payload_length;
            reg_decode_valid_payload_bytes_counter <= reg_decode_valid_payload_bytes_counter;

            reg_decoded_out_fifo_tdata  <= '0;
            reg_decoded_out_fifo_tkeep  <= '0;
            reg_decoded_out_fifo_tvalid <= '0;
            reg_decoded_out_fifo_tlast  <= '0;
            reg_decoded_out_fifo_tuser  <= '0;

            // State Machine Sequential Logic
            if (wire_out_fifo_al_full) begin
                state <= state;

            end else if (s_axis_tvalid == 1'b1) begin
                if (state == IDLE) begin
                    reg_decoded_payload_length <= s_axis_tdata[7:0];
                    reg_decode_valid_payload_bytes_counter <= 8'd0;

                end else if (next_state == DECODE) begin
                    if (reg_decode_valid_payload_bytes_counter != reg_decoded_payload_length) begin
                        reg_decode_valid_payload_bytes_counter <= reg_decode_valid_payload_bytes_counter + 8'd2;
                        
                        reg_decoded_out_fifo_tdata      <= s_axis_tdata;
                        reg_decoded_out_fifo_tvalid     <= 1'b1;
                        reg_decoded_out_fifo_tkeep      <= s_axis_tkeep;

                        if (reg_decode_valid_payload_bytes_counter + 8'd1 == reg_decoded_payload_length)  begin
                            reg_decode_valid_payload_bytes_counter <= reg_decode_valid_payload_bytes_counter + 8'd1;

                            reg_decoded_out_fifo_tkeep  <= 2'b01;
                            reg_decoded_out_fifo_tlast  <= 1'b1;
                            reg_decoded_out_fifo_tuser  <= 1'b1;
                        end else if (reg_decode_valid_payload_bytes_counter + 8'd2 == reg_decoded_payload_length) begin
                            reg_decode_valid_payload_bytes_counter <= reg_decode_valid_payload_bytes_counter + 8'd2;

                            reg_decoded_out_fifo_tlast  <= 1'b1;
                            reg_decoded_out_fifo_tuser  <= 1'b1;
                        end
                    end
                end else if (next_state == VERDICT) begin
                    reg_decoded_out_fifo_tdata      <= s_axis_tdata;
                    reg_decoded_out_fifo_tvalid     <= 1'b1;
                    reg_decoded_out_fifo_tkeep      <= s_axis_tkeep;
                    reg_decoded_out_fifo_tlast      <= 1'b1;

                    if ((reg_decoded_payload_length > 8'd0) && (reg_decode_valid_payload_bytes_counter != reg_decoded_payload_length)) begin
                        if ((s_axis_tkeep[0] == 1'b1) && (reg_decode_valid_payload_bytes_counter + 8'd1 == reg_decoded_payload_length)) begin
                            reg_decoded_out_fifo_tuser  <= 1'b1;
                            reg_decoded_out_fifo_tkeep  <= 2'b01;
                        end else if ((s_axis_tkeep == 2'b11) && (reg_decode_valid_payload_bytes_counter + 8'd2 == reg_decoded_payload_length)) begin
                            reg_decoded_out_fifo_tuser  <= 1'b1;
                        end

                    end else if ((reg_decoded_payload_length > 8'd0) && (reg_decode_valid_payload_bytes_counter == reg_decoded_payload_length)) begin
                        reg_decoded_out_fifo_tdata  <= 8'd0;
                        reg_decoded_out_fifo_tvalid <= 1'b0;
                        reg_decoded_out_fifo_tkeep  <= 2'd0;
                        reg_decoded_out_fifo_tlast  <= 1'b0;
                        reg_decoded_out_fifo_tuser  <= 1'b0;

                    end

                end else if (next_state == DISCARD) begin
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