//==========================================================================
// i2c_sva.sv -- white box SystemVerilog assertions, bound into the RTL
//
// The monitor in tb/ checks the DUT from the outside, on the wire.  These
// bind into the design and check the internal contracts the wire cannot
// see: APB phasing, CSR side effects, and the bit engine's own rules.
//
// Concurrent assertions are not supported by Icarus Verilog, so this file
// is compiled only for XSim/Questa (see scripts/run_xsim.ps1).  The Icarus
// tier stays complete without it.
//==========================================================================
`timescale 1ns/1ps

//--------------------------------------------------------------------------
// checker for the CSR block
//--------------------------------------------------------------------------
module i2c_csr_sva (
  input logic        pclk,
  input logic        presetn,
  input logic        psel,
  input logic        penable,
  input logic        pwrite,
  input logic        pready,
  input logic [7:0]  paddr,
  input logic        irq,
  input logic        ctrl_ien,
  input logic        tip,
  input logic        done,
  input logic        al_pulse,
  input logic        st_if,
  input logic        st_al,
  input logic        cmd_write,
  input logic        cmd_sta,
  input logic        cmd_sto,
  input logic        cmd_rd,
  input logic        cmd_wr
);

  // XSim supports neither default clocking nor default disable iff,
  // so every property spells out its own clock and reset.

  // ---- APB4 phasing ----------------------------------------------------
  // a setup phase is always followed by an access phase
  a_apb_setup_to_access:
    assert property (@(posedge pclk) disable iff (!presetn)
      psel && !penable |=> penable)
      else $error("APB: PENABLE did not follow the setup phase");

  // address and direction are stable across the two phases of a transfer
  a_apb_addr_stable:
    assert property (@(posedge pclk) disable iff (!presetn)
      psel && !penable |=> $stable(paddr) && $stable(pwrite))
      else $error("APB: PADDR/PWRITE moved during a transfer");

  // this slave never inserts wait states
  a_apb_pready:
    assert property (@(posedge pclk) disable iff (!presetn)
      psel |-> pready)
      else $error("APB: PREADY deasserted");

  // ---- CSR side effects ------------------------------------------------
  // a CMD write is only ever accepted when the core is idle
  a_cmd_write_needs_idle:
    assert property (@(posedge pclk) disable iff (!presetn)
      cmd_write |-> !tip)
      else $error("CSR: CMD accepted while a transfer was in progress");

  // TIP is exactly "some command is pending"
  a_tip_definition:
    assert property (@(posedge pclk) disable iff (!presetn)
      tip == (cmd_sta | cmd_sto | cmd_rd | cmd_wr))
      else $error("CSR: TIP does not track the pending command bits");

  // finishing a command, or losing arbitration, always raises the flag
  a_if_set_on_done:
    assert property (@(posedge pclk) disable iff (!presetn)
      done || al_pulse |=> st_if)
      else $error("CSR: STATUS.IF was not set when the command retired");

  // arbitration loss is latched, never lost
  a_al_latched:
    assert property (@(posedge pclk) disable iff (!presetn)
      al_pulse |=> st_al)
      else $error("CSR: STATUS.AL was not latched");

  // the pin is exactly the flag masked by the enable
  a_irq_definition:
    assert property (@(posedge pclk) disable iff (!presetn)
      irq == (st_if && ctrl_ien))
      else $error("CSR: IRQ does not equal IF & IEN");

  // a retiring command must clear the request bits
  a_cmd_cleared_on_done:
    assert property (@(posedge pclk) disable iff (!presetn)
      done |=> !cmd_sta && !cmd_sto && !cmd_rd && !cmd_wr)
      else $error("CSR: command bits survived completion");

endmodule


//--------------------------------------------------------------------------
// checker for the bit engine
//--------------------------------------------------------------------------
module i2c_bit_sva (
  input logic        clk,
  input logic        rst_n,
  input logic [4:0]  state,
  input logic        scl_o,
  input logic        sda_o,
  input logic        scl_oen,
  input logic        sda_oen,
  input logic        cmd_ack,
  input logic        al,
  input logic        slave_wait,
  input logic        clk_en,
  input logic        ena
);

  localparam [4:0] ST_IDLE    = 5'd0;
  localparam [4:0] ST_START_E = 5'd5;
  localparam [4:0] ST_WR_C    = 5'd8;
  localparam [4:0] ST_WR_D    = 5'd9;
  localparam [4:0] ST_RD_C    = 5'd12;
  localparam [4:0] ST_RD_D    = 5'd13;
  localparam [4:0] ST_STOP_D  = 5'd17;


  // open drain: the pad data is hard wired low, the enable does the work
  a_open_drain:
    assert property (@(posedge clk) disable iff (!rst_n)
      scl_o == 1'b0 && sda_o == 1'b0)
      else $error("BIT: drove a hard one onto an open drain pin");

  // SDA may not move in the middle of an SCL high period.  ST_WR_C and
  // ST_RD_C are the second half of the high phase, so the value must be
  // the same as it was in the first half.
  a_sda_stable_when_scl_high:
    assert property (@(posedge clk) disable iff (!rst_n)
      (state == ST_WR_C || state == ST_RD_C) |-> $stable(sda_oen))
      else $error("BIT: SDA moved while SCL was high");

  // the FSM only ever visits defined states
  a_state_legal:
    assert property (@(posedge clk) disable iff (!rst_n)
      state <= ST_STOP_D)
      else $error("BIT: illegal state");

  // an acknowledge can only come from a command that was running
  a_ack_needs_command:
    assert property (@(posedge clk) disable iff (!rst_n)
      cmd_ack |-> $past(state) != ST_IDLE)
      else $error("BIT: cmd_ack pulsed without a command in flight");

  // ...and only out of the last phase of one.
  //
  // Acknowledging one phase early lets the byte engine issue the next
  // command before the current bit has finished, which pulls everything
  // after it a whole phase earlier.  The wire level monitor cannot catch
  // that: the place it shows up is a byte boundary, and there the gap is
  // normally paced by software polling STATUS, so no fixed duration can be
  // required of it.  This is the white box counterpart to that blind spot -
  // the timing contract stated where it is actually decided.  Mutant M31
  // lives in exactly this gap.
  a_ack_only_on_last_phase:
    assert property (@(posedge clk) disable iff (!rst_n)
      cmd_ack |-> ($past(state) == ST_START_E) || ($past(state) == ST_WR_D) ||
                  ($past(state) == ST_RD_D)    || ($past(state) == ST_STOP_D))
      else $error("BIT: cmd_ack pulsed before the command's last phase");

  // a stretching slave freezes the engine
  a_stretch_freezes_engine:
    assert property (@(posedge clk) disable iff (!rst_n)
      slave_wait |-> !clk_en)
      else $error("BIT: phase clock ticked while the slave stretched SCL");

  // losing arbitration, or being disabled, releases both lines
  a_al_releases_bus:
    assert property (@(posedge clk) disable iff (!rst_n)
      al |=> scl_oen && sda_oen)
      else $error("BIT: still driving the bus after arbitration was lost");

  a_disabled_releases_bus:
    assert property (@(posedge clk) disable iff (!rst_n)
      !ena |=> scl_oen && sda_oen)
      else $error("BIT: still driving the bus while disabled");

endmodule


//--------------------------------------------------------------------------
// bindings: no RTL edit needed, the checkers reach the internal signals
//--------------------------------------------------------------------------
bind i2c_master i2c_csr_sva u_csr_sva (
  .pclk      (pclk),
  .presetn   (presetn),
  .psel      (psel),
  .penable   (penable),
  .pwrite    (pwrite),
  .pready    (pready),
  .paddr     (paddr),
  .irq       (irq),
  .ctrl_ien  (ctrl_ien),
  .tip       (tip),
  .done      (done),
  .al_pulse  (al_pulse),
  .st_if     (st_if),
  .st_al     (st_al),
  .cmd_write (cmd_write),
  .cmd_sta   (cmd_sta),
  .cmd_sto   (cmd_sto),
  .cmd_rd    (cmd_rd),
  .cmd_wr    (cmd_wr)
);

bind i2c_bit_ctrl i2c_bit_sva u_bit_sva (
  .clk        (clk),
  .rst_n      (rst_n),
  .state      (state),
  .scl_o      (scl_o),
  .sda_o      (sda_o),
  .scl_oen    (scl_oen),
  .sda_oen    (sda_oen),
  .cmd_ack    (cmd_ack),
  .al         (al),
  .slave_wait (slave_wait),
  .clk_en     (clk_en),
  .ena        (ena)
);
