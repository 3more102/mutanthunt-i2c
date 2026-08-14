//==========================================================================
// i2c_monitor.sv -- passive wire level monitor and protocol checker
//
// Sees nothing but SCL and SDA, exactly like a bus analyser.  It decodes
// the traffic into (byte, ack, direction) events for the scoreboard and
// independently enforces the bus rules:
//
//   P1  START/STOP may only appear on a byte boundary, never inside a byte
//   P2  every byte is 8 data bits followed by exactly one ACK bit
//   P3  after a slave NACK the master must issue STOP or repeated START
//   P4  the bus must be released (both lines high) after a STOP
//   P5  SCL high/low time must match the programmed prescaler
//   P6  START/STOP conditions need their setup time: SCL must already have
//       been high for two full phases before SDA moves
//   P7  no transfer may be left open when a test ends
//==========================================================================
`timescale 1ns/1ps

module i2c_monitor #(
  parameter integer PCLK_PERIOD_NS = 20
) (
  input wire scl,
  input wire sda
);

  import i2c_pkg::*;

  //----------------------------------------------------------------------
  // decode state
  //----------------------------------------------------------------------
  reg        active;        // between START and STOP
  integer    bitcnt;
  reg [7:0]  sr;
  integer    byte_idx;      // 0 = address byte of this (repeated) transfer
  reg        rw;
  reg        last_ack;      // ACK bit of the previous byte (0 = ACK)
  reg        nack_pending;  // a NACK was seen, only STOP/rSTART may follow
  reg        is_addr;       // the byte just completed was an address byte
  reg        pending_bit;   // sampled at the SCL rise
  reg        bit_pending;   // ... and committed at the SCL fall

  integer    n_starts, n_repeated_starts, n_stops, n_bytes;
  integer    n_stretch_seen;

  // Tests that deliberately break a transfer (arbitration loss, disabling
  // the core mid byte) arm this counter so the expected protocol violation
  // is not reported as a failure.
  integer    suppress;

  //----------------------------------------------------------------------
  // timing measurement
  //----------------------------------------------------------------------
  time    t_scl_rise, t_scl_fall;
  time    last_high_ns, last_low_ns;
  reg     timing_en;
  integer exp_phase_ns;     // one bus phase = (prescale+1) * PCLK
  // Both SCL edges are produced by a register clocked on PCLK, so a correct
  // design lands on an exact multiple of PCLK_PERIOD_NS and this check can be
  // exact.  It used to allow one whole PCLK of slack, which is precisely the
  // error a one-stage mistake in the stretch compensation produces - the
  // mutation campaign found that hole (M27).
  integer timing_tol_ns;

  initial begin
    active            = 1'b0;
    bitcnt            = 0;
    sr                = 8'h00;
    byte_idx          = 0;
    rw                = 1'b0;
    last_ack          = 1'b0;
    nack_pending      = 1'b0;
    n_starts          = 0;
    n_repeated_starts = 0;
    n_stops           = 0;
    n_bytes           = 0;
    t_scl_rise        = 0;
    t_scl_fall        = 0;
    last_high_ns      = 0;
    last_low_ns       = 0;
    timing_en         = 1'b0;
    exp_phase_ns      = 0;
    timing_tol_ns     = 0;
    n_stretch_seen    = 0;
    suppress          = 0;
    pending_bit       = 1'b0;
    bit_pending       = 1'b0;
  end

  // report a protocol violation unless the test armed a suppression
  task automatic violation (input string msg);
    begin
      if (suppress > 0) begin
        suppress = suppress - 1;
        tb_top.u_log.debug($sformatf("(expected) %0s", msg));
      end else begin
        tb_top.u_log.error(msg);
      end
    end
  endtask

  // P6: SCL must have been high for two phases before SDA moves, otherwise
  // a slave sampling the line late can miss the condition entirely.
  task automatic check_condition_setup (input string what);
    time setup;
    begin
      if (timing_en && exp_phase_ns != 0 && t_scl_rise != 0) begin
        setup = $time - t_scl_rise;
        if (setup < 2*exp_phase_ns - timing_tol_ns)
          violation($sformatf(
            "P6: %0s setup time %0d ns, expected at least %0d ns",
            what, setup, 2*exp_phase_ns));
      end
    end
  endtask

  // P7: every transfer that was opened must have been closed
  task automatic check_idle;
    begin
      tb_top.u_log.check(active === 1'b0,
        "P7: a transfer was still open when the test ended (missing STOP)");
    end
  endtask

  task automatic expect_disruption (input integer n);
    begin
      suppress = n;
    end
  endtask

  // forget any half decoded byte, used after a deliberately broken transfer
  task automatic reset_decode;
    begin
      active       = 1'b0;
      bitcnt       = 0;
      sr           = 8'h00;
      byte_idx     = 0;
      nack_pending = 1'b0;
      bit_pending  = 1'b0;
      suppress     = 0;
    end
  endtask

  // the test arms the timing check once it knows the prescaler
  task automatic arm_timing (input integer prescale);
    begin
      exp_phase_ns = (prescale + 1) * PCLK_PERIOD_NS;
      timing_en    = 1'b1;
    end
  endtask

  task automatic disarm_timing;
    begin
      timing_en = 1'b0;
    end
  endtask

  //----------------------------------------------------------------------
  // START / STOP
  //----------------------------------------------------------------------
  always @(negedge sda) begin
    if (tb_top.u_log.verbosity > 2)
      $display("[%0t] SDAF scl=%b bitcnt=%0d", $time, scl, bitcnt);
    if (scl === 1'b1) begin
      if (bitcnt != 0)
        violation($sformatf("P1: START condition inside a byte (bit %0d)", bitcnt));
      check_condition_setup("START");
      if (active) begin
        n_repeated_starts = n_repeated_starts + 1;
        tb_top.u_cov.sample_bus_event(1);   // repeated START
      end else begin
        tb_top.u_cov.sample_bus_event(0);   // START
      end
      n_starts     = n_starts + 1;
      active       = 1'b1;
      bitcnt       = 0;
      sr           = 8'h00;
      byte_idx     = 0;
      nack_pending = 1'b0;
      bit_pending  = 1'b0;
    end
  end

  always @(posedge sda) begin
    if (tb_top.u_log.verbosity > 2)
      $display("[%0t] SDAR scl=%b bitcnt=%0d", $time, scl, bitcnt);
    if (scl === 1'b1) begin
      if (bitcnt != 0)
        violation($sformatf("P1: STOP condition inside a byte (bit %0d)", bitcnt));
      check_condition_setup("STOP");
      n_stops      = n_stops + 1;
      active       = 1'b0;
      bitcnt       = 0;
      byte_idx     = 0;
      nack_pending = 1'b0;
      bit_pending  = 1'b0;
      tb_top.u_cov.sample_bus_event(2);     // STOP
      -> stop_ev;
    end
  end

  // P4: a short moment after a STOP both lines must be released
  event stop_ev;
  always @(stop_ev) begin
    #(PCLK_PERIOD_NS * 4);
    if (active === 1'b0 && (scl !== 1'b1 || sda !== 1'b1))
      tb_top.u_log.error("P4: bus not released after STOP");
  end

  //----------------------------------------------------------------------
  // bit sampling and byte assembly
  //----------------------------------------------------------------------
  always @(posedge scl) begin
    t_scl_rise = $time;
    if (t_scl_fall != 0) last_low_ns = t_scl_rise - t_scl_fall;
    // a low period well past nominal means a slave stretched the clock
    if (exp_phase_ns != 0 && active && bitcnt >= 1 && t_scl_fall != 0 &&
        last_low_ns > 3*exp_phase_ns + timing_tol_ns)
      n_stretch_seen = n_stretch_seen + 1;

    // tLOW is three bus phases (two clock phases plus the idle phase the
    // bit engine spends taking the next command).  The START and STOP
    // sequences have their own shape, and the gap between two bytes is
    // software paced, so only periods inside a byte are checked.
    if (timing_en && active && bitcnt >= 1 && t_scl_fall != 0) begin
      if ((last_low_ns > 3*exp_phase_ns + timing_tol_ns) ||
          (last_low_ns < 3*exp_phase_ns - timing_tol_ns))
        tb_top.u_log.error($sformatf(
          "P5: SCL low time %0d ns, expected %0d ns (byte %0d bit %0d)",
          last_low_ns, 3*exp_phase_ns, byte_idx, bitcnt));
    end

    // A bit is sampled while SCL is high but only committed when SCL falls:
    // the SCL pulse inside a START or STOP sequence never becomes a bit.
    if (tb_top.u_log.verbosity > 2)
      $display("[%0t] SCLR active=%b bitcnt=%0d sda=%b", $time, active, bitcnt, sda);
    if (active) begin
      pending_bit = sda;
      bit_pending = 1'b1;
    end
  end

  //----------------------------------------------------------------------
  // commit the sampled bit on the falling edge
  //----------------------------------------------------------------------
  task automatic commit_bit;
    begin
      bit_pending = 1'b0;
      if (bitcnt < 8) begin
        sr     = {sr[6:0], pending_bit};
        bitcnt = bitcnt + 1;
        // P3: a data bit clocked while a NACK is outstanding
        if (nack_pending && bitcnt == 1)
          violation("P3: transfer continued after the slave NACKed");
      end else begin
        // 9th bit: acknowledge
        is_addr  = (byte_idx == 0);
        last_ack = pending_bit;
        bitcnt   = 0;
        n_bytes  = n_bytes + 1;
        tb_top.u_log.debug($sformatf("MON byte[%0d] = 0x%02h ack=%0d",
                                     byte_idx, sr, last_ack));
        if (is_addr) begin
          rw = sr[0];
          tb_top.u_sb.push_obs({24'h0, sr}, last_ack, DIR_ADDR);
          tb_top.u_cov.sample_byte(DIR_ADDR, sr, last_ack);
        end else if (rw == I2C_READ) begin
          tb_top.u_sb.push_obs({24'h0, sr}, last_ack, DIR_RD);
          tb_top.u_cov.sample_byte(DIR_RD, sr, last_ack);
        end else begin
          tb_top.u_sb.push_obs({24'h0, sr}, last_ack, DIR_WR);
          tb_top.u_cov.sample_byte(DIR_WR, sr, last_ack);
        end
        // P3: a NACK from the slave (address byte or a byte we wrote)
        // must be followed by STOP or a repeated START
        if (last_ack === 1'b1 && (is_addr || rw == I2C_WRITE))
          nack_pending = 1'b1;
        byte_idx = byte_idx + 1;
        sr       = 8'h00;
      end
    end
  endtask

  always @(negedge scl) begin
    t_scl_fall = $time;
    if (t_scl_rise != 0) last_high_ns = t_scl_fall - t_scl_rise;
    // tHIGH is two bus phases (checked before the bit counter moves on)
    if (timing_en && active && bitcnt >= 1 && t_scl_rise != 0) begin
      if ((last_high_ns > 2*exp_phase_ns + timing_tol_ns) ||
          (last_high_ns < 2*exp_phase_ns - timing_tol_ns))
        tb_top.u_log.error($sformatf(
          "P5: SCL high time %0d ns, expected %0d ns",
          last_high_ns, 2*exp_phase_ns));
    end
    if (tb_top.u_log.verbosity > 2)
      $display("[%0t] SCLF active=%b bitcnt=%0d pend=%b sda=%b",
               $time, active, bitcnt, bit_pending, sda);
    if (active && bit_pending) commit_bit();
  end

  //----------------------------------------------------------------------
  // P2 is structural: a byte only completes after 8 data bits + 1 ACK.
  // If a transfer ends with a partial byte P1 fires, so an extra check
  // here would be redundant.
  //----------------------------------------------------------------------

  task automatic report;
    begin
      $display("[MON ] starts=%0d (repeated=%0d) stops=%0d bytes=%0d",
               n_starts, n_repeated_starts, n_stops, n_bytes);
    end
  endtask

endmodule
