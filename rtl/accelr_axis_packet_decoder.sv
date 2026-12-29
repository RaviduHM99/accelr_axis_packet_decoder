`timescale 1ns / 1ps

module accelr_axis_packet_decoder #(
    FIFO_IN_DATA_WIDTH  = 19,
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
    logic                           wire_in_fifo_rd_en, wire_in_fifo_al_full,
                                    wire_out_fifo_al_full;

    logic [DATA_WIDTH-1:0]          reg_decoded_out_fifo_tdata;
    logic [1:0]                     reg_decoded_out_fifo_tkeep;
    logic                           reg_decoded_out_fifo_tvalid,
                                    reg_decoded_out_fifo_tlast,
                                    reg_decoded_out_fifo_tuser;

    logic [FIFO_IN_DATA_WIDTH-1:0]  wire_in_fifo_din;
    logic [FIFO_IN_DATA_WIDTH-1:0]  wire_in_fifo_dout;
    logic [DATA_WIDTH-1:0]          wire_in_fifo_decode_tdata;
    logic [1:0]                     wire_in_fifo_decode_tkeep;
    logic                           wire_in_fifo_decode_tlast;
    logic [FIFO_OUT_DATA_WIDTH-1:0] wire_out_fifo_dout;

    typedef enum logic [1:0]{
            IDLE    = 2'b00,
            DECODE  = 2'b01,
            VERDICT = 2'b10
        } state_t;

    state_t state, next_state;

    logic [7:0] wire_decoded_packet_length;
    // Track the number of valid payload bytes decoded
    logic [7:0] reg_decode_valid_packet_counter;

    // Track Last two bytes when tlast assert
    logic [1:0] wire_last_two_bytes_valid;

    // -------------------------------------------------------------------------
    // Combinational Logic
    // -------------------------------------------------------------------------
    always_comb begin
        wire_in_fifo_rd_en         = ~wire_out_fifo_al_full;
        wire_in_fifo_din           = {s_axis_tlast, s_axis_tkeep, s_axis_tdata};
        wire_in_fifo_decode_tdata  = wire_in_fifo_dout[15:0];
        wire_in_fifo_decode_tkeep  = wire_in_fifo_dout[17:16];
        wire_in_fifo_decode_tlast  = wire_in_fifo_dout[18];
        wire_decoded_packet_length = wire_in_fifo_decode_tdata[7:0]; // To Skip Header Bytes
    
        unique case (wire_in_fifo_decode_tdata[7:0])
            8'h00:    wire_last_two_bytes_valid[0] = 1'b1;
            default:  wire_last_two_bytes_valid[0] = 1'b0;
        endcase
        unique case (wire_in_fifo_decode_tdata[15:8])
            8'h00:    wire_last_two_bytes_valid[1] = 1'b1;
            default:  wire_last_two_bytes_valid[1] = 1'b0;
        endcase

        // State Machine Combinational Logic
        next_state = state;
        unique case (state)
            IDLE: begin
                if (wire_in_fifo_decode_tlast) begin
                    next_state = VERDICT;
                end else if (wire_in_fifo_decode_tdata[15:8] == 8'd1) begin
                    next_state = DECODE;
                end else begin
                    next_state = IDLE;
                end
            end

            DECODE: begin
                if (wire_in_fifo_decode_tlast) begin
                    next_state = VERDICT;
                end
            end

            VERDICT: begin
                next_state = IDLE;
            end

            default: begin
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
            reg_decode_valid_packet_counter <= 8'd0;
            reg_decoded_out_fifo_tdata      <= '0;
            reg_decoded_out_fifo_tkeep      <= '0;
            reg_decoded_out_fifo_tvalid     <= '0;
            reg_decoded_out_fifo_tlast      <= '0;
            reg_decoded_out_fifo_tuser      <= '0;

        end else begin
            // State Machine Sequential Logic
            state <= next_state;

            reg_decoded_out_fifo_tdata  <= '0;
            reg_decoded_out_fifo_tkeep  <= '0;
            reg_decoded_out_fifo_tvalid <= '0;
            reg_decoded_out_fifo_tlast  <= '0;
            reg_decoded_out_fifo_tuser  <= '0;

            if (~wire_out_fifo_al_full ) begin
                reg_decode_valid_packet_counter <= reg_decode_valid_packet_counter;


            end else if (state == DECODE) begin
                reg_decode_valid_packet_counter <= reg_decode_valid_packet_counter + 8'd1;

                reg_decoded_out_fifo_tdata      <= wire_in_fifo_decode_tdata;
                reg_decoded_out_fifo_tvalid     <= 1'b1;
                reg_decoded_out_fifo_tkeep      <= wire_in_fifo_decode_tkeep;

                if (wire_in_fifo_decode_tdata[7:0] == 8'd0) begin
                    reg_decoded_out_fifo_tvalid     <= 1'b0;
                    reg_decode_valid_packet_counter <= reg_decode_valid_packet_counter;
                    reg_decoded_out_fifo_tkeep[0]   <= wire_in_fifo_decode_tkeep[0] & 1'b0;
                end

                if (wire_in_fifo_decode_tdata[15:7] == 8'd0) begin
                    reg_decoded_out_fifo_tvalid     <= 1'b0;
                    reg_decode_valid_packet_counter <= reg_decode_valid_packet_counter;
                    reg_decoded_out_fifo_tkeep[1]   <= wire_in_fifo_decode_tkeep[1] & 1'b0;
                end

            end else if (state == VERDICT) begin
                reg_decode_valid_packet_counter <= reg_decode_valid_packet_counter;

                reg_decoded_out_fifo_tdata      <= wire_in_fifo_decode_tdata;
                reg_decoded_out_fifo_tvalid     <= 1'b1;
                reg_decoded_out_fifo_tkeep      <= wire_in_fifo_decode_tkeep;

                if (wire_in_fifo_decode_tdata[7:0] == 8'd0) begin
                    reg_decoded_out_fifo_tvalid     <= 1'b0;
                    reg_decode_valid_packet_counter <= reg_decode_valid_packet_counter;
                    reg_decoded_out_fifo_tkeep[0]   <= wire_in_fifo_decode_tkeep[0] & 1'b0;
                end

                if (wire_in_fifo_decode_tdata[15:7] == 8'd0) begin
                    reg_decoded_out_fifo_tvalid     <= 1'b0;
                    reg_decode_valid_packet_counter <= reg_decode_valid_packet_counter;
                    reg_decoded_out_fifo_tkeep[1]   <= wire_in_fifo_decode_tkeep[1] & 1'b0;
                end

                if (reg_decode_valid_packet_counter == 8'd0) begin
                    reg_decoded_out_fifo_tdata  <= 16'd0;
                    reg_decoded_out_fifo_tkeep  <= 2'b00;
                    reg_decoded_out_fifo_tvalid <= 1'b1;
                    reg_decoded_out_fifo_tlast  <= 1'b1;
                    reg_decoded_out_fifo_tuser  <= 1'b0;
                end else if (reg_decode_valid_packet_counter > 8'd0) begin
                    if (reg_decode_valid_packet_counter + wire_last_two_bytes_valid[0] + wire_last_two_bytes_valid[1] == wire_decoded_packet_length) begin
                        reg_decoded_out_fifo_tvalid <= 1'b1;
                        reg_decoded_out_fifo_tlast  <= 1'b1;
                        reg_decoded_out_fifo_tuser  <= 1'b1;
                    end else begin
                    reg_decoded_out_fifo_tvalid <= 1'b1;
                    reg_decoded_out_fifo_tlast  <= 1'b1;
                    reg_decoded_out_fifo_tuser  <= 1'b0;
                    end
                end else begin
                    reg_decoded_out_fifo_tvalid <= 1'b1;
                    reg_decoded_out_fifo_tlast  <= 1'b1;
                    reg_decoded_out_fifo_tuser  <= 1'b0;
                end
            end else begin
                reg_decode_valid_packet_counter <= 8'd0;
            end

        end
    end

    // -------------------------------------------------------------------------
    // Final Outputs
    // -------------------------------------------------------------------------
    assign s_axis_tready     = ~wire_in_fifo_al_full;

    assign wire_out_fifo_din = {reg_decoded_out_fifo_tdata,
                                reg_decoded_out_fifo_tkeep,
                                reg_decoded_out_fifo_tvalid,
                                reg_decoded_out_fifo_tlast,
                                reg_decoded_out_fifo_tuser};

    assign m_axis_tdata      = wire_out_fifo_dout[15:0];
    assign m_axis_tkeep      = wire_out_fifo_dout[17:16];
    assign m_axis_tvalid     = wire_out_fifo_dout[18];
    assign m_axis_tlast      = wire_out_fifo_dout[19];
    assign m_axis_tuser      = wire_out_fifo_dout[20];

    // -------------------------------------------------------------------------
    // FIFO Instantiation
    // -------------------------------------------------------------------------
    axis_fifo_wrapper #(
        .DATA_WIDTH(FIFO_IN_DATA_WIDTH),
        .DEPTH(FIFO_DEPTH)
    ) ip_in_fifo_inst (
        .clk(clk),
        .rst(rst),

        .wr_en(s_axis_tvalid),
        .din(wire_in_fifo_din),
        .almost_full(wire_in_fifo_al_full),

        .rd_en(wire_in_fifo_rd_en),
        .dout(wire_in_fifo_dout)
    );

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