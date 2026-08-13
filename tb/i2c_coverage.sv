//==========================================================================
// i2c_coverage.sv -- functional coverage model
//
// Written as explicit bins rather than SystemVerilog covergroups so the
// numbers are reproducible on Icarus Verilog, i.e. on any machine and in
// CI.  The XSim tier in uvm_lite/ mirrors the same bins with real
// covergroups for tools that support them.
//
// Coverage is reported as "bins hit / bins defined" and written to
// results/<test>.cov so the regression script can merge runs.
//==========================================================================
`timescale 1ns/1ps

module i2c_coverage;

  import i2c_pkg::*;

  localparam integer NBINS = 31;

  integer cov_bins [0:NBINS-1];
  integer i;

  initial begin
    for (i = 0; i < NBINS; i = i + 1) cov_bins[i] = 0;
  end

`ifdef SV_COVERGROUPS
  //----------------------------------------------------------------------
  // The same sampling points also feed real covergroups when the simulator
  // supports them (XSim, Questa).  Enabled with -d SV_COVERGROUPS.
  //----------------------------------------------------------------------
  bit [7:0]  cg_data;
  bit        cg_ack;
  int        cg_dir;
  bit [15:0] cg_pre;
  bit        cg_sta, cg_sto, cg_rd, cg_wr, cg_ackbit;

  covergroup cg_byte;
    cp_dir : coverpoint cg_dir {
      bins address = {0};
      bins wr_data = {1};
      bins rd_data = {2};
    }
    cp_ack : coverpoint cg_ack {
      bins acked  = {0};
      bins nacked = {1};
    }
    cp_data : coverpoint cg_data {
      bins zero   = {8'h00};
      bins ones   = {8'hFF};
      bins others = {[8'h01:8'hFE]};
    }
    x_dir_ack : cross cp_dir, cp_ack;
  endgroup

  covergroup cg_config;
    cp_prescale : coverpoint cg_pre {
      bins fastest = {[0:4]};
      bins mid     = {[5:31]};
      bins slow    = {[32:65535]};
    }
  endgroup

  covergroup cg_command;
    cp_sta : coverpoint cg_sta;
    cp_sto : coverpoint cg_sto;
    cp_rd  : coverpoint cg_rd;
    cp_wr  : coverpoint cg_wr;
    cp_ackbit : coverpoint cg_ackbit;
    x_cmd : cross cp_sta, cp_sto, cp_rd, cp_wr {
      // read and write are never requested together
      ignore_bins rd_and_wr = binsof(cp_rd) intersect {1} &&
                              binsof(cp_wr) intersect {1};
    }
  endgroup

  cg_byte    cgb = new();
  cg_config  cgc = new();
  cg_command cgm = new();
`endif

  function automatic string bin_name (input integer b);
    begin
      case (b)
         0: bin_name = "dir_write";
         1: bin_name = "dir_read";
         2: bin_name = "addr_acked";
         3: bin_name = "addr_nacked";
         4: bin_name = "data_acked";
         5: bin_name = "data_nacked_by_slave";
         6: bin_name = "read_acked_by_master";
         7: bin_name = "read_nacked_by_master";
         8: bin_name = "burst_len_1";
         9: bin_name = "burst_len_2";
        10: bin_name = "burst_len_3plus";
        11: bin_name = "repeated_start";
        12: bin_name = "cmd_stop_only";
        13: bin_name = "clock_stretching";
        14: bin_name = "arbitration_lost";
        15: bin_name = "prescale_min";
        16: bin_name = "prescale_mid";
        17: bin_name = "prescale_high";
        18: bin_name = "cmd_start_write";
        19: bin_name = "cmd_write_only";
        20: bin_name = "cmd_read_ack";
        21: bin_name = "cmd_read_nack_stop";
        22: bin_name = "disable_mid_transfer";
        23: bin_name = "apb_slverr";
        24: bin_name = "apb_write_to_ro";
        25: bin_name = "irq_asserted";
        26: bin_name = "status_busy_seen";
        27: bin_name = "status_tip_seen";
        28: bin_name = "byte_value_00";
        29: bin_name = "byte_value_ff";
        30: bin_name = "byte_value_other";
        default: bin_name = "??";
      endcase
    end
  endfunction

  task automatic hit (input integer b);
    begin
      if (b >= 0 && b < NBINS) cov_bins[b] = cov_bins[b] + 1;
    end
  endtask

  //----------------------------------------------------------------------
  // sampling points
  //----------------------------------------------------------------------
  task automatic sample_prescale (input [15:0] pre);
    begin
      if (pre <= MIN_PRESCALE)   hit(15);
      else if (pre < 16'd32)     hit(16);
      else                       hit(17);
`ifdef SV_COVERGROUPS
      cg_pre = pre;
      cgc.sample();
`endif
    end
  endtask

  task automatic sample_cmd (input sta, input sto, input rd, input wr, input ackbit);
    begin
      if (sta && wr)                    hit(18);
      if (!sta && wr && !sto)           hit(19);
      if (rd && !ackbit)                hit(20);
      if (rd && ackbit && sto)          hit(21);
      if (sto && !rd && !wr && !sta)    hit(12);
`ifdef SV_COVERGROUPS
      cg_sta = sta; cg_sto = sto; cg_rd = rd; cg_wr = wr; cg_ackbit = ackbit;
      cgm.sample();
`endif
    end
  endtask

  task automatic sample_result (input al, input rxack, input timeout);
    begin
      if (al) hit(14);
    end
  endtask

  task automatic sample_byte (input integer dir, input [7:0] data, input ack);
    begin
      case (dir)
        DIR_ADDR: begin
          if (data[0] == I2C_READ) hit(1); else hit(0);
          if (ack === 1'b0) hit(2); else hit(3);
        end
        DIR_WR: begin
          if (ack === 1'b0) hit(4); else hit(5);
        end
        DIR_RD: begin
          if (ack === 1'b0) hit(6); else hit(7);
        end
        default: ;
      endcase
      if      (data == 8'h00) hit(28);
      else if (data == 8'hFF) hit(29);
      else                    hit(30);
`ifdef SV_COVERGROUPS
      cg_dir = dir; cg_data = data; cg_ack = ack;
      cgb.sample();
`endif
    end
  endtask

  // kind: 0 = START, 1 = repeated START, 2 = STOP
  task automatic sample_bus_event (input integer kind);
    begin
      if (kind == 1) hit(11);
    end
  endtask

  task automatic sample_repeated_start;
    begin
      hit(11);
    end
  endtask

  task automatic sample_burst (input integer n);
    begin
      if (n == 1)      hit(8);
      else if (n == 2) hit(9);
      else if (n >= 3) hit(10);
    end
  endtask

  task automatic sample_stretch;      begin hit(13); end endtask
  task automatic sample_disable_mid;  begin hit(22); end endtask
  task automatic sample_slverr;       begin hit(23); end endtask
  task automatic sample_ro_write;     begin hit(24); end endtask
  task automatic sample_irq;          begin hit(25); end endtask

  task automatic sample_status (input [31:0] st);
    begin
      if (st[ST_BUSY]) hit(26);
      if (st[ST_TIP])  hit(27);
    end
  endtask

  //----------------------------------------------------------------------
  // reporting
  //----------------------------------------------------------------------
  function automatic integer n_hit;
    integer k, c;
    begin
      c = 0;
      for (k = 0; k < NBINS; k = k + 1) if (cov_bins[k] > 0) c = c + 1;
      n_hit = c;
    end
  endfunction

  task automatic report;
    integer k;
    begin
      $display("[COV ] functional coverage %0d/%0d bins (%0d%%)",
               n_hit(), NBINS, (n_hit() * 100) / NBINS);
      for (k = 0; k < NBINS; k = k + 1)
        if (cov_bins[k] == 0)
          $display("[COV ]   MISS %0s", bin_name(k));
`ifdef SV_COVERGROUPS
      $display("[COV ] covergroups: byte %0.1f%%  config %0.1f%%  command %0.1f%%",
               cgb.get_inst_coverage(), cgc.get_inst_coverage(),
               cgm.get_inst_coverage());
`endif
    end
  endtask

  // machine readable dump, merged across the regression
  task automatic dump (input string fname);
    integer fd, k;
    begin
      fd = $fopen(fname, "w");
      if (fd == 0) begin
        $display("[COV ] cannot open %0s", fname);
      end else begin
        for (k = 0; k < NBINS; k = k + 1)
          $fwrite(fd, "%0s %0d\n", bin_name(k), cov_bins[k]);
        $fclose(fd);
      end
    end
  endtask

endmodule


