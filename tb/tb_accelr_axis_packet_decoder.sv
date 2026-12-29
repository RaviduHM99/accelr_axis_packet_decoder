`timescale 1ns/1ps

module tb_accelr_axis_packet_decoder;

  localparam CLK_PERIOD = 10;

  logic        clk = 1'b0;
  logic        rst = 1'b1;

  logic [15:0] s_axis_tdata  = 16'h0000;
  logic [1:0]  s_axis_tkeep  = 2'b00;
  logic        s_axis_tvalid = 1'b0;
  logic        s_axis_tready;
  logic        s_axis_tlast  = 1'b0;

  logic [15:0] m_axis_tdata;
  logic [1:0]  m_axis_tkeep;
  logic        m_axis_tvalid;
  logic        m_axis_tready = 1'b1;
  logic        m_axis_tlast;
  logic        m_axis_tuser;

  accelr_axis_packet_decoder dut (
    .clk           (clk),
    .rst           (rst),
    .s_axis_tdata  (s_axis_tdata),
    .s_axis_tkeep  (s_axis_tkeep),
    .s_axis_tvalid (s_axis_tvalid),
    .s_axis_tready (s_axis_tready),
    .s_axis_tlast  (s_axis_tlast),
    .m_axis_tdata  (m_axis_tdata),
    .m_axis_tkeep  (m_axis_tkeep),
    .m_axis_tvalid (m_axis_tvalid),
    .m_axis_tready (m_axis_tready),
    .m_axis_tlast  (m_axis_tlast),
    .m_axis_tuser  (m_axis_tuser)
  );

  initial forever #(CLK_PERIOD/2) clk = ~clk;

  int out_idx = 0;
  int out_err = 0;
  int rst_err = 0;

  // Output checker (runs on every valid transfer, cut-through or store-and-forward)
  initial begin
    forever begin
      @(posedge clk);
      if (!rst && m_axis_tvalid && m_axis_tready) begin
        case (out_idx)
          0: begin
            if (m_axis_tdata !== 16'hBBAA || m_axis_tkeep !== 2'b11 || m_axis_tlast !== 1'b0) begin
              $display("FAIL [beat 0]: got data=%h keep=%b last=%b",
                       m_axis_tdata, m_axis_tkeep, m_axis_tlast);
              out_err = out_err + 1;
            end else begin
              $display("PASS [beat 0]: data=%h keep=%b last=%b",
                       m_axis_tdata, m_axis_tkeep, m_axis_tlast);
            end
          end

          1: begin
            if (m_axis_tdata !== 16'hDDCC || m_axis_tkeep !== 2'b11 ||
                m_axis_tlast !== 1'b1 || m_axis_tuser !== 1'b1) begin
              $display("FAIL [beat 1]: got data=%h keep=%b last=%b user=%b",
                       m_axis_tdata, m_axis_tkeep, m_axis_tlast, m_axis_tuser);
              out_err = out_err + 1;
            end else begin
              $display("PASS [beat 1]: data=%h keep=%b last=%b user=%b",
                       m_axis_tdata, m_axis_tkeep, m_axis_tlast, m_axis_tuser);
            end
          end

          default: begin
            $display("FAIL [extra beat %0d]: data=%h keep=%b last=%b user=%b",
                     out_idx, m_axis_tdata, m_axis_tkeep, m_axis_tlast, m_axis_tuser);
            out_err = out_err + 1;
          end
        endcase

        out_idx = out_idx + 1;
      end
    end
  end

  // 5-cycle reset + 20-cycle idle wait + one Appendix A packet (0104 BBAA DDCC FFEE -> BBAA DDCC)
  initial begin
    rst           <= 1'b1;
    s_axis_tvalid <= 1'b0;
    s_axis_tdata  <= 16'h0000;
    s_axis_tkeep  <= 2'b00;
    s_axis_tlast  <= 1'b0;

    repeat (5) @(posedge clk);
    rst <= 1'b0;

    // Wait 20 cycles after reset deassertion and check m_axis_tvalid stays low
    repeat (20) begin
      @(posedge clk);
      if (m_axis_tvalid !== 1'b0) begin
        $display("FAIL [reset]: m_axis_tvalid=%b at %0t during post-reset wait",
                 m_axis_tvalid, $time);
        rst_err = rst_err + 1;
      end
    end
    if (rst_err == 0) begin
      $display("PASS [reset]: m_axis_tvalid=0 for 20 cycles after reset");
    end

    // Beat 0: Header (Type=01, Length=04)
    s_axis_tvalid <= 1'b1;
    s_axis_tdata  <= 16'h0104;
    s_axis_tkeep  <= 2'b11;
    s_axis_tlast  <= 1'b0;
    do @(posedge clk); while (!s_axis_tready);

    // Beat 1: Payload D1, D0
    s_axis_tdata  <= 16'hBBAA;
    s_axis_tkeep  <= 2'b11;
    s_axis_tlast  <= 1'b0;
    do @(posedge clk); while (!s_axis_tready);

    // Beat 2: Payload D3, D2
    s_axis_tdata  <= 16'hDDCC;
    s_axis_tkeep  <= 2'b11;
    s_axis_tlast  <= 1'b0;
    do @(posedge clk); while (!s_axis_tready);

    // Beat 3: Trailer
    s_axis_tdata  <= 16'hFFEE;
    s_axis_tkeep  <= 2'b11;
    s_axis_tlast  <= 1'b1;
    do @(posedge clk); while (!s_axis_tready);

    // Deassert input valid and wait 20 cycles
    s_axis_tvalid <= 1'b0;
    s_axis_tdata  <= 16'h0000;
    s_axis_tkeep  <= 2'b00;
    s_axis_tlast  <= 1'b0;

    repeat (20) @(posedge clk);
    #1;

    if (out_idx != 2) begin
      $display("FAIL [count]: expected 2 output beats, got %0d", out_idx);
      rst_err = rst_err + 1;
    end

    if ((rst_err + out_err) == 0)
      $display("TEST PASSED");
    else
      $display("TEST FAILED (errors=%0d)", rst_err + out_err);

    $finish;
  end

endmodule