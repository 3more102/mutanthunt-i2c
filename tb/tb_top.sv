//==========================================================================
// tb_top.sv -- environment top level
//
//   u_apb  : APB requester BFM        u_mon   : wire level monitor/checker
//   u_api  : register level driver    u_sb    : scoreboard
//   u_slave: reference model (EEPROM) u_cov   : functional coverage
//   u_oth  : second master            u_log   : verdict bookkeeping
//
// Plusargs:  +TEST=<name>  +SEED=<n>  +WAVES  +VERB=<0|1|2>
//==========================================================================
`timescale 1ns/1ps

module tb_top;

  import i2c_pkg::*;

  localparam integer PCLK_PERIOD = 20;              // 50 MHz
  localparam integer WATCHDOG_NS = 20_000_000;      // 20 ms
  localparam [6:0]   SLAVE_ADDR  = 7'h50;

  //----------------------------------------------------------------------
  // clock and reset
  //----------------------------------------------------------------------
  reg pclk, presetn;

  initial begin
    pclk = 1'b0;
    forever #(PCLK_PERIOD/2) pclk = ~pclk;
  end

  initial begin
    presetn = 1'b0;
    repeat (5) @(posedge pclk);
    presetn <= 1'b1;
  end

  //----------------------------------------------------------------------
  // APB
  //----------------------------------------------------------------------
  wire        psel, penable, pwrite;
  wire [7:0]  paddr;
  wire [31:0] pwdata, prdata;
  wire        pready, pslverr;

  //----------------------------------------------------------------------
  // open drain bus: wired AND of every driver's output enable
  //----------------------------------------------------------------------
  wire dut_scl_oen, dut_sda_oen, dut_scl_o, dut_sda_o;
  wire slv_scl_oen, slv_sda_oen;
  wire oth_scl_oen, oth_sda_oen;

  wire scl = dut_scl_oen & slv_scl_oen & oth_scl_oen;
  wire sda = dut_sda_oen & slv_sda_oen & oth_sda_oen;

  wire irq;

  //----------------------------------------------------------------------
  // DUT
  //----------------------------------------------------------------------
  i2c_master u_dut (
    .pclk    (pclk),
    .presetn (presetn),
    .psel    (psel),
    .penable (penable),
    .pwrite  (pwrite),
    .paddr   (paddr),
    .pwdata  (pwdata),
    .prdata  (prdata),
    .pready  (pready),
    .pslverr (pslverr),
    .scl_i   (scl),
    .scl_o   (dut_scl_o),
    .scl_oen (dut_scl_oen),
    .sda_i   (sda),
    .sda_o   (dut_sda_o),
    .sda_oen (dut_sda_oen),
    .irq     (irq)
  );

  //----------------------------------------------------------------------
  // environment
  //----------------------------------------------------------------------
  apb_master_bfm u_apb (
    .clk     (pclk),
    .rst_n   (presetn),
    .psel    (psel),
    .penable (penable),
    .pwrite  (pwrite),
    .paddr   (paddr),
    .pwdata  (pwdata),
    .prdata  (prdata),
    .pready  (pready),
    .pslverr (pslverr)
  );

  i2c_slave_model #(.I2C_ADDR(SLAVE_ADDR)) u_slave (
    .scl     (scl),
    .sda     (sda),
    .scl_oen (slv_scl_oen),
    .sda_oen (slv_sda_oen)
  );

  i2c_other_master u_oth (
    .scl     (scl),
    .sda     (sda),
    .scl_oen (oth_scl_oen),
    .sda_oen (oth_sda_oen)
  );

  i2c_monitor #(.PCLK_PERIOD_NS(PCLK_PERIOD)) u_mon (
    .scl (scl),
    .sda (sda)
  );

  tb_log         u_log ();
  i2c_coverage   u_cov ();
  i2c_scoreboard u_sb  ();
  i2c_reg_api    u_api ();

  //----------------------------------------------------------------------
  // open drain sanity: the DUT must only ever pull low
  //----------------------------------------------------------------------
  always @(dut_scl_o or dut_sda_o) begin
    if (dut_scl_o !== 1'b0 || dut_sda_o !== 1'b0)
      u_log.error("DUT drove a hard 1 onto an open drain pin");
  end

  //----------------------------------------------------------------------
  // interrupt observation
  //----------------------------------------------------------------------
  always @(posedge irq) u_cov.sample_irq();

  //----------------------------------------------------------------------
  // white box tracing, only at +VERB=2
  //----------------------------------------------------------------------
  always @(u_dut.u_byte_ctrl.state or u_dut.u_byte_ctrl.core_cmd)
    u_log.debug($sformatf(
      "BYTE state=%0d core_cmd=%b dcnt=%0d sta=%b sto=%b rd=%b wr=%b",
      u_dut.u_byte_ctrl.state, u_dut.u_byte_ctrl.core_cmd,
      u_dut.u_byte_ctrl.dcnt, u_dut.u_byte_ctrl.start,
      u_dut.u_byte_ctrl.stop, u_dut.u_byte_ctrl.read,
      u_dut.u_byte_ctrl.write));

  always @(posedge u_dut.u_byte_ctrl.u_bit_ctrl.al)
    u_log.debug($sformatf(
      "DUT arbitration lost: bit_state=%0d sda_chk=%b sda_oen=%b sda_s=%b scl_s=%b sda_d=%b",
      u_dut.u_byte_ctrl.u_bit_ctrl.state,
      u_dut.u_byte_ctrl.u_bit_ctrl.sda_chk,
      u_dut.u_byte_ctrl.u_bit_ctrl.sda_oen,
      u_dut.u_byte_ctrl.u_bit_ctrl.sda_s,
      u_dut.u_byte_ctrl.u_bit_ctrl.scl_s,
      u_dut.u_byte_ctrl.u_bit_ctrl.sda_d));

  //----------------------------------------------------------------------
  // test control
  //----------------------------------------------------------------------
  string  test_name;
  string  results_dir;
  integer seed;
  integer verb;
  integer wave_en;

  `include "i2c_tests.svh"

  initial begin
    if (!$value$plusargs("TEST=%s", test_name))      test_name   = "smoke";
    if (!$value$plusargs("RESULTS=%s", results_dir)) results_dir = "results";
    if (!$value$plusargs("SEED=%d", seed))           seed = 1;
    if (!$value$plusargs("VERB=%d", verb))           verb = 1;
    wave_en = $test$plusargs("WAVES");

    u_log.test_name = test_name;
    u_log.verbosity = verb;

    if (wave_en) begin
      $dumpfile({results_dir, "/", test_name, ".vcd"});
      $dumpvars(0, tb_top);
    end

    $display("========================================================");
    $display("  test %0s (seed %0d)", test_name, seed);
    $display("========================================================");

    @(posedge presetn);
    repeat (2) @(posedge pclk);

    run_test();

    // let the bus settle, then audit
    repeat (20) @(posedge pclk);
    u_sb.check_drained();
    u_mon.check_idle();
    u_mon.report();
    u_sb.report();
    u_cov.report();
    u_cov.dump({results_dir, "/", test_name, ".cov"});
    u_log.report_and_finish();
  end

  //----------------------------------------------------------------------
  // watchdog: a hung DUT must fail, not hang the regression
  //----------------------------------------------------------------------
  initial begin
    #(WATCHDOG_NS);
    u_log.error("WATCHDOG: simulation did not finish in time");
    u_cov.dump({results_dir, "/", test_name, ".cov"});
    u_log.report_and_finish();
  end

endmodule
