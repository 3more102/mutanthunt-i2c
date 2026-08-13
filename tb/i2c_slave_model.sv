//==========================================================================
// i2c_slave_model.sv -- behavioural I2C slave used as reference model
//
// Behaves like a small EEPROM:
//     write : <addr+W> <ptr> <data0> <data1> ...   (ptr auto-increments)
//     read  : <addr+R> <data@ptr> <data@ptr+1> ...
//
// Error injection knobs (poked by tests through a hierarchical reference):
//     nack_addr      : NACK the address byte
//     nack_data_num  : NACK the Nth data byte of a write (0 = never)
//     stretch_ns     : hold SCL low for this long after every ACK
//==========================================================================
`timescale 1ns/1ps

module i2c_slave_model #(
  parameter [6:0] I2C_ADDR = 7'h50
) (
  input  wire scl,
  input  wire sda,
  output reg  scl_oen,   // 1 = release SCL (0 = stretch)
  output reg  sda_oen    // 1 = release SDA
);

  localparam time THOLD = 1;    // data hold time after SCL falls

  localparam [2:0] S_IDLE     = 3'd0;
  localparam [2:0] S_ADDR     = 3'd1;
  localparam [2:0] S_ADDR_ACK = 3'd2;
  localparam [2:0] S_RX       = 3'd3;
  localparam [2:0] S_RX_ACK   = 3'd4;
  localparam [2:0] S_TX       = 3'd5;
  localparam [2:0] S_TX_ACK   = 3'd6;

  //----------------------------------------------------------------------
  // configuration / observation (driven by the tests)
  //----------------------------------------------------------------------
  reg         nack_addr;
  integer     nack_data_num;
  integer     stretch_ns;
  reg         stretch_all_bits;   // stretch after every bit, not just ACKs
  integer     n_stretch;
  reg [7:0]   mem [0:255];
  reg [7:0]   ptr;

  integer     n_starts, n_stops, n_bytes_rx, n_bytes_tx;
  reg         addressed;

  //----------------------------------------------------------------------
  // internal
  //----------------------------------------------------------------------
  reg [2:0]   state;
  reg [7:0]   sr, txsr;
  integer     bitcnt;
  reg         rw;            // 1 = master reads
  integer     data_idx;      // data byte counter within one write burst
  reg         got_ptr;       // first byte of a write is the pointer
  reg         mack;          // ACK returned by the master after a read byte

  integer     i;

  initial begin
    state         = S_IDLE;
    sda_oen       = 1'b1;
    scl_oen       = 1'b1;
    bitcnt        = 0;
    sr            = 8'h00;
    txsr          = 8'h00;
    ptr           = 8'h00;
    rw            = 1'b0;
    data_idx      = 0;
    got_ptr       = 1'b0;
    mack          = 1'b0;
    nack_addr        = 1'b0;
    nack_data_num    = 0;
    stretch_ns       = 0;
    stretch_all_bits = 1'b0;
    n_stretch        = 0;
    n_starts      = 0;
    n_stops       = 0;
    n_bytes_rx    = 0;
    n_bytes_tx    = 0;
    addressed     = 1'b0;
    for (i = 0; i < 256; i = i + 1) mem[i] = i[7:0] ^ 8'h5A;  // known pattern
  end

  //----------------------------------------------------------------------
  // START / STOP detection (blocking assignments so the SCL edge
  // processes below see the new state immediately)
  //----------------------------------------------------------------------
  always @(negedge sda) begin
    if (scl === 1'b1) begin           // SDA falls while SCL high -> START
      n_starts  = n_starts + 1;
      state     = S_ADDR;
      bitcnt    = 0;
      sr        = 8'h00;
      sda_oen   = 1'b1;
      got_ptr   = 1'b0;
      data_idx  = 0;
      addressed = 1'b0;
    end
  end

  always @(posedge sda) begin
    if (scl === 1'b1) begin           // SDA rises while SCL high -> STOP
      n_stops   = n_stops + 1;
      state     = S_IDLE;
      sda_oen   = 1'b1;
      addressed = 1'b0;
    end
  end

  //----------------------------------------------------------------------
  // sample on the rising edge
  //----------------------------------------------------------------------
  always @(posedge scl) begin
    case (state)
      S_ADDR, S_RX: begin
        sr     <= {sr[6:0], sda};
        bitcnt <= bitcnt + 1;
      end
      S_TX_ACK: mack <= sda;          // master's ACK/NACK after a read byte
      default: ;
    endcase
  end

  //----------------------------------------------------------------------
  // act on the falling edge
  //----------------------------------------------------------------------
  task automatic do_stretch;
    begin
      if (stretch_ns > 0) begin
        scl_oen   = 1'b0;
        n_stretch = n_stretch + 1;
        #(stretch_ns);
        scl_oen   = 1'b1;
      end
    end
  endtask

  always @(negedge scl) begin
    #(THOLD);
    case (state)
      //--------------------------------------------------------------
      S_ADDR: begin
        if (bitcnt == 8) begin
          bitcnt <= 0;
          if ((sr[7:1] == I2C_ADDR) && !nack_addr) begin
            sda_oen   <= 1'b0;                 // ACK
            rw        <= sr[0];
            addressed <= 1'b1;
            state     <= S_ADDR_ACK;
          end else begin
            sda_oen <= 1'b1;                   // NACK / not our address
            state   <= S_IDLE;
          end
        end
      end
      //--------------------------------------------------------------
      S_ADDR_ACK: begin
        sda_oen <= 1'b1;                       // release after the ACK bit
        bitcnt  <= 0;
        if (rw) begin                          // master reads
          txsr    <= mem[ptr];
          state   <= S_TX;
          sda_oen <= mem[ptr][7];              // first bit already valid
          n_bytes_tx <= n_bytes_tx + 1;
        end else begin
          state <= S_RX;
        end
      end
      //--------------------------------------------------------------
      S_RX: begin
        if (bitcnt == 8) begin
          bitcnt     <= 0;
          n_bytes_rx <= n_bytes_rx + 1;
          data_idx   <= data_idx + 1;
          if ((nack_data_num != 0) && (data_idx + 1 == nack_data_num)) begin
            sda_oen <= 1'b1;                   // injected NACK: byte refused
          end else begin
            sda_oen <= 1'b0;                   // ACK: byte accepted
            if (!got_ptr) begin
              ptr     <= sr;                   // first byte selects the address
              got_ptr <= 1'b1;
            end else begin
              mem[ptr] <= sr;
              ptr      <= ptr + 8'd1;
            end
          end
          state <= S_RX_ACK;
        end
      end
      //--------------------------------------------------------------
      S_RX_ACK: begin
        sda_oen <= 1'b1;
        bitcnt  <= 0;
        state   <= S_RX;
      end
      //--------------------------------------------------------------
      S_TX: begin
        if (bitcnt == 7) begin                 // 8 bits shifted out
          bitcnt  <= 0;
          sda_oen <= 1'b1;                     // release for the master's ACK
          state   <= S_TX_ACK;
        end else begin
          bitcnt  <= bitcnt + 1;
          sda_oen <= txsr[6];                  // next bit
          txsr    <= {txsr[6:0], 1'b0};
        end
      end
      //--------------------------------------------------------------
      S_TX_ACK: begin
        bitcnt <= 0;
        if (mack == 1'b0) begin                // master ACKed: send the next byte
          ptr        <= ptr + 8'd1;
          txsr       <= mem[ptr + 8'd1];
          sda_oen    <= mem[ptr + 8'd1][7];
          state      <= S_TX;
          n_bytes_tx <= n_bytes_tx + 1;
        end else begin                         // master NACKed: done
          sda_oen <= 1'b1;
          state   <= S_IDLE;
        end
      end
      //--------------------------------------------------------------
      default: ;
    endcase

    // Clock stretching.  `state` still holds the value from before the
    // case above, so this sees which bit just ended: after an ACK bit
    // always, and after every data bit when stretch_all_bits is set.
    if (stretch_all_bits ||
        state == S_ADDR_ACK || state == S_RX_ACK || state == S_TX_ACK)
      do_stretch();
  end

endmodule
