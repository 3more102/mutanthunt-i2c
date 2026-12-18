`timescale 1ns/1ps
module tb_prescale_snapshot;
  import i2c_pkg::*;
  reg clk = 0, rst_n = 0;
  reg psel = 0, penable = 0, pwrite = 0;
  reg [7:0] addr = 0;
  reg [31:0] data = 0;
  wire [31:0] prdata;
  wire scl, sda;
  always #5 clk = ~clk;
  i2c_master dut (.pclk(clk), .presetn(rst_n), .psel(psel),
    .penable(penable), .pwrite(pwrite), .paddr(addr), .pwdata(data),
    .prdata(prdata), .scl_i(scl), .scl_oen(scl), .sda_i(sda), .sda_oen(sda));

  task write_reg(input [7:0] a, input [31:0] d);
    @(negedge clk); psel = 1; penable = 0; pwrite = 1; addr = a; data = d;
    @(negedge clk); penable = 1;
    @(negedge clk); psel = 0; penable = 0; pwrite = 0;
  endtask

  task check_period(input integer cycles);
    time first_edge;
    @(posedge scl); first_edge = $time;
    @(posedge scl);
    if (($time - first_edge) != cycles * 10)
      $fatal(1, "SCL period %0d cycles, expected %0d", ($time - first_edge) / 10, cycles);
  endtask

  initial begin
    repeat (4) @(negedge clk);
    rst_n = 1;
    write_reg(ADDR_PRESCALE, 7);
    write_reg(ADDR_CTRL, 32'h80);
    write_reg(ADDR_TXR, 0);
    write_reg(ADDR_CMD, 32'h90);
    repeat (3) @(posedge scl);
    write_reg(ADDR_PRESCALE, 11);
    check_period(40);
    addr = ADDR_STATUS;
    #1;
    while (prdata[ST_TIP]) @(negedge clk);
    write_reg(ADDR_CMD, 32'h10);
    repeat (2) @(posedge scl);
    check_period(60);
    $display("PASS tb_prescale_snapshot: in-flight 40 clocks; next command 60 clocks");
    $finish;
  end

  initial begin
    #100000; $fatal(1, "Timed out waiting for SCL or command retirement");
  end
endmodule
