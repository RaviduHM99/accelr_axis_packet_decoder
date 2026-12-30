`timescale 1ns/1ps

module tb_accelr_axis_packet_decoder #(
  // Invalid packet policy:
  //   Discard unsupported types, incomplete headers, header-only packets, and
  //   zero-length packets with no payload; forward truncated payloads and
  //   zero-length packets WITH payload bytes, ending with tlast=1, tuser=0.
  parameter int NUM_RAND     = 400,
  parameter int LATENCY      = 6,   // Expected cycles from input header transfer to first output beat
  parameter int FIFO_DEPTH   = 512  // Output FIFO depth for almost_full / backpressure testing
);

  localparam int CLK_PERIOD    = 10;
  localparam int HDR_BUF_DEPTH = 256;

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

  // =========================================================================
  // 1. Shared Types, Expected Queue, Controls, and Counters
  // =========================================================================
  typedef struct {
    logic [15:0] tdata;
    logic [1:0]  tkeep;
    logic        tlast;
  } beat_t;

  typedef struct {
    int         pkt_id;        // Matches header transfer index recorded by monitor
    bit         is_valid;      // 1=valid payload (tuser=1), 0=invalid flagged (tuser=0)
    bit         is_trunc;      // 1=truncated payload
    bit         check_lat;     // 1=check header-to-first-output latency == latency_cycles
    bit         log_lat;       // 1=print PASS message with measured latency
    logic [7:0] bytes[$];      // Expected payload bytes
    string      name;
  } exp_pkt_t;

  exp_pkt_t   exp_q[$];
  logic [7:0] got_bytes[$];

  int rand_pkts      = NUM_RAND;
  int latency_cycles = LATENCY;
  int fifo_depth     = FIFO_DEPTH;
  int seed_val       = 32'h2026_1229;

  int ready_mode  = 0;         // 0=always 1, 1=always 0, 2=toggle, 3=random 50%, 4=bursty stalls
  int cycle_cnt   = 0;
  int next_pkt_id = 0;         // Main-test packet sequence counter (reset in do_reset_and_check)

  int tp_first    = 0;
  int tp_last     = 0;
  int tp_beats    = 0;
  bit tp_en       = 1'b0;

  // Monitor-owned counters
  int mon_err      = 0;
  int pass_valid   = 0;
  int pass_invalid = 0;
  int lat_passed   = 0;

  // Main-test-owned counters
  int tb_err       = 0;
  int cnt_valid    = 0;
  int cnt_unsupp   = 0;
  int cnt_inc_hdr  = 0;
  int cnt_zero_len = 0;
  int cnt_hdr_only = 0;
  int cnt_trunc    = 0;

  // =========================================================================
  // 2. Backpressure Generator (independent initial block)
  // =========================================================================
  initial begin
    int burst_cnt;
    bit burst_stall;
    burst_cnt   = 0;
    burst_stall = 1'b0;

    forever begin
      @(posedge clk);
      if (rst) begin
        m_axis_tready <= (ready_mode == 0) ? 1'b1 : 1'b0;
        burst_cnt      = 0;
        burst_stall    = 1'b0;
      end else begin
        case (ready_mode)
          0: m_axis_tready <= 1'b1;
          1: m_axis_tready <= 1'b0;
          2: m_axis_tready <= ~m_axis_tready;
          3: m_axis_tready <= ($urandom_range(1, 0) == 1);
          4: begin
            if (burst_cnt <= 0) begin
              burst_stall = ~burst_stall;
              burst_cnt   = burst_stall ? $urandom_range(8, 2) : $urandom_range(5, 1);
            end else begin
              burst_cnt = burst_cnt - 1;
            end
            m_axis_tready <= ~burst_stall;
          end
          default: m_axis_tready <= 1'b1;
        endcase
      end
    end
  end

  // =========================================================================
  // 3. Input Timestamp Tracker, Output Monitor & Self-Checker
  // =========================================================================
  initial begin
    exp_pkt_t   exp;
    logic [1:0] exp_last_keep;
    bit         ok;
    bit         in_pkt_active;
    bit         out_pkt_active;
    int         mon_in_pkt_id;
    int         hdr_cyc_buf [0:HDR_BUF_DEPTH-1];
    bit         hdr_cyc_vld [0:HDR_BUF_DEPTH-1];
    int         h_idx;
    int         obs_lat;

    in_pkt_active  = 1'b0;
    out_pkt_active = 1'b0;
    mon_in_pkt_id  = 0;
    for (int k = 0; k < HDR_BUF_DEPTH; k = k + 1) begin
      hdr_cyc_buf[k] = 0;
      hdr_cyc_vld[k] = 1'b0;
    end

    forever begin
      @(posedge clk);
      cycle_cnt = cycle_cnt + 1;

      if (rst) begin
        got_bytes.delete();
        in_pkt_active  = 1'b0;
        out_pkt_active = 1'b0;
        mon_in_pkt_id  = 0;
        for (int k = 0; k < HDR_BUF_DEPTH; k = k + 1) begin
          hdr_cyc_vld[k] = 1'b0;
        end
      end else begin
        // Record exact cycle when each input packet header transfers
        if (s_axis_tvalid && s_axis_tready) begin
          if (!in_pkt_active) begin
            h_idx              = mon_in_pkt_id % HDR_BUF_DEPTH;
            hdr_cyc_buf[h_idx] = cycle_cnt;
            hdr_cyc_vld[h_idx] = 1'b1;
            mon_in_pkt_id      = mon_in_pkt_id + 1;
          end
          in_pkt_active = (s_axis_tlast === 1'b0);
        end

        // Monitor & verify output transfers
        if (m_axis_tvalid && m_axis_tready) begin
          // Check header-to-first-output latency on the first beat of each expected packet
          if (!out_pkt_active && (exp_q.size() > 0)) begin
            h_idx = exp_q[0].pkt_id % HDR_BUF_DEPTH;
            if (hdr_cyc_vld[h_idx]) begin
              obs_lat            = cycle_cnt - hdr_cyc_buf[h_idx];
              hdr_cyc_vld[h_idx] = 1'b0;
              if (exp_q[0].check_lat) begin
                if (obs_lat != latency_cycles) begin
                  $display("FAIL [latency: %s]: expected %0d cycles from header, got %0d (hdr_cyc=%0d out_cyc=%0d)",
                           exp_q[0].name, latency_cycles, obs_lat, hdr_cyc_buf[h_idx], cycle_cnt);
                  mon_err = mon_err + 1;
                end else begin
                  lat_passed = lat_passed + 1;
                  if (exp_q[0].log_lat) begin
                    $display("PASS [latency: %s]: %0d cycles from header (hdr_cyc=%0d out_cyc=%0d)",
                             exp_q[0].name, obs_lat, hdr_cyc_buf[h_idx], cycle_cnt);
                  end
                end
              end
            end else if (exp_q[0].check_lat) begin
              $display("FAIL [latency: %s]: missing header timestamp for pkt_id=%0d",
                       exp_q[0].name, exp_q[0].pkt_id);
              mon_err = mon_err + 1;
            end
          end

          // Throughput measurement window
          if (tp_en) begin
            if (tp_beats == 0) tp_first = cycle_cnt;
            tp_beats = tp_beats + 1;
            if (m_axis_tlast === 1'b1) tp_last = cycle_cnt;
          end

          // Catch unknown tlast
          if ((m_axis_tlast !== 1'b0) && (m_axis_tlast !== 1'b1)) begin
            $display("FAIL [unknown tlast]: m_axis_tlast=%b at %0t", m_axis_tlast, $time);
            mon_err = mon_err + 1;
          end

          // Check interior beats keep both byte lanes valid (packed byte ordering)
          if ((m_axis_tlast === 1'b0) && (m_axis_tkeep !== 2'b11)) begin
            $display("FAIL [mid-pkt tkeep]: expected 2'b11, got %b at %0t", m_axis_tkeep, $time);
            mon_err = mon_err + 1;
          end

          // Reconstruct output bytes using m_axis_tkeep (ignores masked upper lane on odd last beat)
          if (m_axis_tkeep[0]) got_bytes.push_back(m_axis_tdata[7:0]);
          if (m_axis_tkeep[1]) got_bytes.push_back(m_axis_tdata[15:8]);

          out_pkt_active = (m_axis_tlast === 1'b0);

          // Verify complete packet on m_axis_tlast
          if (m_axis_tlast === 1'b1) begin
            if (exp_q.size() == 0) begin
              $display("FAIL [unexpected output] at %0t: got %0d bytes, tuser=%b, tkeep=%b",
                       $time, got_bytes.size(), m_axis_tuser, m_axis_tkeep);
              mon_err = mon_err + 1;
            end else begin
              exp = exp_q.pop_front();
              ok  = 1'b1;

              if (exp.is_valid) begin
                exp_last_keep = ((exp.bytes.size() % 2) == 1) ? 2'b01 : 2'b11;

                if (m_axis_tuser !== 1'b1) begin
                  $display("FAIL [%s]: expected tuser=1, got %b", exp.name, m_axis_tuser);
                  ok = 1'b0; mon_err = mon_err + 1;
                end
                if (m_axis_tkeep !== exp_last_keep) begin
                  $display("FAIL [%s]: expected last tkeep=%b, got %b",
                           exp.name, exp_last_keep, m_axis_tkeep);
                  ok = 1'b0; mon_err = mon_err + 1;
                end
                if (got_bytes.size() != exp.bytes.size()) begin
                  $display("FAIL [%s]: len mismatch exp=%0d got=%0d (check tlast cutoff & trailer discard)",
                           exp.name, exp.bytes.size(), got_bytes.size());
                  ok = 1'b0; mon_err = mon_err + 1;
                end else begin
                  for (int i = 0; i < exp.bytes.size(); i++) begin
                    if (got_bytes[i] !== exp.bytes[i]) begin
                      $display("FAIL [%s]: byte[%0d] exp=%02h got=%02h",
                               exp.name, i, exp.bytes[i], got_bytes[i]);
                      ok = 1'b0; mon_err = mon_err + 1;
                      break;
                    end
                  end
                end
                if (ok) pass_valid = pass_valid + 1;
              end else begin
                // Flagged invalid packet: tlast=1 must have tuser=0
                if (m_axis_tuser !== 1'b0) begin
                  $display("FAIL [%s]: invalid pkt expected tuser=0, got %b", exp.name, m_axis_tuser);
                  ok = 1'b0; mon_err = mon_err + 1;
                end

                // Truncated & zero-len-with-payload must forward exact received payload bytes
                exp_last_keep = ((exp.bytes.size() % 2) == 1) ? 2'b01 : 2'b11;

                if (m_axis_tkeep !== exp_last_keep) begin
                  $display("FAIL [%s]: invalid pkt expected last tkeep=%b, got %b",
                           exp.name, exp_last_keep, m_axis_tkeep);
                  ok = 1'b0; mon_err = mon_err + 1;
                end
                if (got_bytes.size() != exp.bytes.size()) begin
                  $display("FAIL [%s]: invalid pkt len mismatch exp=%0d got=%0d",
                           exp.name, exp.bytes.size(), got_bytes.size());
                  ok = 1'b0; mon_err = mon_err + 1;
                end else begin
                  for (int i = 0; i < exp.bytes.size(); i++) begin
                    if (got_bytes[i] !== exp.bytes[i]) begin
                      $display("FAIL [%s]: invalid pkt byte[%0d] exp=%02h got=%02h",
                               exp.name, i, exp.bytes[i], got_bytes[i]);
                      ok = 1'b0; mon_err = mon_err + 1;
                      break;
                    end
                  end
                end

                if (ok) pass_invalid = pass_invalid + 1;
              end
            end

            got_bytes.delete();
          end
        end
      end
    end
  end

  // =========================================================================
  // 4. Reusable Helper Tasks
  // =========================================================================
  task automatic idle_input(input int cycles = 1);
    s_axis_tvalid <= 1'b0;
    s_axis_tdata  <= 16'h0000;
    s_axis_tkeep  <= 2'b00;
    s_axis_tlast  <= 1'b0;
    repeat (cycles) @(posedge clk);
  endtask

  task automatic do_reset_and_check(
    input string label,
    input int    rst_cycles = 5
  );
    int r_err;
    int post_rst_cycles;
    r_err           = 0;
    post_rst_cycles = ((latency_cycles + 14) > 20) ? (latency_cycles + 14) : 20;
    ready_mode      = 0;
    rst             <= 1'b1;
    s_axis_tvalid   <= 1'b0;
    s_axis_tdata    <= 16'h0000;
    s_axis_tkeep    <= 2'b00;
    s_axis_tlast    <= 1'b0;

    repeat (rst_cycles) @(posedge clk);
    exp_q.delete();                // Discard any pre-reset expected entries
    next_pkt_id = 0;               // Resync with monitor's mon_in_pkt_id
    rst <= 1'b0;

    // Wait at least 20 cycles (or latency_cycles + 14) after reset deassertion
    repeat (post_rst_cycles) begin
      @(posedge clk);
      if (m_axis_tvalid !== 1'b0) begin
        $display("FAIL [reset: %s]: m_axis_tvalid=%b at %0t", label, m_axis_tvalid, $time);
        r_err  = r_err + 1;
        tb_err = tb_err + 1;
      end
    end
    if (r_err == 0) begin
      $display("PASS [reset: %s]: m_axis_tvalid=0 for %0d cycles", label, post_rst_cycles);
    end
  endtask

  task automatic wait_drain(input int timeout = 0);
    int waited;
    int max_wait;
    int quiet_cycles;
    waited       = 0;
    max_wait     = (timeout > 0) ? timeout : (latency_cycles + 600);
    quiet_cycles = ((latency_cycles + 14) > 20) ? (latency_cycles + 14) : 20;
    ready_mode   = 0;
    idle_input(1);
    #1;
    while ((exp_q.size() != 0 || got_bytes.size() != 0 || m_axis_tvalid !== 1'b0) &&
           (waited < max_wait)) begin
      @(posedge clk);
      #1;
      waited = waited + 1;
    end
    if (exp_q.size() != 0 || got_bytes.size() != 0 || m_axis_tvalid !== 1'b0) begin
      $display("FAIL [drain timeout]: exp_q=%0d partial_got=%0d m_axis_tvalid=%b",
               exp_q.size(), got_bytes.size(), m_axis_tvalid);
      tb_err = tb_err + 1;
    end
    // Quiet window verifies no trailer bytes or suppressed invalid packets leak out
    repeat (quiet_cycles) begin
      @(posedge clk);
      #1;
      if (m_axis_tvalid !== 1'b0) begin
        $display("FAIL [spurious output]: m_axis_tvalid=%b while idle at %0t",
                 m_axis_tvalid, $time);
        tb_err = tb_err + 1;
      end
    end
  endtask

  // Drives beat array; leaves s_axis_tvalid=1 on exit for zero-gap back-to-back calls
  task automatic drive_beats(input beat_t beats[$], input int max_gap = 0);
    int gap;
    for (int i = 0; i < beats.size(); i++) begin
      if ((i > 0) && (max_gap > 0)) begin
        gap = $urandom_range(max_gap, 0);
        if (gap > 0) idle_input(gap);
      end
      s_axis_tvalid <= 1'b1;
      s_axis_tdata  <= beats[i].tdata;
      s_axis_tkeep  <= beats[i].tkeep;
      s_axis_tlast  <= beats[i].tlast;
      do @(posedge clk); while (!s_axis_tready);
    end
  endtask

  // Builds packet, pushes expected result BEFORE driving (cut-through safe)
  task automatic send_pkt(
    input logic [7:0] p_type,
    input int         decl_len,
    input int         actual_bytes,
    input bit         incomplete_hdr = 1'b0,
    input logic [7:0] inc_upper_byte = 8'h01,
    input int         max_gap        = 0,
    input bit         push_exp       = 1'b1,
    input string      label          = "pkt",
    input bit         check_lat      = 1'b0,
    input bit         log_lat        = 1'b0
  );
    beat_t      beats[$];
    beat_t      b;
    exp_pkt_t   ep;
    logic [7:0] raw[$];
    int         v;
    int         cur_pkt_id;

    cur_pkt_id  = next_pkt_id;
    next_pkt_id = next_pkt_id + 1;

    beats          = {};
    raw            = {};
    ep.pkt_id      = cur_pkt_id;
    ep.is_valid    = 1'b0;
    ep.is_trunc    = 1'b0;
    ep.check_lat   = 1'b0;
    ep.log_lat     = 1'b0;
    ep.bytes       = {};
    ep.name        = label;

    if (incomplete_hdr) begin
      b.tdata = {inc_upper_byte, decl_len[7:0]};
      b.tkeep = 2'b01;
      b.tlast = 1'b1;
      beats.push_back(b);

      if (push_exp) begin
        cnt_inc_hdr = cnt_inc_hdr + 1;
        // Incomplete header: discarded (no output)
      end
    end else begin
      for (int i = 0; i < actual_bytes; i++) begin
        v = $urandom_range(255, 0);
        raw.push_back(v[7:0]);
      end

      if (push_exp) begin
        if (p_type != 8'h01) begin
          cnt_unsupp = cnt_unsupp + 1;
          // Unsupported type (tdata[15:8] != 1): ALWAYS no output
        end else if (decl_len == 0) begin
          cnt_zero_len = cnt_zero_len + 1;
          if (actual_bytes > 0) begin
            ep.check_lat = check_lat;
            ep.log_lat   = log_lat;
            for (int i = 0; i < actual_bytes; i++) ep.bytes.push_back(raw[i]);
            exp_q.push_back(ep);
          end
        end else if (actual_bytes == 0) begin
          cnt_hdr_only = cnt_hdr_only + 1;
          // Valid header with tlast=1 and no payload: discarded (no output)
        end else if (actual_bytes < decl_len) begin
          cnt_trunc    = cnt_trunc + 1;
          ep.is_trunc  = 1'b1;
          ep.check_lat = check_lat;
          ep.log_lat   = log_lat;
          for (int i = 0; i < actual_bytes; i++) ep.bytes.push_back(raw[i]);
          exp_q.push_back(ep);
        end else begin
          cnt_valid    = cnt_valid + 1;
          ep.is_valid  = 1'b1;
          ep.check_lat = check_lat;
          ep.log_lat   = log_lat;
          // Push ONLY the first decl_len bytes; trailing bytes must NOT be output
          for (int i = 0; i < decl_len; i++) ep.bytes.push_back(raw[i]);
          exp_q.push_back(ep);
        end
      end

      // Header beat (tlast=1 immediately if actual_bytes==0)
      b.tdata = {p_type, decl_len[7:0]};
      b.tkeep = 2'b11;
      b.tlast = (actual_bytes == 0);
      beats.push_back(b);

      // Payload + trailer beats (packed AXI4-Stream byte ordering)
      for (int i = 0; i < actual_bytes; i += 2) begin
        b.tdata[7:0] = raw[i];
        if ((i + 1) < actual_bytes) begin
          b.tdata[15:8] = raw[i + 1];
          b.tkeep       = 2'b11;
        end else begin
          b.tdata[15:8] = 8'hEE;   // Non-zero garbage in masked upper lane
          b.tkeep       = 2'b01;
        end
        b.tlast = ((i + 2) >= actual_bytes);
        beats.push_back(b);
      end
    end

    drive_beats(beats, max_gap);
  endtask

  task automatic send_raw_words(
    input logic [15:0] words[$],
    input logic [1:0]  last_keep,
    input bit          has_exp,
    input bit          exp_valid,
    input bit          exp_trunc,
    input logic [7:0]  exp_bytes[$],
    input string       label,
    input bit          check_lat = 1'b0,
    input bit          log_lat   = 1'b0
  );
    beat_t    beats[$];
    beat_t    b;
    exp_pkt_t ep;
    int       cur_pkt_id;

    cur_pkt_id  = next_pkt_id;
    next_pkt_id = next_pkt_id + 1;

    beats = {};
    if (has_exp) begin
      ep.pkt_id    = cur_pkt_id;
      ep.is_valid  = exp_valid;
      ep.is_trunc  = exp_trunc;
      ep.check_lat = check_lat;
      ep.log_lat   = log_lat;
      ep.bytes     = exp_bytes;
      ep.name      = label;
      exp_q.push_back(ep);
    end

    for (int i = 0; i < words.size(); i++) begin
      b.tdata = words[i];
      b.tlast = (i == (words.size() - 1));
      b.tkeep = b.tlast ? last_keep : 2'b11;
      beats.push_back(b);
    end
    drive_beats(beats, 0);
  endtask

  // =========================================================================
  // 5. All Directed & Randomized Test Cases
  // =========================================================================
  initial begin
    int          lens[4];
    int          trls[4];
    logic [7:0]  bad_types[4];
    logic [15:0] w[$];
    logic [7:0]  eb[$];
    exp_pkt_t    ep;
    int          seed_tmp;
    int          stall_w;
    int          af_bulk_pkts, af_small_pkts, af_i, af_len, af_act;
    int          af_beats_sent, af_pkts_sent, af_tready_low;
    int          af_first_low_beats, af_accept_after_low;
    logic [7:0]  af_type;
    bit          af_release_seen, af_driver_done;
    int          p, roll, len, trl, bt, actual, ub;

    lens      = '{1, 2, 254, 255};
    trls      = '{0, 1, 2, 5};
    bad_types = '{8'h00, 8'h02, 8'h7F, 8'hFF};

    // Runtime plusargs override (+LATENCY, +FIFO_DEPTH, +RAND_PKTS, +SEED)
    if ($value$plusargs("LATENCY=%d", latency_cycles)) begin
      if (latency_cycles < 0) begin
        $fatal(1, "Invalid +LATENCY=%0d (expected >= 0)", latency_cycles);
      end
    end
    if ($value$plusargs("FIFO_DEPTH=%d", fifo_depth)) begin
      if (fifo_depth <= 0) begin
        $fatal(1, "Invalid +FIFO_DEPTH=%0d (expected > 0)", fifo_depth);
      end
    end
    void'($value$plusargs("RAND_PKTS=%d", rand_pkts));
    void'($value$plusargs("SEED=%d", seed_val));
    seed_tmp = $urandom(seed_val);

    $display("============================================================");
    $display("tb_accelr_axis_packet_decoder | LATENCY=%0d | FIFO_DEPTH=%0d | SEED=0x%08h",
             latency_cycles, fifo_depth, seed_val);
    $display("============================================================");

    // --- Test 1: Power-up reset (5 cycles asserted + >=20-cycle idle check) ---
    do_reset_and_check("power_up", 5);

    // --- Test 2: Exact Appendix A & clarified rule vectors ---
    $display("--- Test 2: Appendix A & explicit cutoff / drop examples ---");

    // 2a. 0104 BBAA DDCC FFEE -> BBAA DDCC (tlast=1, tuser=1 on DDCC; FFEE dropped)
    w  = '{16'h0104, 16'hBBAA, 16'hDDCC, 16'hFFEE};
    eb = '{8'hAA, 8'hBB, 8'hCC, 8'hDD};
    cnt_valid = cnt_valid + 1;
    send_raw_words(w, 2'b11, 1'b1, 1'b1, 1'b0, eb, "appA_valid_even_trl", 1'b1, 1'b1);

    // 2b. 0103 BBAA DDCC -> BBAA XXCC (tkeep=2'b01, tlast=1, tuser=1 on byte 3; DD dropped)
    w  = '{16'h0103, 16'hBBAA, 16'hDDCC};
    eb = '{8'hAA, 8'hBB, 8'hCC};
    cnt_valid = cnt_valid + 1;
    send_raw_words(w, 2'b11, 1'b1, 1'b1, 1'b0, eb, "appA_valid_odd_trl", 1'b1, 1'b1);

    // 2c. 0103 + 3 halfwords (6 bytes) -> BBAA XXCC (tlast=1, tuser=1 at byte 3; DD,EE,FF dropped)
    w  = '{16'h0103, 16'hBBAA, 16'hDDCC, 16'hFFEE};
    eb = '{8'hAA, 8'hBB, 8'hCC};
    cnt_valid = cnt_valid + 1;
    send_raw_words(w, 2'b11, 1'b1, 1'b1, 1'b0, eb, "odd_len3_3hw_6bytes_cutoff", 1'b1, 1'b1);

    // 2d. 0106 BBAA DDCC -> truncated; expects BBAA DDCC with tlast=1, tuser=0
    w  = '{16'h0106, 16'hBBAA, 16'hDDCC};
    eb = '{8'hAA, 8'hBB, 8'hCC, 8'hDD};
    cnt_trunc = cnt_trunc + 1;
    send_raw_words(w, 2'b11, 1'b1, 1'b0, 1'b1, eb, "appA_truncated", 1'b1, 1'b1);

    // 2e. 0204 BBAA DDCC -> unsupported type, no output
    w  = '{16'h0204, 16'hBBAA, 16'hDDCC};
    eb = '{};
    cnt_unsupp = cnt_unsupp + 1;
    send_raw_words(w, 2'b11, 1'b0, 1'b0, 1'b0, eb, "appA_unsupp_type");

    // 2f. 0204 AABB BBCC -> unsupported type (tdata[15:8]=0x02 != 0x01), no output
    w  = '{16'h0204, 16'hAABB, 16'hBBCC};
    eb = '{};
    cnt_unsupp = cnt_unsupp + 1;
    send_raw_words(w, 2'b11, 1'b0, 1'b0, 1'b0, eb, "unsupp_0204_aabb_bbcc");

    // 2g. 0104 (tlast=1 on header, no payload) -> no output
    w  = '{16'h0104};
    eb = '{};
    cnt_hdr_only = cnt_hdr_only + 1;
    send_raw_words(w, 2'b11, 1'b0, 1'b0, 1'b0, eb, "appA_hdr_only_0104");

    // 2h. 0100 BBAA -> zero declared length; expects BBAA with tlast=1, tuser=0
    w  = '{16'h0100, 16'hBBAA};
    eb = '{8'hAA, 8'hBB};
    cnt_zero_len = cnt_zero_len + 1;
    send_raw_words(w, 2'b11, 1'b1, 1'b0, 1'b0, eb, "appA_zero_len", 1'b1, 1'b1);
    wait_drain();

    // --- Test 3: Boundary lengths (1, 2, 254, 255) x trailers (0, 1, 2, 5) + stalls/gaps ---
    $display("--- Test 3: Boundary lengths, trailers & long trailers ---");
    foreach (lens[li]) begin
      foreach (trls[ti]) begin
        send_pkt(8'h01, lens[li], lens[li] + trls[ti], 1'b0, 8'h00, 0, 1'b1,
                 $sformatf("bnd_len%0d_trl%0d", lens[li], trls[ti]), 1'b1, 1'b0);
      end
    end
    wait_drain();

    // Boundary lengths + long multi-beat trailers (odd & even) under stalls and input gaps
    ready_mode = 3;
    foreach (lens[li]) begin
      send_pkt(8'h01, lens[li], lens[li] + ((li % 2) == 0 ? 20 : 21), 1'b0, 8'h00, 2, 1'b1,
               $sformatf("bnd_stall_len%0d", lens[li]), 1'b0, 1'b0);
    end
    wait_drain();

    // --- Test 4: Unsupported types (tdata[15:8] != 1: normal, len=0, hdr-only, truncated) ---
    $display("--- Test 4: Unsupported types ---");
    foreach (bad_types[i]) begin
      send_pkt(bad_types[i], 6, 9, 1'b0, 8'h00, 0, 1'b1, "unsupp_normal");
      send_pkt(bad_types[i], 0, 2, 1'b0, 8'h00, 0, 1'b1, "unsupp_len0");
      send_pkt(bad_types[i], 8, 0, 1'b0, 8'h00, 0, 1'b1, "unsupp_hdr_only");
      send_pkt(bad_types[i], 8, 3, 1'b0, 8'h00, 0, 1'b1, "unsupp_trunc");
      send_pkt(8'h01,        3, 3, 1'b0, 8'h00, 0, 1'b1, "valid_after_unsupp", 1'b1, 1'b0);
    end
    wait_drain();

    // --- Test 5: Invalid packet variants (incl. exact upper byte 0x01 in incomplete hdr) ---
    $display("--- Test 5: Invalid variants ---");
    send_pkt(8'h01, 4,   0,   1'b1, 8'h01, 0, 1'b1, "inc_hdr_upper01_len4");
    send_pkt(8'h01, 0,   0,   1'b1, 8'h01, 0, 1'b1, "inc_hdr_upper01_len0");
    send_pkt(8'h02, 4,   0,   1'b1, 8'h02, 0, 1'b1, "inc_hdr_upper02_len4");
    send_pkt(8'hFF, 1,   0,   1'b1, 8'hFF, 0, 1'b1, "inc_hdr_upperFF_len1");

    send_pkt(8'h01, 1,   0,   1'b0, 8'h00, 0, 1'b1, "hdr_only_len1");
    send_pkt(8'h01, 4,   0,   1'b0, 8'h00, 0, 1'b1, "hdr_only_len4");
    send_pkt(8'h01, 255, 0,   1'b0, 8'h00, 0, 1'b1, "hdr_only_len255");

    send_pkt(8'h01, 0,   0,   1'b0, 8'h00, 0, 1'b1, "zero_len_no_data");
    send_pkt(8'h01, 0,   1,   1'b0, 8'h00, 0, 1'b1, "zero_len_1byte",      1'b1, 1'b0);
    send_pkt(8'h01, 0,   2,   1'b0, 8'h00, 0, 1'b1, "zero_len_2bytes",     1'b1, 1'b0);
    send_pkt(8'h01, 0,   5,   1'b0, 8'h00, 0, 1'b1, "zero_len_5bytes",     1'b1, 1'b0);

    send_pkt(8'h01, 2,   1,   1'b0, 8'h00, 0, 1'b1, "trunc_2_got_1",       1'b1, 1'b0);
    send_pkt(8'h01, 5,   4,   1'b0, 8'h00, 0, 1'b1, "trunc_5_got_4",       1'b1, 1'b0);
    send_pkt(8'h01, 255, 1,   1'b0, 8'h00, 0, 1'b1, "trunc_255_got_1",     1'b1, 1'b0);
    send_pkt(8'h01, 255, 254, 1'b0, 8'h00, 0, 1'b1, "trunc_255_got_254",   1'b1, 1'b0);
    send_pkt(8'h01, 5,   8,   1'b0, 8'h00, 0, 1'b1, "valid_recovery",      1'b1, 1'b0);
    wait_drain();

    // --- Test 6: Consecutive packets, guaranteed input gaps & sustained stalls ---
    $display("--- Test 6: Consecutive packets, guaranteed gaps & downstream stalls ---");
    // 6a. Zero-gap back-to-back mixed error transitions (checks exact LATENCY)
    send_pkt(8'h01, 1, 1,  1'b0, 8'h00, 0, 1'b1, "b2b_valid_1",              1'b1, 1'b0);
    send_pkt(8'h01, 4, 0,  1'b1, 8'h01, 0, 1'b1, "b2b_inc_hdr");
    send_pkt(8'h01, 4, 24, 1'b0, 8'h00, 0, 1'b1, "b2b_long_trl",             1'b1, 1'b0);
    send_pkt(8'h01, 6, 3,  1'b0, 8'h00, 0, 1'b1, "b2b_trunc",                1'b1, 1'b0);
    send_pkt(8'h01, 3, 6,  1'b0, 8'h00, 0, 1'b1, "b2b_odd3_6b_after_trunc",  1'b1, 1'b0);
    send_pkt(8'h01, 5, 0,  1'b0, 8'h00, 0, 1'b1, "b2b_hdr_only");
    send_pkt(8'h01, 2, 2,  1'b0, 8'h00, 0, 1'b1, "b2b_valid_after_hdr_only", 1'b1, 1'b0);
    send_pkt(8'h01, 0, 2,  1'b0, 8'h00, 0, 1'b1, "b2b_zero_len",             1'b1, 1'b0);
    send_pkt(8'h03, 6, 6,  1'b0, 8'h00, 0, 1'b1, "b2b_unsupp");
    send_pkt(8'h01, 7, 9,  1'b0, 8'h00, 0, 1'b1, "b2b_valid_end",            1'b1, 1'b0);
    wait_drain();

    // 6b. Guaranteed input gaps (after header, mid-payload, and before trailer)
    ep.pkt_id      = next_pkt_id;
    next_pkt_id    = next_pkt_id + 1;
    ep.is_valid    = 1'b1;
    ep.is_trunc    = 1'b0;
    ep.check_lat   = 1'b0;
    ep.log_lat     = 1'b0;
    ep.bytes       = '{8'hA0, 8'hA1, 8'hA2, 8'hA3, 8'hA4, 8'hA5};
    ep.name        = "guaranteed_gaps_hdr_pay_trl";
    exp_q.push_back(ep);
    cnt_valid = cnt_valid + 1;

    s_axis_tvalid <= 1'b1; s_axis_tdata <= 16'h0106; s_axis_tkeep <= 2'b11; s_axis_tlast <= 1'b0;
    do @(posedge clk); while (!s_axis_tready);
    idle_input(3);
    s_axis_tvalid <= 1'b1; s_axis_tdata <= 16'hA1A0; s_axis_tkeep <= 2'b11; s_axis_tlast <= 1'b0;
    do @(posedge clk); while (!s_axis_tready);
    idle_input(2);
    s_axis_tvalid <= 1'b1; s_axis_tdata <= 16'hA3A2; s_axis_tkeep <= 2'b11; s_axis_tlast <= 1'b0;
    do @(posedge clk); while (!s_axis_tready);
    idle_input(2);
    s_axis_tvalid <= 1'b1; s_axis_tdata <= 16'hA5A4; s_axis_tkeep <= 2'b11; s_axis_tlast <= 1'b0;
    do @(posedge clk); while (!s_axis_tready);
    idle_input(2);
    s_axis_tvalid <= 1'b1; s_axis_tdata <= 16'hFFEE; s_axis_tkeep <= 2'b11; s_axis_tlast <= 1'b1;
    do @(posedge clk); while (!s_axis_tready);
    wait_drain();

    // 6c. Alternating 1-on/1-off downstream stalls
    ready_mode = 2;
    send_pkt(8'h01, 8,  10, 1'b0, 8'h00, 2, 1'b1, "stall_toggle_even");
    send_pkt(8'h01, 11, 12, 1'b0, 8'h00, 2, 1'b1, "stall_toggle_odd");
    wait_drain();

    // 6d. Directed sustained 12-cycle downstream stall (deadlock-safe)
    ready_mode = 1;
    do @(posedge clk); while (m_axis_tready !== 1'b0);
    fork
      begin
        send_pkt(8'h01, 8, 10, 1'b0, 8'h00, 0, 1'b1, "sustained_stall_12cyc");
        idle_input(0);
      end
      begin
        stall_w = 0;
        while ((m_axis_tvalid !== 1'b1) && (stall_w < (latency_cycles + 60))) begin
          @(posedge clk);
          stall_w = stall_w + 1;
        end
        if (m_axis_tvalid !== 1'b1) begin
          $display("FAIL [sustained_stall]: m_axis_tvalid never asserted under stall");
          tb_err = tb_err + 1;
        end else begin
          repeat (12) @(posedge clk);
        end
        ready_mode = 0;
      end
    join
    wait_drain();

    // 6e. FIFO almost_full / s_axis_tready == 0 backpressure test
    //     Fills close to FIFO_DEPTH (496 beats for depth=512), then sends small
    //     1-2 beat mixed packets (valid even/odd/trailer, unsupported, truncated,
    //     plus a guaranteed mid-packet s_axis_tvalid drop near ~507) so extra
    //     packets accepted after almost_full asserts are verified with zero loss.
    $display("--- Test 6e: FIFO almost_full / s_axis_tready==0 (depth=%0d) ---", fifo_depth);
    ready_mode          = 1;
    af_release_seen     = 1'b0;
    af_driver_done      = 1'b0;
    af_tready_low       = 0;
    af_first_low_beats  = 0;
    af_accept_after_low = 0;
    af_beats_sent       = 0;
    af_pkts_sent        = 0;
    af_bulk_pkts        = (fifo_depth > 32) ? ((fifo_depth - 16) / 16) : 0;
    af_small_pkts       = 72;
    do @(posedge clk); while (m_axis_tready !== 1'b0);

    fork
      begin : af_drv
        // Phase 1: Bulk-fill to fifo_depth - 16 (496 output beats for depth=512)
        for (af_i = 0; (af_i < af_bulk_pkts) && !af_release_seen; af_i = af_i + 1) begin
          send_pkt(8'h01, 32, 32, 1'b0, 8'h00, 0, 1'b1,
                   $sformatf("af_bulk_%0d", af_i));
          af_beats_sent = af_beats_sent + 16;
          af_pkts_sent  = af_pkts_sent + 1;
        end

        // Phase 2: Step past almost_full (~507) and full (512) with small mixed packets
        for (af_i = 0; (af_i < af_small_pkts) && !af_release_seen; af_i = af_i + 1) begin
          if (af_i == 6) begin
            // Guaranteed 3-cycle mid-packet s_axis_tvalid drops approaching almost_full
            ep.pkt_id    = next_pkt_id;
            next_pkt_id  = next_pkt_id + 1;
            ep.is_valid  = 1'b1;
            ep.is_trunc  = 1'b0;
            ep.check_lat = 1'b0;
            ep.log_lat   = 1'b0;
            ep.bytes     = '{8'hD0, 8'hD1, 8'hD2, 8'hD3};
            ep.name      = "af_mid_pkt_tvalid_drop";
            exp_q.push_back(ep);
            cnt_valid = cnt_valid + 1;

            s_axis_tvalid <= 1'b1; s_axis_tdata <= 16'h0104; s_axis_tkeep <= 2'b11; s_axis_tlast <= 1'b0;
            do @(posedge clk); while (!s_axis_tready);
            idle_input(3);
            s_axis_tvalid <= 1'b1; s_axis_tdata <= 16'hD1D0; s_axis_tkeep <= 2'b11; s_axis_tlast <= 1'b0;
            do @(posedge clk); while (!s_axis_tready);
            idle_input(3);
            s_axis_tvalid <= 1'b1; s_axis_tdata <= 16'hD3D2; s_axis_tkeep <= 2'b11; s_axis_tlast <= 1'b1;
            do @(posedge clk); while (!s_axis_tready);

            af_beats_sent = af_beats_sent + 2;
            af_pkts_sent  = af_pkts_sent + 1;
          end else begin
            case (af_i % 6)
              0:       begin af_type = 8'h01; af_len = 2; af_act = 2; end // 1 beat (even)
              1:       begin af_type = 8'h01; af_len = 3; af_act = 3; end // 2 beats (odd)
              2:       begin af_type = 8'h01; af_len = 4; af_act = 6; end // 2 beats (even + 2B trl)
              3:       begin af_type = 8'h01; af_len = 1; af_act = 3; end // 1 beat (odd + 2B trl)
              4:       begin af_type = 8'h02; af_len = 4; af_act = 4; end // unsupported (0 beats)
              default: begin af_type = 8'h01; af_len = 4; af_act = 2; end // 1 beat (truncated, tuser=0)
            endcase
            send_pkt(af_type, af_len, af_act, 1'b0, 8'h00, 0, 1'b1,
                     $sformatf("af_small_%0d", af_i));
            if (af_type == 8'h01) begin
              af_beats_sent = af_beats_sent + (((af_act < af_len ? af_act : af_len) + 1) / 2);
            end
            af_pkts_sent = af_pkts_sent + 1;
          end
        end
        af_driver_done = 1'b1;
      end

      begin : af_mon
        // Hold downstream stalled until s_axis_tready has been low for 15 cycles
        // (lets any in-flight pipeline beats settle into the FIFO without releasing)
        while (!af_driver_done && (af_tready_low < 15)) begin
          @(posedge clk);
          if (s_axis_tvalid && (s_axis_tready === 1'b0)) begin
            if (af_tready_low == 0) af_first_low_beats = af_beats_sent;
            af_tready_low = af_tready_low + 1;
          end else if ((af_tready_low > 0) && s_axis_tvalid && (s_axis_tready === 1'b1)) begin
            af_accept_after_low = af_accept_after_low + 1;
          end
        end
        if ((af_tready_low >= 15) && (m_axis_tvalid !== 1'b1)) begin
          $display("FAIL [almost_full]: m_axis_tvalid=%b while FIFO full/stalled", m_axis_tvalid);
          tb_err = tb_err + 1;
        end
        // Release downstream so the stalled beat/packet and full FIFO drain cleanly
        af_release_seen = 1'b1;
        ready_mode      = 0;
      end
    join

    if (af_tready_low == 0) begin
      $display("FAIL [almost_full]: s_axis_tready never dropped low after %0d pkts (%0d output beats)",
               af_pkts_sent, af_beats_sent);
      tb_err = tb_err + 1;
    end else begin
      $display("PASS [almost_full]: s_axis_tready low for %0d cyc (first low after ~%0d beats, %0d extra handshakes before release, %0d pkts / %0d beats total)",
               af_tready_low, af_first_low_beats, af_accept_after_low, af_pkts_sent, af_beats_sent);
    end

    wait_drain(fifo_depth + 1000);

    // Post-almost_full recovery packet (verifies exact LATENCY returns to normal)
    send_pkt(8'h01, 5, 7, 1'b0, 8'h00, 0, 1'b1, "af_recovery", 1'b1, 1'b1);
    wait_drain();

    // --- Test 7: Exact LATENCY + 1 payload beat/clock throughput ---
    $display("--- Test 7: LATENCY=%0d & 1 beat/clock throughput ---", latency_cycles);
    ready_mode = 0;

    tp_beats = 0; tp_first = 0; tp_last = 0; tp_en = 1'b1;
    send_pkt(8'h01, 16, 16, 1'b0, 8'h00, 0, 1'b1, "tp_even_16b", 1'b1, 1'b1);
    wait_drain();
    tp_en = 1'b0;
    if (tp_beats != 8 || (tp_last - tp_first + 1) != 8) begin
      $display("FAIL [tp_even_16b]: got %0d beats in %0d cycles (exp 8 in 8)",
               tp_beats, tp_last - tp_first + 1);
      tb_err = tb_err + 1;
    end else begin
      $display("PASS [tp_even_16b]: 8 beats in 8 consecutive cycles");
    end

    tp_beats = 0; tp_first = 0; tp_last = 0; tp_en = 1'b1;
    send_pkt(8'h01, 15, 15, 1'b0, 8'h00, 0, 1'b1, "tp_odd_15b", 1'b1, 1'b1);
    wait_drain();
    tp_en = 1'b0;
    if (tp_beats != 8 || (tp_last - tp_first + 1) != 8) begin
      $display("FAIL [tp_odd_15b]: got %0d beats in %0d cycles (exp 8 in 8)",
               tp_beats, tp_last - tp_first + 1);
      tb_err = tb_err + 1;
    end else begin
      $display("PASS [tp_odd_15b]: 8 beats in 8 consecutive cycles");
    end

    tp_beats = 0; tp_first = 0; tp_last = 0; tp_en = 1'b1;
    send_pkt(8'h01, 16, 20, 1'b0, 8'h00, 0, 1'b1, "tp_even_16b_trl4", 1'b1, 1'b1);
    wait_drain();
    tp_en = 1'b0;
    if (tp_beats != 8 || (tp_last - tp_first + 1) != 8) begin
      $display("FAIL [tp_even_16b_trl4]: got %0d beats in %0d cycles (exp 8 in 8)",
               tp_beats, tp_last - tp_first + 1);
      tb_err = tb_err + 1;
    end else begin
      $display("PASS [tp_even_16b_trl4]: 8 beats in 8 consecutive cycles");
    end

    // --- Test 8: Comprehensive synchronous reset scenarios ---
    $display("--- Test 8: Reset scenarios ---");

    // 8a. Mid-input payload reset (after header + 1st payload beat)
    ready_mode = 0;
    s_axis_tvalid <= 1'b1; s_axis_tdata <= 16'h0110; s_axis_tkeep <= 2'b11; s_axis_tlast <= 1'b0;
    do @(posedge clk); while (!s_axis_tready);
    s_axis_tdata  <= 16'h2211; s_axis_tkeep <= 2'b11; s_axis_tlast <= 1'b0;
    do @(posedge clk); while (!s_axis_tready);
    do_reset_and_check("mid_payload", 5);

    // 8b. Active s_axis_tvalid=1 driven directly on the first reset rising edge
    ready_mode    = 0;
    s_axis_tvalid <= 1'b1;
    s_axis_tdata  <= 16'h0102;
    s_axis_tkeep  <= 2'b11;
    s_axis_tlast  <= 1'b0;
    rst           <= 1'b1;
    @(posedge clk);
    do_reset_and_check("active_svalid_on_rst", 4); // 4 more cycles = 5 total

    // 8c. Mid-trailer reset (safe even if LATENCY is small enough for output to start before reset)
    ready_mode     = 0;
    ep.pkt_id      = next_pkt_id;
    next_pkt_id    = next_pkt_id + 1;
    ep.is_valid    = 1'b1;
    ep.is_trunc    = 1'b0;
    ep.check_lat   = 1'b0;
    ep.log_lat     = 1'b0;
    ep.bytes       = '{8'h11, 8'h22};
    ep.name        = "mid_trailer_opt";
    exp_q.push_back(ep);

    s_axis_tvalid <= 1'b1; s_axis_tdata <= 16'h0102; s_axis_tkeep <= 2'b11; s_axis_tlast <= 1'b0;
    do @(posedge clk); while (!s_axis_tready);
    s_axis_tdata  <= 16'h2211; s_axis_tkeep <= 2'b11; s_axis_tlast <= 1'b0;
    do @(posedge clk); while (!s_axis_tready);
    s_axis_tdata  <= 16'h4433; s_axis_tkeep <= 2'b11; s_axis_tlast <= 1'b0;
    do @(posedge clk); while (!s_axis_tready);
    do_reset_and_check("mid_trailer", 5);

    // 8d. Reset while downstream stalls m_axis_tvalid=1
    ready_mode = 1;
    do @(posedge clk); while (m_axis_tready !== 1'b0);
    begin : b_rst_out_stall
      fork
        begin
          send_pkt(8'h01, 10, 10, 1'b0, 8'h00, 0, 1'b0, "rst_while_stalled");
          idle_input(0);
          repeat (latency_cycles + 100) @(posedge clk);
        end
        begin
          stall_w = 0;
          while ((m_axis_tvalid !== 1'b1) && (stall_w < (latency_cycles + 50))) begin
            @(posedge clk);
            stall_w = stall_w + 1;
          end
          if (m_axis_tvalid !== 1'b1) begin
            $display("FAIL [reset: during_output_stall]: m_axis_tvalid never asserted before reset");
            tb_err = tb_err + 1;
          end else begin
            repeat (2) @(posedge clk);
          end
        end
      join_any
      disable fork;
    end
    do_reset_and_check("during_output_stall", 5);

    // Post-reset recovery check (also verifies exact LATENCY after reset)
    send_pkt(8'h01, 5, 7, 1'b0, 8'h00, 0, 1'b1, "post_reset_recovery", 1'b1, 1'b1);
    wait_drain();

    // --- Test 9: Randomized stress regression across 4 traffic profiles ---
    $display("--- Test 9: Randomized stress (%0d packets) ---", rand_pkts);
    for (p = 0; p < rand_pkts; p = p + 1) begin
      case (p % 4)
        0: ready_mode = 0;
        1: ready_mode = 2;
        2: ready_mode = 3;
        default: ready_mode = 4;
      endcase

      roll = $urandom_range(99, 0);
      if (roll < 45) begin
        case ($urandom_range(9, 0))
          0: len = 1;
          1: len = 2;
          2: len = 254;
          3: len = 255;
          default: len = $urandom_range(64, 1);
        endcase
        trl = ($urandom_range(2, 0) == 0) ? 0 : $urandom_range(16, 1);
        send_pkt(8'h01, len, len + trl, 1'b0, 8'h00, 3, 1'b1, $sformatf("rand_valid_%0d", p));
      end else if (roll < 60) begin
        bt = ($urandom_range(3, 0) == 0) ? 0 :
             ($urandom_range(3, 0) == 0) ? 255 : $urandom_range(254, 2);
        send_pkt(bt[7:0], $urandom_range(20, 0), $urandom_range(24, 0), 1'b0, 8'h00, 2, 1'b1,
                 $sformatf("rand_unsupp_%0d", p));
      end else if (roll < 75) begin
        len    = $urandom_range(40, 2);
        actual = ($urandom_range(1, 0) == 0) ? (len - 1) : $urandom_range(len - 1, 1);
        send_pkt(8'h01, len, actual, 1'b0, 8'h00, 2, 1'b1, $sformatf("rand_trunc_%0d", p));
      end else if (roll < 85) begin
        send_pkt(8'h01, $urandom_range(255, 1), 0, 1'b0, 8'h00, 1, 1'b1,
                 $sformatf("rand_hdr_only_%0d", p));
      end else if (roll < 93) begin
        send_pkt(8'h01, 0, $urandom_range(6, 0), 1'b0, 8'h00, 1, 1'b1,
                 $sformatf("rand_zero_len_%0d", p));
      end else begin
        ub = ($urandom_range(1, 0) == 0) ? 1 : $urandom_range(255, 0);
        send_pkt(8'h01, $urandom_range(255, 0), 0, 1'b1, ub[7:0], 0, 1'b1,
                 $sformatf("rand_inc_hdr_%0d", p));
      end

      if ($urandom_range(2, 0) == 0) idle_input($urandom_range(3, 1));
    end
    wait_drain();

    // --- Final Summary ---
    $display("============================================================");
    $display("SIMULATION SUMMARY");
    $display("  Sent packets    : valid=%0d unsupp=%0d inc_hdr=%0d zero_len=%0d hdr_only=%0d trunc=%0d",
             cnt_valid, cnt_unsupp, cnt_inc_hdr, cnt_zero_len, cnt_hdr_only, cnt_trunc);
    $display("  Passed outputs  : valid=%0d invalid_flagged=%0d pending_exp=%0d",
             pass_valid, pass_invalid, exp_q.size());
    $display("  Latency checks  : %0d passed (target=%0d cycles from header)",
             lat_passed, latency_cycles);
    $display("  Errors          : mon=%0d tb=%0d", mon_err, tb_err);
    $display("============================================================");

    if ((mon_err == 0) && (tb_err == 0) && (exp_q.size() == 0)) begin
      $display("TEST PASSED");
      $finish;
    end else begin
      $fatal(1, "TEST FAILED (mon=%0d tb=%0d pending_exp=%0d)",
             mon_err, tb_err, exp_q.size());
    end
  end

endmodule