//==========================================================================
// i2c_reg_api.sv -- register level driver ("the firmware") for the DUT
//
// Everything a test does to the DUT goes through here, so the tests read
// like driver code and the CSR access sequence is written down once.
// Every task reports its intent to the scoreboard, which then cross checks
// it against what the monitor decoded off the wire.
//==========================================================================
`timescale 1ns/1ps

module i2c_reg_api;

  import i2c_pkg::*;

  localparam integer POLL_LIMIT = 4000;   // STATUS polls before giving up

  integer n_timeouts;
  initial n_timeouts = 0;

  //----------------------------------------------------------------------
  // basic configuration
  //----------------------------------------------------------------------
  task automatic configure (input [15:0] pre, input ien);
    reg [31:0] ctrl;
    begin
      tb_top.u_apb.write(ADDR_PRESCALE, {16'h0, pre});
      ctrl = 32'h0;
      ctrl[CTRL_EN]  = 1'b1;
      ctrl[CTRL_IEN] = ien;
      tb_top.u_apb.write(ADDR_CTRL, ctrl);
      tb_top.u_cov.sample_prescale(pre);
    end
  endtask

  task automatic set_enable (input en);
    reg [31:0] ctrl;
    begin
      ctrl = 32'h0;
      ctrl[CTRL_EN] = en;
      tb_top.u_apb.write(ADDR_CTRL, ctrl);
    end
  endtask

  task automatic get_status (output reg [31:0] st);
    begin
      tb_top.u_apb.read(ADDR_STATUS, st);
    end
  endtask

  // After a transfer that ended in a STOP the bus must be free again.
  // BUSY is derived from the wire, so this also proves the STOP really
  // happened rather than the core just claiming it finished.
  task automatic check_bus_released;
    reg [31:0] st;
    begin
      tb_top.u_apb.idle_cycles(10);
      tb_top.u_apb.read(ADDR_STATUS, st);
      tb_top.u_log.check(st[ST_BUSY] === 1'b0,
        "STATUS.BUSY must be clear once the transfer ended with a STOP");
    end
  endtask

  //----------------------------------------------------------------------
  // wait for the interrupt flag, then acknowledge it
  //----------------------------------------------------------------------
  task automatic wait_done (output reg timeout);
    reg [31:0] st;
    integer    guard;
    reg        seen;
    begin
      timeout = 1'b0;
      seen    = 1'b0;
      guard   = 0;
      while (!seen && !timeout) begin
        tb_top.u_apb.read(ADDR_STATUS, st);
        if (st[ST_IF]) seen = 1'b1;
        else begin
          guard = guard + 1;
          if (guard > POLL_LIMIT) timeout = 1'b1;
        end
      end
      if (timeout) begin
        n_timeouts = n_timeouts + 1;
        tb_top.u_log.error("i2c_reg_api: timed out waiting for STATUS.IF");
      end
    end
  endtask

  //----------------------------------------------------------------------
  // issue one CMD and wait for it to retire
  //----------------------------------------------------------------------
  task automatic issue (
    input      sta, input sto, input rd, input wr, input ackbit,
    output reg al, output reg [7:0] rxr, output reg rxack, output reg timeout
  );
    reg [31:0] cmdw, st, dat;
    begin
      cmdw            = 32'h0;
      cmdw[CMD_STA]   = sta;
      cmdw[CMD_STO]   = sto;
      cmdw[CMD_RD]    = rd;
      cmdw[CMD_WR]    = wr;
      cmdw[CMD_ACK]   = ackbit;
      tb_top.u_apb.write(ADDR_CMD, cmdw);
      tb_top.u_cov.sample_cmd(sta, sto, rd, wr, ackbit);

      wait_done(timeout);

      tb_top.u_apb.read(ADDR_STATUS, st);
      tb_top.u_cov.sample_status(st);
      al    = st[ST_AL];
      rxack = st[ST_RXACK];
      tb_top.u_apb.read(ADDR_RXR, dat);
      rxr   = dat[7:0];

      // clear the interrupt flag
      cmdw            = 32'h0;
      cmdw[CMD_IACK]  = 1'b1;
      tb_top.u_apb.write(ADDR_CMD, cmdw);

      tb_top.u_cov.sample_result(al, rxack, timeout);
    end
  endtask

  //----------------------------------------------------------------------
  // Issue one CMD and prove TIP brackets it.
  //
  // TIP is the interlock that stops software dropping a second command on
  // top of a live one, so it has to report *every* command type - including
  // START-only and STOP-only, which move no data and are easy to leave out
  // of the term.  `issue` above only ever samples STATUS after the command
  // has retired, so on its own it can never see TIP high.
  //----------------------------------------------------------------------
  task automatic issue_check_tip (
    input sta, input sto, input rd, input wr, input ackbit, input string what
  );
    reg [31:0] cmdw, st;
    reg        timeout;
    begin
      cmdw          = 32'h0;
      cmdw[CMD_STA] = sta;
      cmdw[CMD_STO] = sto;
      cmdw[CMD_RD]  = rd;
      cmdw[CMD_WR]  = wr;
      cmdw[CMD_ACK] = ackbit;
      tb_top.u_apb.write(ADDR_CMD, cmdw);
      tb_top.u_cov.sample_cmd(sta, sto, rd, wr, ackbit);

      tb_top.u_apb.read(ADDR_STATUS, st);
      tb_top.u_log.check(st[ST_TIP] === 1'b1,
        {"STATUS.TIP must be high while a ", what, " command is running"});

      wait_done(timeout);

      tb_top.u_apb.read(ADDR_STATUS, st);
      tb_top.u_log.check(st[ST_TIP] === 1'b0,
        {"STATUS.TIP must be low once the ", what, " command has retired"});

      cmdw           = 32'h0;
      cmdw[CMD_IACK] = 1'b1;
      tb_top.u_apb.write(ADDR_CMD, cmdw);
    end
  endtask

  //----------------------------------------------------------------------
  // one transmitted byte (address byte when sta = 1)
  //----------------------------------------------------------------------
  task automatic tx_byte (
    input [7:0] d, input sta, input sto,
    output reg rxack, output reg al, output reg timeout
  );
    reg [7:0] rxr;
    begin
      tb_top.u_apb.write(ADDR_TXR, {24'h0, d});
      issue(sta, sto, 1'b0, 1'b1, 1'b0, al, rxr, rxack, timeout);
      if (!al && !timeout)
        tb_top.u_sb.push_exp(d, rxack, sta ? DIR_ADDR : DIR_WR);
    end
  endtask

  //----------------------------------------------------------------------
  // one received byte; nack = 1 makes the master NACK it (last byte)
  //----------------------------------------------------------------------
  task automatic rx_byte (
    input nack, input sta, input sto,
    output reg [7:0] d, output reg al, output reg timeout
  );
    reg rxack;
    begin
      issue(sta, sto, 1'b1, 1'b0, nack, al, d, rxack, timeout);
      if (!al && !timeout)
        tb_top.u_sb.push_exp(d, nack, DIR_RD);
    end
  endtask

  //----------------------------------------------------------------------
  // full transfers against the EEPROM style slave model
  //----------------------------------------------------------------------
  task automatic mem_write (
    input [6:0] sa, input [7:0] ptr, input [7:0] data, output reg ok
  );
    reg rxack, al, to;
    begin
      ok = 1'b1;
      tx_byte({sa, I2C_WRITE}, 1'b1, 1'b0, rxack, al, to);
      if (rxack || al || to) ok = 1'b0;
      tx_byte(ptr, 1'b0, 1'b0, rxack, al, to);
      if (rxack || al || to) ok = 1'b0;
      tx_byte(data, 1'b0, 1'b1, rxack, al, to);   // last byte carries STOP
      if (rxack || al || to) ok = 1'b0;
      check_bus_released();
    end
  endtask

  task automatic mem_write_burst (
    input [6:0] sa, input [7:0] ptr, input [7:0] first, input integer n,
    output reg ok
  );
    reg rxack, al, to;
    integer k;
    begin
      ok = 1'b1;
      tx_byte({sa, I2C_WRITE}, 1'b1, 1'b0, rxack, al, to);
      if (rxack || al || to) ok = 1'b0;
      tx_byte(ptr, 1'b0, 1'b0, rxack, al, to);
      if (rxack || al || to) ok = 1'b0;
      for (k = 0; k < n; k = k + 1) begin
        tx_byte(first + k[7:0], 1'b0, (k == n-1), rxack, al, to);
        if (rxack || al || to) ok = 1'b0;
      end
      tb_top.u_cov.sample_burst(n);
      check_bus_released();
    end
  endtask

  // pointer set, repeated START, then n bytes read (last one NACKed)
  task automatic mem_read (
    input [6:0] sa, input [7:0] ptr, input integer n, output reg ok
  );
    reg rxack, al, to;
    reg [7:0] d;
    integer k;
    begin
      ok = 1'b1;
      tx_byte({sa, I2C_WRITE}, 1'b1, 1'b0, rxack, al, to);
      if (rxack || al || to) ok = 1'b0;
      tx_byte(ptr, 1'b0, 1'b0, rxack, al, to);
      if (rxack || al || to) ok = 1'b0;
      // repeated START, then re-address the slave for reading
      tx_byte({sa, I2C_READ}, 1'b1, 1'b0, rxack, al, to);
      if (rxack || al || to) ok = 1'b0;
      tb_top.u_cov.sample_repeated_start();
      for (k = 0; k < n; k = k + 1) begin
        rx_byte((k == n-1), 1'b0, (k == n-1), d, al, to);
        if (al || to) ok = 1'b0;
        else tb_top.u_sb.check_read_vs_mem(ptr + k[7:0], d);
      end
      tb_top.u_cov.sample_burst(n);
      check_bus_released();
    end
  endtask

  // read the byte the slave returns without touching the pointer
  task automatic read_current (
    input [6:0] sa, input nack, output reg [7:0] d, output reg ok
  );
    reg rxack, al, to;
    begin
      ok = 1'b1;
      tx_byte({sa, I2C_READ}, 1'b1, 1'b0, rxack, al, to);
      if (rxack || al || to) ok = 1'b0;
      rx_byte(nack, 1'b0, 1'b1, d, al, to);
      if (al || to) ok = 1'b0;
    end
  endtask

endmodule
