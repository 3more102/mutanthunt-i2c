//==========================================================================
// i2c_master.sv -- APB4-lite control/status wrapper around the I2C engine
//
//   0x00 CTRL      [7] EN  [6] IEN                                   RW
//   0x04 PRESCALE  [15:0] phase divider, f_SCL = f_PCLK/(4*(PRE+1))  RW
//   0x08 TXR       [7:0] byte to transmit                            RW
//   0x0C RXR       [7:0] byte received                               RO
//   0x10 CMD       [7] STA [6] STO [5] RD [4] WR [3] ACK [0] IACK    WO
//   0x14 STATUS    [7] RXACK [6] BUSY [5] AL [1] TIP [0] IF          RO
//
// Zero wait states (PREADY tied high).  PSLVERR is raised only for an
// access outside the map above.
//==========================================================================
`timescale 1ns/1ps

module i2c_master (
  input  wire        pclk,
  input  wire        presetn,

  // APB4-lite
  input  wire        psel,
  input  wire        penable,
  input  wire        pwrite,
  input  wire [7:0]  paddr,
  input  wire [31:0] pwdata,
  output reg  [31:0] prdata,
  output wire        pready,
  output wire        pslverr,

  // I2C, open drain (drive low or release)
  input  wire        scl_i,
  output wire        scl_o,
  output wire        scl_oen,
  input  wire        sda_i,
  output wire        sda_o,
  output wire        sda_oen,

  output wire        irq
);

  import i2c_pkg::*;

  //----------------------------------------------------------------------
  // APB handshake
  //----------------------------------------------------------------------
  wire addr_valid = (paddr == ADDR_CTRL)     || (paddr == ADDR_PRESCALE) ||
                    (paddr == ADDR_TXR)      || (paddr == ADDR_RXR)      ||
                    (paddr == ADDR_CMD)      || (paddr == ADDR_STATUS);

  wire access = psel & penable;
  wire wr_en  = access &  pwrite & addr_valid;

  assign pready  = 1'b1;
  assign pslverr = access & ~addr_valid;

  //----------------------------------------------------------------------
  // registers
  //----------------------------------------------------------------------
  reg        ctrl_en, ctrl_ien;
  reg [15:0] prescale;
  reg [7:0]  txr;
  reg        cmd_sta, cmd_sto, cmd_rd, cmd_wr, cmd_ack_bit;
  reg        st_al, st_if;

  reg  [7:0] rxr;
  wire [7:0] rx_shift;
  wire       done;        // byte engine finished a command
  wire       rxack;
  wire       busy;
  wire       al_pulse;
  // TIP is high from the CMD write until the whole command has finished
  wire       tip = cmd_sta | cmd_sto | cmd_rd | cmd_wr;

  //----------------------------------------------------------------------
  // CTRL / PRESCALE / TXR
  //----------------------------------------------------------------------
  always @(posedge pclk or negedge presetn) begin
    if (!presetn) begin
      ctrl_en  <= 1'b0;
      ctrl_ien <= 1'b0;
      prescale <= 16'h0000;
      txr      <= 8'h00;
    end else if (wr_en) begin
      case (paddr)
        ADDR_CTRL: begin
          ctrl_en  <= pwdata[CTRL_EN];
          ctrl_ien <= pwdata[CTRL_IEN];
        end
        ADDR_PRESCALE: prescale <= pwdata[15:0];
        ADDR_TXR:      txr      <= pwdata[7:0];
        default: ;
      endcase
    end
  end

  //----------------------------------------------------------------------
  // CMD: written by software, cleared by hardware when the transfer ends.
  // Writes are accepted only while the core is enabled and idle (TIP=0);
  // a write during a transfer is ignored so it cannot corrupt it.
  //----------------------------------------------------------------------
  wire cmd_write = wr_en & (paddr == ADDR_CMD) & ctrl_en & ~tip;

  always @(posedge pclk or negedge presetn) begin
    if (!presetn) begin
      cmd_sta     <= 1'b0;
      cmd_sto     <= 1'b0;
      cmd_rd      <= 1'b0;
      cmd_wr      <= 1'b0;
      cmd_ack_bit <= 1'b0;
    end else if (!ctrl_en) begin
      // disabling the core aborts whatever was pending
      cmd_sta <= 1'b0;
      cmd_sto <= 1'b0;
      cmd_rd  <= 1'b0;
      cmd_wr  <= 1'b0;
    end else if (cmd_write) begin
      cmd_sta     <= pwdata[CMD_STA];
      cmd_sto     <= pwdata[CMD_STO];
      cmd_rd      <= pwdata[CMD_RD];
      cmd_wr      <= pwdata[CMD_WR];
      cmd_ack_bit <= pwdata[CMD_ACK];
    end else if (done | al_pulse) begin
      cmd_sta <= 1'b0;
      cmd_sto <= 1'b0;
      cmd_rd  <= 1'b0;
      cmd_wr  <= 1'b0;
    end
  end

  // RXR holds the last completed receive. The byte engine shares a
  // shifter for TX and RX, so exposing it directly leaks in-flight bytes
  // (including transmit bytes) into this software-visible register.
  always @(posedge pclk or negedge presetn) begin
    if (!presetn) rxr <= 8'h00;
    else if (ctrl_en && cmd_rd && done && !al_pulse) rxr <= rx_shift;
  end

  //----------------------------------------------------------------------
  // STATUS: arbitration lost is sticky until a new START is requested,
  // the interrupt flag is sticky until software writes CMD.IACK
  //----------------------------------------------------------------------
  wire iack = wr_en & (paddr == ADDR_CMD) & pwdata[CMD_IACK];

  always @(posedge pclk or negedge presetn) begin
    if (!presetn)                                st_al <= 1'b0;
    else if (al_pulse)                           st_al <= 1'b1;
    else if (cmd_write & pwdata[CMD_STA])        st_al <= 1'b0;
  end

  always @(posedge pclk or negedge presetn) begin
    if (!presetn)              st_if <= 1'b0;
    else if (done | al_pulse)  st_if <= 1'b1;
    else if (iack)             st_if <= 1'b0;
  end

  assign irq = st_if & ctrl_ien;

  //----------------------------------------------------------------------
  // read mux
  //----------------------------------------------------------------------
  always @(*) begin
    prdata = 32'h0000_0000;
    case (paddr)
      ADDR_CTRL: begin
        prdata[CTRL_EN]  = ctrl_en;
        prdata[CTRL_IEN] = ctrl_ien;
      end
      ADDR_PRESCALE: prdata[15:0] = prescale;
      ADDR_TXR:      prdata[7:0]  = txr;
      ADDR_RXR:      prdata[7:0]  = rxr;
      ADDR_CMD: begin
        prdata[CMD_STA] = cmd_sta;
        prdata[CMD_STO] = cmd_sto;
        prdata[CMD_RD]  = cmd_rd;
        prdata[CMD_WR]  = cmd_wr;
        prdata[CMD_ACK] = cmd_ack_bit;
      end
      ADDR_STATUS: begin
        prdata[ST_RXACK] = rxack;
        prdata[ST_BUSY]  = busy;
        prdata[ST_AL]    = st_al;
        prdata[ST_TIP]   = tip;
        prdata[ST_IF]    = st_if;
      end
      default: ;
    endcase
  end

  //----------------------------------------------------------------------
  // engine
  //----------------------------------------------------------------------
  i2c_byte_ctrl u_byte_ctrl (
    .clk      (pclk),
    .rst_n    (presetn),
    .ena      (ctrl_en),
    .prescale (prescale),
    .start    (cmd_sta),
    .stop     (cmd_sto),
    .read     (cmd_rd),
    .write    (cmd_wr),
    .ack_in   (cmd_ack_bit),
    .din      (txr),
    .cmd_ack  (done),
    .ack_out  (rxack),
    .i2c_busy (busy),
    .i2c_al   (al_pulse),
    .dout     (rx_shift),
    .scl_i    (scl_i),
    .scl_o    (scl_o),
    .scl_oen  (scl_oen),
    .sda_i    (sda_i),
    .sda_o    (sda_o),
    .sda_oen  (sda_oen)
  );

endmodule
