//==========================================================================
// apb_master_bfm.sv -- APB4-lite requester BFM
//
// Drives one transfer at a time and reports PSLVERR back to the caller,
// so tests can check the error response as well as the data.
//==========================================================================
`timescale 1ns/1ps

module apb_master_bfm (
  input  wire        clk,
  input  wire        rst_n,

  output reg         psel,
  output reg         penable,
  output reg         pwrite,
  output reg [7:0]   paddr,
  output reg [31:0]  pwdata,
  input  wire [31:0] prdata,
  input  wire        pready,
  input  wire        pslverr
);

  integer n_writes, n_reads, n_slverr;

  initial begin
    psel     = 1'b0;
    penable  = 1'b0;
    pwrite   = 1'b0;
    paddr    = 8'h00;
    pwdata   = 32'h0;
    n_writes = 0;
    n_reads  = 0;
    n_slverr = 0;
  end

  //----------------------------------------------------------------------
  // one APB transfer: setup phase, then access phase until PREADY
  //----------------------------------------------------------------------
  task automatic xfer (
    input         wr,
    input  [7:0]  a,
    input  [31:0] wdata,
    output [31:0] rdata,
    output        err
  );
    begin
      @(posedge clk);
      psel    <= 1'b1;
      penable <= 1'b0;
      pwrite  <= wr;
      paddr   <= a;
      pwdata  <= wdata;

      @(posedge clk);
      penable <= 1'b1;            // access phase

      @(posedge clk);             // sample the completed access
      while (pready !== 1'b1) @(posedge clk);
      rdata = prdata;
      err   = pslverr;

      psel    <= 1'b0;
      penable <= 1'b0;
      pwrite  <= 1'b0;
      if (err === 1'b1) n_slverr = n_slverr + 1;
      if (wr) n_writes = n_writes + 1; else n_reads = n_reads + 1;
    end
  endtask

  task automatic write (input [7:0] a, input [31:0] d);
    reg [31:0] dummy;
    reg        err;
    begin
      xfer(1'b1, a, d, dummy, err);
    end
  endtask

  task automatic read (input [7:0] a, output [31:0] d);
    reg err;
    begin
      xfer(1'b0, a, 32'h0, d, err);
    end
  endtask

  task automatic write_chk (input [7:0] a, input [31:0] d, output err);
    reg [31:0] dummy;
    begin
      xfer(1'b1, a, d, dummy, err);
    end
  endtask

  task automatic read_chk (input [7:0] a, output [31:0] d, output err);
    begin
      xfer(1'b0, a, 32'h0, d, err);
    end
  endtask

  task automatic idle_cycles (input integer n);
    integer k;
    begin
      for (k = 0; k < n; k = k + 1) @(posedge clk);
    end
  endtask

endmodule
