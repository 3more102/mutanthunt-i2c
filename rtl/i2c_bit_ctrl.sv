//==========================================================================
// i2c_bit_ctrl.sv -- bit level I2C engine
//
// Executes one elementary bus operation per command (START / STOP /
// WRITE-bit / READ-bit) and pulses cmd_ack when it is done.
//
// Each command is split into four (START: five) equal phases.  One phase
// lasts (prescale+1) PCLK cycles, so
//
//     f_SCL = f_PCLK / (4 * (prescale + 1))
//
// The phase clock freezes while a slave stretches SCL, which is what makes
// clock stretching work without any extra state.
//
//   phase table (oen = 1 means "release the line", open drain)
//   ---------------------------------------------------------------
//   START_A  scl=0 sda=1     START_B  scl=1 sda=1
//   START_C  scl=1 sda=1     START_D  scl=1 sda=0   <- SDA falls, SCL high
//   START_E  scl=0 sda=0
//   WR_A     scl=0 sda=d     WR_B     scl=1 sda=d
//   WR_C     scl=1 sda=d     WR_D     scl=0 sda=d
//   RD_A     scl=0 sda=1     RD_B     scl=1 sda=1
//   RD_C     scl=1 sda=1 (sample)     RD_D     scl=0 sda=1
//   STOP_A   scl=0 sda=0     STOP_B   scl=1 sda=0
//   STOP_C   scl=1 sda=0     STOP_D   scl=1 sda=1   <- SDA rises, SCL high
//==========================================================================
`timescale 1ns/1ps

module i2c_bit_ctrl (
  input  wire         clk,
  input  wire         rst_n,
  input  wire         ena,        // core enable
  input  wire [15:0]  prescale,   // phase length - 1

  input  wire [3:0]   cmd,        // BIT_CMD_*
  output reg          cmd_ack,    // 1 clk pulse: command finished
  output reg          busy,       // bus busy (START seen .. STOP seen)
  output reg          al,         // arbitration lost (pulse, latched by the CSR)

  input  wire         din,        // bit to drive on SDA
  output reg          dout,       // bit sampled from SDA

  input  wire         scl_i,      // SCL as seen on the wire
  output wire         scl_o,      // always 0 (open drain)
  output reg          scl_oen,    // 1 = release SCL
  input  wire         sda_i,      // SDA as seen on the wire
  output wire         sda_o,      // always 0 (open drain)
  output reg          sda_oen     // 1 = release SDA
);

  import i2c_pkg::*;

  // open drain: the pad only ever pulls low
  assign scl_o = 1'b0;
  assign sda_o = 1'b0;

  //----------------------------------------------------------------------
  // states
  //----------------------------------------------------------------------
  localparam [4:0] ST_IDLE    = 5'd0;
  localparam [4:0] ST_START_A = 5'd1;
  localparam [4:0] ST_START_B = 5'd2;
  localparam [4:0] ST_START_C = 5'd3;
  localparam [4:0] ST_START_D = 5'd4;
  localparam [4:0] ST_START_E = 5'd5;
  localparam [4:0] ST_WR_A    = 5'd6;
  localparam [4:0] ST_WR_B    = 5'd7;
  localparam [4:0] ST_WR_C    = 5'd8;
  localparam [4:0] ST_WR_D    = 5'd9;
  localparam [4:0] ST_RD_A    = 5'd10;
  localparam [4:0] ST_RD_B    = 5'd11;
  localparam [4:0] ST_RD_C    = 5'd12;
  localparam [4:0] ST_RD_D    = 5'd13;
  localparam [4:0] ST_STOP_A  = 5'd14;
  localparam [4:0] ST_STOP_B  = 5'd15;
  localparam [4:0] ST_STOP_C  = 5'd16;
  localparam [4:0] ST_STOP_D  = 5'd17;

  reg  [4:0] state, nstate;

  //----------------------------------------------------------------------
  // bus input synchronisation and edge detection
  //----------------------------------------------------------------------
  reg [1:0] scl_sync, sda_sync;
  reg       scl_s, sda_s;   // synchronised bus level
  reg       scl_d, sda_d;   // one PCLK older, for edge detect

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      scl_sync <= 2'b11; sda_sync <= 2'b11;
      scl_s    <= 1'b1;  sda_s    <= 1'b1;
      scl_d    <= 1'b1;  sda_d    <= 1'b1;
    end else begin
      scl_sync <= {scl_sync[0], scl_i};
      sda_sync <= {sda_sync[0], sda_i};
      scl_s    <= scl_sync[1];
      sda_s    <= sda_sync[1];
      scl_d    <= scl_s;
      sda_d    <= sda_s;
    end
  end

  wire start_cond = ~sda_s &  sda_d & scl_s;  // SDA falls while SCL high
  wire stop_cond  =  sda_s & ~sda_d & scl_s;  // SDA rises while SCL high

  //----------------------------------------------------------------------
  // bus busy: tracks any master on the bus, not just this one
  //----------------------------------------------------------------------
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) busy <= 1'b0;
    else        busy <= (start_cond | busy) & ~stop_cond;
  end

  //----------------------------------------------------------------------
  // phase clock: one clk_en pulse per bus phase, frozen while a slave
  // stretches SCL (we released SCL but the wire is still low)
  //----------------------------------------------------------------------
  // scl_s lags the wire by the synchroniser depth, so compare it against an
  // equally delayed copy of our own output enable.  Without this every SCL
  // rise would look like a stretching slave and steal three PCLK cycles.
  reg [2:0] scl_oen_dly;
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) scl_oen_dly <= 3'b111;
    else        scl_oen_dly <= {scl_oen_dly[1:0], scl_oen};
  end

  wire slave_wait = scl_oen_dly[2] & ~scl_s;

  reg  [15:0] cnt;
  reg         clk_en;

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      cnt    <= 16'd0;
      clk_en <= 1'b1;
    end else if (!ena) begin
      cnt    <= 16'd0;
      clk_en <= 1'b1;
    end else if (cnt == 16'd0) begin
      if (!slave_wait) begin
        cnt    <= prescale;
        clk_en <= 1'b1;
      end else begin
        clk_en <= 1'b0;             // stretched: hold the phase
      end
    end else begin
      clk_en <= 1'b0;
      if (!slave_wait) cnt <= cnt - 16'd1;
    end
  end

  //----------------------------------------------------------------------
  // arbitration loss
  //   a) we release SDA during a checked phase but the wire reads low
  //   b) a STOP appears on the wire that we did not generate
  //----------------------------------------------------------------------
  reg sda_chk;                      // phase in which our SDA=1 must be visible
  wire cmd_stop_active = (state >= ST_STOP_A) && (state <= ST_STOP_D);
  wire arb_lost = (sda_chk & sda_oen & ~sda_s) |
                  ((state != ST_IDLE) & stop_cond & ~cmd_stop_active);

  // al is a short pulse: the sequencer drops off the bus, which removes the
  // condition, and the CSR block keeps the sticky STATUS.AL flag.
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) al <= 1'b0;
    else        al <= arb_lost;
  end

  //----------------------------------------------------------------------
  // next state
  //----------------------------------------------------------------------
  always @(*) begin
    nstate = state;
    case (state)
      ST_IDLE: begin
        case (cmd)
          BIT_CMD_START: nstate = ST_START_A;
          BIT_CMD_STOP : nstate = ST_STOP_A;
          BIT_CMD_WRITE: nstate = ST_WR_A;
          BIT_CMD_READ : nstate = ST_RD_A;
          default      : nstate = ST_IDLE;
        endcase
      end
      ST_START_A: nstate = ST_START_B;
      ST_START_B: nstate = ST_START_C;
      ST_START_C: nstate = ST_START_D;
      ST_START_D: nstate = ST_START_E;
      ST_START_E: nstate = ST_IDLE;
      ST_WR_A   : nstate = ST_WR_B;
      ST_WR_B   : nstate = ST_WR_C;
      ST_WR_C   : nstate = ST_WR_D;
      ST_WR_D   : nstate = ST_IDLE;
      ST_RD_A   : nstate = ST_RD_B;
      ST_RD_B   : nstate = ST_RD_C;
      ST_RD_C   : nstate = ST_RD_D;
      ST_RD_D   : nstate = ST_IDLE;
      ST_STOP_A : nstate = ST_STOP_B;
      ST_STOP_B : nstate = ST_STOP_C;
      ST_STOP_C : nstate = ST_STOP_D;
      ST_STOP_D : nstate = ST_IDLE;
      default   : nstate = ST_IDLE;
    endcase
  end

  //----------------------------------------------------------------------
  // phase output decode (drives the phase we are about to enter)
  //----------------------------------------------------------------------
  reg nscl, nsda, nchk;

  always @(*) begin
    nscl = scl_oen;                 // ST_IDLE holds the last levels
    nsda = sda_oen;
    nchk = 1'b0;
    case (nstate)
      ST_START_A: begin nscl = 1'b0; nsda = 1'b1;                end
      ST_START_B: begin nscl = 1'b1; nsda = 1'b1;                end
      ST_START_C: begin nscl = 1'b1; nsda = 1'b1; nchk = 1'b1;   end
      ST_START_D: begin nscl = 1'b1; nsda = 1'b0;                end
      ST_START_E: begin nscl = 1'b0; nsda = 1'b0;                end
      ST_WR_A   : begin nscl = 1'b0; nsda = din;                 end
      ST_WR_B   : begin nscl = 1'b1; nsda = din;                 end
      ST_WR_C   : begin nscl = 1'b1; nsda = din;  nchk = 1'b1;   end
      ST_WR_D   : begin nscl = 1'b0; nsda = din;                 end
      ST_RD_A   : begin nscl = 1'b0; nsda = 1'b1;                end
      ST_RD_B   : begin nscl = 1'b1; nsda = 1'b1;                end
      ST_RD_C   : begin nscl = 1'b1; nsda = 1'b1;                end
      ST_RD_D   : begin nscl = 1'b0; nsda = 1'b1;                end
      ST_STOP_A : begin nscl = 1'b0; nsda = 1'b0;                end
      ST_STOP_B : begin nscl = 1'b1; nsda = 1'b0;                end
      ST_STOP_C : begin nscl = 1'b1; nsda = 1'b0;                end
      ST_STOP_D : begin nscl = 1'b1; nsda = 1'b1;                end
      default   : ;
    endcase
  end

  //----------------------------------------------------------------------
  // sequencer
  //----------------------------------------------------------------------
  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state   <= ST_IDLE;
      scl_oen <= 1'b1;
      sda_oen <= 1'b1;
      sda_chk <= 1'b0;
      cmd_ack <= 1'b0;
      dout    <= 1'b0;
    end else if (!ena || al) begin
      // core disabled or arbitration lost: drop off the bus immediately
      state   <= ST_IDLE;
      scl_oen <= 1'b1;
      sda_oen <= 1'b1;
      sda_chk <= 1'b0;
      cmd_ack <= 1'b0;
    end else begin
      cmd_ack <= 1'b0;
      if (clk_en) begin
        state   <= nstate;
        scl_oen <= nscl;
        sda_oen <= nsda;
        sda_chk <= nchk;
        // sample the slave's data in the middle of the SCL high phase
        if (state == ST_RD_C) dout <= sda_s;
        // command finished on the last phase of each operation
        if (state == ST_START_E || state == ST_WR_D ||
            state == ST_RD_D    || state == ST_STOP_D) cmd_ack <= 1'b1;
      end
    end
  end

endmodule
