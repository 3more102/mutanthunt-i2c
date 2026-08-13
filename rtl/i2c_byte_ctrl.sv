//==========================================================================
// i2c_byte_ctrl.sv -- byte level I2C engine
//
// Turns one CSR command into a sequence of bit level operations:
//
//   [START] + (8 write bits + 1 ACK-in bit | 8 read bits + 1 ACK-out bit)
//           + [STOP]
//
// A command may also be START-only or STOP-only.  cmd_ack pulses for one
// PCLK when the whole sequence has finished.
//==========================================================================
`timescale 1ns/1ps

module i2c_byte_ctrl (
  input  wire        clk,
  input  wire        rst_n,
  input  wire        ena,
  input  wire [15:0] prescale,

  input  wire        start,      // prepend a (repeated) START
  input  wire        stop,       // append a STOP
  input  wire        read,       // read one byte
  input  wire        write,      // write one byte
  input  wire        ack_in,     // ACK level we send after a read (1 = NACK)
  input  wire [7:0]  din,        // byte to write

  output reg         cmd_ack,    // 1 clk pulse: sequence complete
  output reg         ack_out,    // ACK level received from the slave (1 = NACK)
  output wire        i2c_busy,
  output wire        i2c_al,
  output wire [7:0]  dout,       // byte read

  input  wire        scl_i,
  output wire        scl_o,
  output wire        scl_oen,
  input  wire        sda_i,
  output wire        sda_o,
  output wire        sda_oen
);

  import i2c_pkg::*;

  localparam [2:0] B_IDLE  = 3'd0;
  localparam [2:0] B_START = 3'd1;
  localparam [2:0] B_WRITE = 3'd2;
  localparam [2:0] B_READ  = 3'd3;
  localparam [2:0] B_ACK   = 3'd4;
  localparam [2:0] B_STOP  = 3'd5;

  reg  [2:0] state;
  reg  [2:0] dcnt;          // bits still to shift
  reg  [7:0] sr;            // shift register
  reg        shift;
  reg  [3:0] core_cmd;
  wire       core_ack;
  wire       core_rxd;
  wire       core_txd;

  // a CSR command is pending and the sequencer is free to start it
  wire go = (start | read | write | stop) & ~cmd_ack;

  //----------------------------------------------------------------------
  // Shift register: MSB first in both directions.
  //
  // The load must land on the same clock edge that issues the WRITE
  // command.  With a registered load enable the byte would arrive one
  // cycle late, and if the bit engine's phase tick fell in that gap it
  // would drive the previous byte's MSB and then change SDA on the SCL
  // rising edge - a protocol violation that looks like a spurious START.
  //----------------------------------------------------------------------
  wire ld = ena & ~i2c_al & (state == B_IDLE) & go & (start | write);

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n)      sr <= 8'h00;
    else if (ld)     sr <= din;
    else if (shift)  sr <= {sr[6:0], core_rxd};
  end

  assign dout     = sr;
  // during the ACK phase of a read we drive the ACK level, otherwise the MSB
  assign core_txd = (state == B_ACK) ? ack_in : sr[7];

  //----------------------------------------------------------------------
  // sequencer
  //----------------------------------------------------------------------
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state    <= B_IDLE;
      core_cmd <= BIT_CMD_NOP;
      dcnt     <= 3'd0;
      shift    <= 1'b0;
      cmd_ack  <= 1'b0;
      ack_out  <= 1'b0;
    end else if (!ena || i2c_al) begin
      // core disabled or arbitration lost: abandon the transfer,
      // the CSR block reports it
      state    <= B_IDLE;
      core_cmd <= BIT_CMD_NOP;
      shift    <= 1'b0;
      cmd_ack  <= 1'b0;
    end else begin
      shift   <= 1'b0;
      cmd_ack <= 1'b0;

      case (state)
        B_IDLE: begin
          if (go) begin
            dcnt <= 3'd7;
            if (start) begin
              core_cmd <= BIT_CMD_START;
              state    <= B_START;
            end else if (write) begin
              core_cmd <= BIT_CMD_WRITE;
              state    <= B_WRITE;
            end else if (read) begin
              core_cmd <= BIT_CMD_READ;
              state    <= B_READ;
            end else begin
              core_cmd <= BIT_CMD_STOP;
              state    <= B_STOP;
            end
          end
        end

        B_START: begin
          if (core_ack) begin
            dcnt <= 3'd7;
            if (write) begin
              core_cmd <= BIT_CMD_WRITE;
              state    <= B_WRITE;
            end else if (read) begin
              core_cmd <= BIT_CMD_READ;
              state    <= B_READ;
            end else if (stop) begin
              core_cmd <= BIT_CMD_STOP;
              state    <= B_STOP;
            end else begin
              core_cmd <= BIT_CMD_NOP;
              state    <= B_IDLE;
              cmd_ack  <= 1'b1;          // START-only command
            end
          end
        end

        B_WRITE: begin
          if (core_ack) begin
            if (dcnt == 3'd0) begin
              core_cmd <= BIT_CMD_READ;  // 9th bit: sample the slave's ACK
              state    <= B_ACK;
            end else begin
              dcnt     <= dcnt - 3'd1;
              shift    <= 1'b1;
              core_cmd <= BIT_CMD_WRITE;
            end
          end
        end

        B_READ: begin
          if (core_ack) begin
            shift <= 1'b1;
            if (dcnt == 3'd0) begin
              core_cmd <= BIT_CMD_WRITE; // 9th bit: drive ACK or NACK
              state    <= B_ACK;
            end else begin
              dcnt     <= dcnt - 3'd1;
              core_cmd <= BIT_CMD_READ;
            end
          end
        end

        B_ACK: begin
          if (core_ack) begin
            // RXACK only means something after a byte we transmitted;
            // after a read the master itself drove the ACK bit.
            if (write) ack_out <= core_rxd;
            if (stop) begin
              core_cmd <= BIT_CMD_STOP;
              state    <= B_STOP;
            end else begin
              core_cmd <= BIT_CMD_NOP;
              state    <= B_IDLE;
              cmd_ack  <= 1'b1;
            end
          end
        end

        B_STOP: begin
          if (core_ack) begin
            core_cmd <= BIT_CMD_NOP;
            state    <= B_IDLE;
            cmd_ack  <= 1'b1;
          end
        end

        default: state <= B_IDLE;
      endcase
    end
  end

  //----------------------------------------------------------------------
  // bit engine
  //----------------------------------------------------------------------
  i2c_bit_ctrl u_bit_ctrl (
    .clk      (clk),
    .rst_n    (rst_n),
    .ena      (ena),
    .prescale (prescale),
    .cmd      (core_cmd),
    .cmd_ack  (core_ack),
    .busy     (i2c_busy),
    .al       (i2c_al),
    .din      (core_txd),
    .dout     (core_rxd),
    .scl_i    (scl_i),
    .scl_o    (scl_o),
    .scl_oen  (scl_oen),
    .sda_i    (sda_i),
    .sda_o    (sda_o),
    .sda_oen  (sda_oen)
  );

endmodule
