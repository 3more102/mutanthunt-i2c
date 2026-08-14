//==========================================================================
// i2c_other_master.sv -- second master on the bus
//
// Only needs to do two things: make the bus look busy to the DUT, and win
// arbitration against it by pulling SDA low during a bit where the DUT is
// driving a one.
//==========================================================================
`timescale 1ns/1ps

module i2c_other_master (
  input  wire scl,
  input  wire sda,
  output reg  scl_oen,
  output reg  sda_oen
);

  integer n_steals;

  initial begin
    scl_oen  = 1'b1;
    sda_oen  = 1'b1;
    n_steals = 0;
  end

  //----------------------------------------------------------------------
  // START ... STOP with no clocks: enough to exercise busy tracking
  //----------------------------------------------------------------------
  task automatic foreign_start_stop (input integer hold_ns);
    begin
      sda_oen = 1'b0;          // SDA falls while SCL is high -> START
      #(hold_ns);
      sda_oen = 1'b1;          // SDA rises while SCL is high -> STOP
    end
  endtask

  task automatic foreign_start (input integer hold_ns);
    begin
      sda_oen = 1'b0;
      #(hold_ns);
    end
  endtask

  task automatic foreign_stop;
    begin
      sda_oen = 1'b1;
    end
  endtask

  //----------------------------------------------------------------------
  // Fake a STOP in the middle of somebody else's transfer: pull SDA low
  // just after an SCL rise and release it while SCL is still high.  The
  // DUT is not driving SDA during a read bit, so this is the only way it
  // can notice - it has to decode the condition off the wire.
  // Only call this when the bit being clocked is a one, otherwise nobody
  // can make SDA rise.
  //----------------------------------------------------------------------
  task automatic foreign_stop_mid_transfer (
    input integer n_rises, input integer lead_ns, input integer width_ns
  );
    integer k;
    begin
      @(negedge sda);                       // the DUT's START
      for (k = 0; k < n_rises; k = k + 1) @(posedge scl);
      @(posedge scl);
      #(lead_ns);
      sda_oen = 1'b0;
      #(width_ns);
      sda_oen = 1'b1;                       // SDA rises with SCL still high
      n_steals = n_steals + 1;
    end
  endtask

  //----------------------------------------------------------------------
  // Wait for the DUT's START, skip n_bits bit periods, then hold SDA low
  // for one whole bit.  If the DUT drives a one in that bit it must detect
  // the collision and report arbitration lost.
  //----------------------------------------------------------------------
  // hold_ns must outlast the bit; the DUT drops off the bus as soon as it
  // notices, so waiting for another SCL edge would deadlock.
  //----------------------------------------------------------------------
  // Collide with the DUT while it is still *setting up* a START, before it
  // has driven the condition itself.
  //
  // The DUT's START runs SCL low (A), SCL released (B), hold (C), then SDA
  // pulled low (D).  Through B and C it is holding SDA released and must be
  // watching it: another master that pulls SDA down in that window has won
  // the bus, and the DUT has to notice before it ever generates its own
  // condition.  steal_at_bit cannot reach this - it synchronises on the
  // DUT's own SDA fall, which is exactly the edge that never happens here.
  //----------------------------------------------------------------------
  // Hold SDA only across the setup window and give it back while the DUT is
  // itself driving SDA low, so the theft leaves no trace on the wire
  // afterwards.  That matters: if we kept SDA past the first data bit, the
  // ordinary data-bit collision check would catch it and the START check
  // would never be the thing under test.
  task automatic steal_during_start (
    input integer lead_ns, input integer hold_ns
  );
    begin
      @(negedge scl);                       // START_A: the DUT pulls SCL low
      @(posedge scl);                       // START_B: SCL released again
      #(lead_ns);                           // land inside the checked phase
      sda_oen = 1'b0;                       // we take SDA first
      #(hold_ns);
      sda_oen = 1'b1;                       // release, SCL low, no condition
      n_steals = n_steals + 1;
    end
  endtask

  task automatic steal_at_bit (input integer n_bits, input integer hold_ns);
    integer k;
    begin
      @(negedge sda);                       // START (SCL is high here)
      for (k = 0; k < n_bits; k = k + 1) @(posedge scl);
      @(negedge scl);
      #1 sda_oen = 1'b0;                    // win the bit
      #(hold_ns);
      // finish like a real master would: SCL low, release SCL, release SDA
      scl_oen = 1'b0;
      #(hold_ns/4);
      scl_oen = 1'b1;
      #(hold_ns/4);
      sda_oen = 1'b1;                       // STOP
      n_steals = n_steals + 1;
    end
  endtask

endmodule
