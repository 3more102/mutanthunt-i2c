//==========================================================================
// i2c_pkg.sv -- shared definitions for the I2C master (RTL + testbench)
//
// Kept in the common SystemVerilog subset understood by Icarus Verilog 12,
// Vivado XSim and Questa: no assignment patterns, no string-keyed arrays.
//==========================================================================
`ifndef I2C_PKG_SV
`define I2C_PKG_SV
`timescale 1ns/1ps

package i2c_pkg;

  //------------------------------------------------------------------
  // APB register map (byte addresses)
  //------------------------------------------------------------------
  localparam logic [7:0] ADDR_CTRL     = 8'h00; // RW  control
  localparam logic [7:0] ADDR_PRESCALE = 8'h04; // RW  SCL divider
  localparam logic [7:0] ADDR_TXR      = 8'h08; // RW  transmit byte
  localparam logic [7:0] ADDR_RXR      = 8'h0C; // RO  receive byte
  localparam logic [7:0] ADDR_CMD      = 8'h10; // WO  command (self clearing)
  localparam logic [7:0] ADDR_STATUS   = 8'h14; // RO  status

  //------------------------------------------------------------------
  // CTRL bits
  //------------------------------------------------------------------
  localparam int CTRL_EN  = 7;  // core enable
  localparam int CTRL_IEN = 6;  // interrupt enable

  //------------------------------------------------------------------
  // CMD bits
  //------------------------------------------------------------------
  localparam int CMD_STA  = 7;  // generate (repeated) START
  localparam int CMD_STO  = 6;  // generate STOP
  localparam int CMD_RD   = 5;  // read a byte from the slave
  localparam int CMD_WR   = 4;  // write a byte to the slave
  localparam int CMD_ACK  = 3;  // ACK level sent after a read: 0=ACK, 1=NACK
  localparam int CMD_IACK = 0;  // interrupt acknowledge (clears IF)

  //------------------------------------------------------------------
  // STATUS bits
  //------------------------------------------------------------------
  localparam int ST_RXACK = 7;  // ACK received from slave: 0=ACK, 1=NACK
  localparam int ST_BUSY  = 6;  // bus busy (START seen .. STOP seen)
  localparam int ST_AL    = 5;  // arbitration lost (sticky)
  localparam int ST_TIP   = 1;  // transfer in progress
  localparam int ST_IF    = 0;  // interrupt flag

  //------------------------------------------------------------------
  // Bit-engine commands (i2c_byte_ctrl -> i2c_bit_ctrl)
  //------------------------------------------------------------------
  localparam logic [3:0] BIT_CMD_NOP   = 4'b0000;
  localparam logic [3:0] BIT_CMD_START = 4'b0001;
  localparam logic [3:0] BIT_CMD_STOP  = 4'b0010;
  localparam logic [3:0] BIT_CMD_WRITE = 4'b0100;
  localparam logic [3:0] BIT_CMD_READ  = 4'b1000;

  //------------------------------------------------------------------
  // Transfer direction encoded in the address byte
  //------------------------------------------------------------------
  localparam logic I2C_WRITE = 1'b0;
  localparam logic I2C_READ  = 1'b1;

  //------------------------------------------------------------------
  // Minimum legal PRESCALE.  One bus phase lasts (PRESCALE+1) PCLK
  // cycles and the input synchroniser costs 3 PCLK, so phases shorter
  // than 4 cycles would sample the bus outside the intended window.
  //------------------------------------------------------------------
  localparam int MIN_PRESCALE = 4;

  //------------------------------------------------------------------
  // Byte roles on the wire, shared by the monitor, the driver and the
  // scoreboard so all three agree on how a transfer is decomposed.
  //------------------------------------------------------------------
  localparam int DIR_ADDR = 0;  // address byte, master driven
  localparam int DIR_WR   = 1;  // data byte, master driven
  localparam int DIR_RD   = 2;  // data byte, slave driven

endpackage

`endif
