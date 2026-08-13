//==========================================================================
// i2c_scoreboard.sv -- three way cross check
//
//   intent (driver)  vs  wire (monitor)  vs  DUT registers
//
// For every byte the driver says "I asked the DUT to send 0xA5 and STATUS
// reported ACK"; the monitor says "0xA5 went past me and the ninth bit was
// low".  Any disagreement between what software asked for, what appeared on
// the bus, and what the DUT reported back is a bug in one of the three.
//
// The slave model's memory is audited separately at the end of a test.
//==========================================================================
`timescale 1ns/1ps

module i2c_scoreboard;

  import i2c_pkg::*;

  integer q_exp_data[$], q_exp_ack[$], q_exp_dir[$];
  integer q_obs_data[$], q_obs_ack[$], q_obs_dir[$];

  integer n_matched, n_mismatch;

  initial begin
    n_matched  = 0;
    n_mismatch = 0;
  end

  function automatic string dir_name (input integer d);
    begin
      case (d)
        DIR_ADDR: dir_name = "ADDR";
        DIR_WR  : dir_name = "WR";
        DIR_RD  : dir_name = "RD";
        default : dir_name = "??";
      endcase
    end
  endfunction

  //----------------------------------------------------------------------
  // producers
  //----------------------------------------------------------------------
  task automatic push_exp (input [31:0] data, input ack, input integer dir);
    begin
      q_exp_data.push_back(data & 32'hFF);
      q_exp_ack.push_back(ack === 1'b1 ? 1 : 0);
      q_exp_dir.push_back(dir);
      try_match();
    end
  endtask

  task automatic push_obs (input [31:0] data, input ack, input integer dir);
    begin
      q_obs_data.push_back(data & 32'hFF);
      q_obs_ack.push_back(ack === 1'b1 ? 1 : 0);
      q_obs_dir.push_back(dir);
      try_match();
    end
  endtask

  //----------------------------------------------------------------------
  // comparison
  //----------------------------------------------------------------------
  task automatic try_match;
    integer ed, ea, edir, od, oa, odir;
    begin
      while (q_exp_data.size() > 0 && q_obs_data.size() > 0) begin
        ed   = q_exp_data.pop_front();
        ea   = q_exp_ack.pop_front();
        edir = q_exp_dir.pop_front();
        od   = q_obs_data.pop_front();
        oa   = q_obs_ack.pop_front();
        odir = q_obs_dir.pop_front();

        tb_log_check((ed == od),
          $sformatf("SB data mismatch (%0s): driver 0x%02h, wire 0x%02h",
                    dir_name(edir), ed, od));
        tb_log_check((ea == oa),
          $sformatf("SB ack mismatch (%0s byte 0x%02h): DUT reported %0d, wire %0d",
                    dir_name(edir), od, ea, oa));
        tb_log_check((edir == odir),
          $sformatf("SB direction mismatch: driver %0s, wire %0s",
                    dir_name(edir), dir_name(odir)));

        if (ed == od && ea == oa && edir == odir) n_matched = n_matched + 1;
        else                                      n_mismatch = n_mismatch + 1;
      end
    end
  endtask

  task automatic tb_log_check (input cond, input string msg);
    begin
      tb_top.u_log.check(cond, msg);
    end
  endtask

  //----------------------------------------------------------------------
  // end of test audits
  //----------------------------------------------------------------------
  task automatic check_drained;
    begin
      tb_top.u_log.check(q_exp_data.size() == 0,
        $sformatf("SB: %0d byte(s) the driver expected never reached the bus",
                  q_exp_data.size()));
      tb_top.u_log.check(q_obs_data.size() == 0,
        $sformatf("SB: %0d byte(s) appeared on the bus that the driver never sent",
                  q_obs_data.size()));
    end
  endtask

  // the driver's queues are meaningless after an aborted transfer
  task automatic flush;
    integer junk;
    begin
      while (q_exp_data.size() > 0) begin
        junk = q_exp_data.pop_front();
        junk = q_exp_ack.pop_front();
        junk = q_exp_dir.pop_front();
      end
      while (q_obs_data.size() > 0) begin
        junk = q_obs_data.pop_front();
        junk = q_obs_ack.pop_front();
        junk = q_obs_dir.pop_front();
      end
    end
  endtask

  // a byte the master read must equal what the reference model holds
  task automatic check_read_vs_mem (input [7:0] a, input [7:0] got);
    begin
      tb_top.u_log.check_eq({24'h0, got}, {24'h0, tb_top.u_slave.mem[a]},
        $sformatf("read data vs slave memory[0x%02h]", a));
    end
  endtask

  // audit the reference model's memory
  task automatic check_mem (input [7:0] a, input [7:0] exp);
    begin
      tb_top.u_log.check_eq({24'h0, tb_top.u_slave.mem[a]}, {24'h0, exp},
        $sformatf("slave memory[0x%02h]", a));
    end
  endtask

  task automatic report;
    begin
      $display("[SB  ] matched=%0d mismatched=%0d", n_matched, n_mismatch);
    end
  endtask

endmodule
