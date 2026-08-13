//==========================================================================
// tb_log.sv -- central pass/fail bookkeeping and reporting
//
// Every checker in the environment reports through this module, so a test
// has exactly one verdict and the regression script has one line to parse:
//
//     TEST_RESULT: PASS <name> checks=<n>
//     TEST_RESULT: FAIL <name> checks=<n> errors=<n>
//==========================================================================
`timescale 1ns/1ps

module tb_log;

  integer n_err;
  integer n_checks;
  integer verbosity;          // 0 = quiet, 1 = normal, 2 = chatty
  string  test_name;

  initial begin
    n_err     = 0;
    n_checks  = 0;
    verbosity = 1;
    test_name = "unnamed";
  end

  task automatic info(input string msg);
    begin
      if (verbosity > 0) $display("[%0t] INFO  %s", $time, msg);
    end
  endtask

  task automatic debug(input string msg);
    begin
      if (verbosity > 1) $display("[%0t] DEBUG %s", $time, msg);
    end
  endtask

  task automatic error(input string msg);
    begin
      n_err = n_err + 1;
      $display("[%0t] ERROR %s", $time, msg);
    end
  endtask

  // one checked expectation
  task automatic check(input cond, input string msg);
    begin
      n_checks = n_checks + 1;
      if (cond !== 1'b1) begin
        n_err = n_err + 1;
        $display("[%0t] ERROR %s", $time, msg);
      end
    end
  endtask

  task automatic check_eq(input [31:0] got, input [31:0] exp, input string msg);
    begin
      n_checks = n_checks + 1;
      if (got !== exp) begin
        n_err = n_err + 1;
        $display("[%0t] ERROR %s: got 0x%0h expected 0x%0h", $time, msg, got, exp);
      end
    end
  endtask

  task automatic report_and_finish;
    begin
      $display("--------------------------------------------------------");
      if (n_err == 0)
        $display("TEST_RESULT: PASS %0s checks=%0d", test_name, n_checks);
      else
        $display("TEST_RESULT: FAIL %0s checks=%0d errors=%0d",
                 test_name, n_checks, n_err);
      $display("--------------------------------------------------------");
      $finish;
    end
  endtask

endmodule
