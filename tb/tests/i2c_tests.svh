//==========================================================================
// i2c_tests.svh -- the test suite, included into tb_top
//
// Each test is a task; run_test() dispatches on +TEST=<name>.
// Tests only talk to the DUT through u_api (the driver) and to the
// environment through u_slave (error injection) and u_oth (second master).
//==========================================================================

  localparam [15:0] PRESCALE_DEF = 16'd9;   // SCL = 50 MHz / 40 = 1.25 MHz

  //======================================================================
  // 1. smoke: one byte out, one byte back
  //======================================================================
  task automatic test_smoke;
    reg ok;
    begin
      u_api.configure(PRESCALE_DEF, 1'b0);
      u_mon.arm_timing(PRESCALE_DEF);

      u_api.mem_write(SLAVE_ADDR, 8'h10, 8'hA5, ok);
      u_log.check(ok, "smoke: write transfer reported a failure");
      u_sb.check_mem(8'h10, 8'hA5);

      u_api.mem_read(SLAVE_ADDR, 8'h10, 1, ok);
      u_log.check(ok, "smoke: read transfer reported a failure");
    end
  endtask

  //======================================================================
  // 2. csr: reset values, RW/RO behaviour, PSLVERR, command gating
  //======================================================================
  task automatic test_csr;
    reg [31:0] d;
    reg        err, ok;
    reg        rxack, al, to;
    reg [7:0]  rxr;
    begin
      // reset values
      u_apb.read(ADDR_CTRL,     d); u_log.check_eq(d, 32'h0, "CTRL reset value");
      u_apb.read(ADDR_PRESCALE, d); u_log.check_eq(d, 32'h0, "PRESCALE reset value");
      u_apb.read(ADDR_TXR,      d); u_log.check_eq(d, 32'h0, "TXR reset value");
      u_apb.read(ADDR_RXR,      d); u_log.check_eq(d, 32'h0, "RXR reset value");
      u_apb.read(ADDR_STATUS,   d); u_log.check_eq(d, 32'h0, "STATUS reset value");

      // read/write registers
      u_apb.write(ADDR_PRESCALE, 32'h0000_1234);
      u_apb.read (ADDR_PRESCALE, d);
      u_log.check_eq(d, 32'h0000_1234, "PRESCALE readback");
      u_apb.write(ADDR_TXR, 32'h0000_005A);
      u_apb.read (ADDR_TXR, d);
      u_log.check_eq(d, 32'h0000_005A, "TXR readback");

      // read only register ignores writes
      u_apb.write(ADDR_RXR, 32'h0000_00FF);
      u_apb.read (ADDR_RXR, d);
      u_log.check_eq(d, 32'h0, "RXR must ignore writes");
      u_cov.sample_ro_write();

      // unmapped addresses raise PSLVERR, mapped ones must not
      u_apb.write_chk(8'h18, 32'h0, err);
      u_log.check(err === 1'b1, "PSLVERR expected on write to unmapped 0x18");
      u_apb.read_chk (8'h1C, d, err);
      u_log.check(err === 1'b1, "PSLVERR expected on read from unmapped 0x1C");
      u_cov.sample_slverr();
      u_apb.read_chk (ADDR_STATUS, d, err);
      u_log.check(err === 1'b0, "PSLVERR must stay low for a mapped access");

      // CMD is ignored while the core is disabled
      u_apb.write(ADDR_CTRL, 32'h0);
      u_apb.write(ADDR_CMD, (32'h1 << CMD_STA) | (32'h1 << CMD_WR) |
                            (32'h1 << CMD_ACK));
      u_apb.read (ADDR_CMD, d);
      u_log.check_eq(d, 32'h0, "CMD must be ignored while CTRL.EN is low");

      // CMD is ignored while a transfer is in progress
      u_api.configure(PRESCALE_DEF, 1'b0);
      u_apb.write(ADDR_TXR, {24'h0, SLAVE_ADDR, I2C_WRITE});
      u_apb.write(ADDR_CMD, (32'h1 << CMD_STA) | (32'h1 << CMD_WR));
      u_apb.read (ADDR_STATUS, d);
      u_log.check(d[ST_TIP] === 1'b1, "TIP must be set right after a CMD write");
      u_cov.sample_status(d);
      u_apb.write(ADDR_CMD, (32'h1 << CMD_STO));       // must be dropped
      u_apb.read (ADDR_CMD, d);
      u_log.check(d[CMD_STO] === 1'b0, "CMD write during a transfer must be ignored");
      u_log.check(d[CMD_WR]  === 1'b1, "the running command must survive a CMD write");

      // let it finish, then release the bus
      u_api.wait_done(to);
      u_log.check(!to, "csr: address byte never completed");
      u_apb.read(ADDR_STATUS, d);
      u_sb.push_exp({24'h0, SLAVE_ADDR, I2C_WRITE}, d[ST_RXACK], DIR_ADDR);
      u_apb.write(ADDR_CMD, 32'h1 << CMD_IACK);
      u_api.issue(1'b0, 1'b1, 1'b0, 1'b0, 1'b0, al, rxr, rxack, to);  // STOP only
      u_log.check(!to, "csr: STOP command never completed");

      // TIP is clear again once everything retired
      u_apb.read(ADDR_STATUS, d);
      u_log.check(d[ST_TIP] === 1'b0, "TIP must clear when the command retires");

      // TIP must also cover the commands that carry no data.  Checking it
      // only on a START+WRITE leaves a term free to go missing.
      u_api.issue_check_tip(1'b1, 1'b0, 1'b0, 1'b0, 1'b0, "START-only");
      u_api.issue_check_tip(1'b0, 1'b1, 1'b0, 1'b0, 1'b0, "STOP-only");
    end
  endtask

  //======================================================================
  // 3. write_read: multi byte burst out and back
  //======================================================================
  task automatic test_write_read;
    reg        ok;
    reg [31:0] st;
    integer    k;
    begin
      u_api.configure(PRESCALE_DEF, 1'b0);
      u_mon.arm_timing(PRESCALE_DEF);

      u_api.mem_write_burst(SLAVE_ADDR, 8'h20, 8'h11, 4, ok);
      u_log.check(ok, "burst write reported a failure");
      for (k = 0; k < 4; k = k + 1)
        u_sb.check_mem(8'h20 + k[7:0], 8'h11 + k[7:0]);

      u_api.mem_read(SLAVE_ADDR, 8'h20, 4, ok);
      u_log.check(ok, "burst read reported a failure");

      // single byte transfers too, so both burst length bins are hit
      u_api.mem_write(SLAVE_ADDR, 8'h7F, 8'hFF, ok);
      u_log.check(ok, "single byte write reported a failure");
      u_sb.check_mem(8'h7F, 8'hFF);
      u_api.mem_read(SLAVE_ADDR, 8'h7F, 1, ok);
      u_log.check(ok, "single byte read reported a failure");

      // RXACK reports the ACK for a byte the *master* sent.  During a read
      // the master drives the ACK bit itself, so RXACK must not move - the
      // byte just read back was 0xFF, whose last bit would show up as a
      // NACK if the read path were allowed to write this flag.
      u_api.get_status(st);
      u_log.check(st[ST_RXACK] === 1'b0,
        "STATUS.RXACK must reflect the last byte the master transmitted, not a data bit sampled during a read");

      // and a zero data byte, for the byte value bins
      u_api.mem_write(SLAVE_ADDR, 8'h7E, 8'h00, ok);
      u_sb.check_mem(8'h7E, 8'h00);
    end
  endtask

  //======================================================================
  // 4. nack_addr: nobody answers the address
  //======================================================================
  task automatic test_nack_addr;
    reg       rxack, al, to, ok;
    reg [7:0] rxr;
    begin
      u_api.configure(PRESCALE_DEF, 1'b0);
      u_slave.nack_addr = 1'b1;

      u_api.tx_byte({SLAVE_ADDR, I2C_WRITE}, 1'b1, 1'b0, rxack, al, to);
      u_log.check(!to, "nack_addr: transfer never completed");
      u_log.check(rxack === 1'b1, "STATUS.RXACK must report the address NACK");

      // a NACKed address must be followed by a STOP
      u_api.issue(1'b0, 1'b1, 1'b0, 1'b0, 1'b0, al, rxr, rxack, to);
      u_log.check(!to, "nack_addr: STOP never completed");

      // and the core still works afterwards
      u_slave.nack_addr = 1'b0;
      u_api.mem_write(SLAVE_ADDR, 8'h11, 8'h5A, ok);
      u_log.check(ok, "no recovery after an address NACK");
      u_sb.check_mem(8'h11, 8'h5A);
    end
  endtask

  //======================================================================
  // 5. nack_data: the slave refuses the second byte
  //======================================================================
  task automatic test_nack_data;
    reg rxack, al, to;
    begin
      u_api.configure(PRESCALE_DEF, 1'b0);
      u_slave.nack_data_num = 2;      // pointer byte is 1, payload byte is 2

      u_api.tx_byte({SLAVE_ADDR, I2C_WRITE}, 1'b1, 1'b0, rxack, al, to);
      u_log.check(rxack === 1'b0, "address should have been ACKed");
      u_api.tx_byte(8'h55, 1'b0, 1'b0, rxack, al, to);
      u_log.check(rxack === 1'b0, "pointer byte should have been ACKed");
      u_api.tx_byte(8'h99, 1'b0, 1'b1, rxack, al, to);   // NACK expected, with STOP
      u_log.check(rxack === 1'b1, "STATUS.RXACK must report the data NACK");

      // a refused byte must not have been stored
      u_slave.nack_data_num = 0;
      u_log.check(u_slave.mem[8'h55] !== 8'h99,
                  "slave stored a byte it NACKed (reference model error)");
    end
  endtask

  //======================================================================
  // 6. clock_stretch: the slave holds SCL low after every ACK
  //======================================================================
  task automatic test_clock_stretch;
    reg ok;
    begin
      u_api.configure(PRESCALE_DEF, 1'b0);
      u_mon.arm_timing(PRESCALE_DEF);
      u_mon.disarm_timing();          // stretching makes SCL low time elastic
      u_slave.stretch_ns       = 3000;
      u_slave.stretch_all_bits = 1'b1;   // a genuinely slow slave

      u_api.mem_write(SLAVE_ADDR, 8'h60, 8'h3C, ok);
      u_log.check(ok, "write failed while the slave was stretching");
      u_sb.check_mem(8'h60, 8'h3C);

      u_api.mem_read(SLAVE_ADDR, 8'h60, 2, ok);
      u_log.check(ok, "read failed while the slave was stretching");

      u_log.check(u_slave.n_stretch > 0,
                  "the reference model never stretched the clock");
      u_log.check(u_mon.n_stretch_seen > 0,
                  "no stretched SCL low period was observed on the bus");
      u_cov.sample_stretch();
      u_slave.stretch_ns       = 0;
      u_slave.stretch_all_bits = 1'b0;
    end
  endtask

  //======================================================================
  // 7. arb_lost: a second master wins the bus
  //======================================================================
  task automatic test_arb_lost;
    reg [31:0] st;
    reg        rxack, al, to, ok;
    reg [7:0]  rxr;
    begin
      u_api.configure(PRESCALE_DEF, 1'b0);
      u_mon.expect_disruption(4);

      // 0xA0 starts with a one, so pulling SDA low wins that bit
      u_apb.write(ADDR_TXR, {24'h0, SLAVE_ADDR, I2C_WRITE});
      fork
        u_api.issue(1'b1, 1'b0, 1'b0, 1'b1, 1'b0, al, rxr, rxack, to);
        u_oth.steal_at_bit(0, 2000);
      join

      u_log.check(!to, "arb_lost: command never retired");
      u_log.check(al === 1'b1, "STATUS.AL must be set after losing arbitration");
      u_log.check(dut_sda_oen === 1'b1 && dut_scl_oen === 1'b1,
                  "the DUT must release the bus after losing arbitration");

      u_apb.read(ADDR_STATUS, st);
      u_log.check(st[ST_TIP] === 1'b0, "TIP must clear when arbitration is lost");

      // A CMD write while the core is disabled must have no side effects.
      // Writing STA is what normally clears AL, so this is the sharpest
      // way to prove the write was really dropped.
      u_api.set_enable(1'b0);
      u_apb.write(ADDR_CMD, 32'h1 << CMD_STA);
      u_api.set_enable(1'b1);
      u_api.get_status(st);
      u_log.check(st[ST_AL] === 1'b1,
                  "STATUS.AL must survive a CMD write made while disabled");

      // the next START clears AL and the core works again
      u_mon.reset_decode();
      u_sb.flush();
      u_api.mem_write(SLAVE_ADDR, 8'h30, 8'h77, ok);
      u_log.check(ok, "no recovery after losing arbitration");
      u_sb.check_mem(8'h30, 8'h77);
      u_api.get_status(st);
      u_log.check(st[ST_AL] === 1'b0, "STATUS.AL must clear on the next START");

      // Second scenario: lose the bus during the START setup, before the DUT
      // has driven the condition at all.  The first case only covers a
      // collision on a data bit, which leaves the check over the START
      // phases free to be removed without any test noticing.
      u_mon.expect_disruption(4);
      u_apb.write(ADDR_TXR, {24'h0, SLAVE_ADDR, I2C_WRITE});
      fork
        u_api.issue(1'b1, 1'b0, 1'b0, 1'b1, 1'b0, al, rxr, rxack, to);
        // one phase is (PRESCALE_DEF+1)*20 ns = 200 ns, measured from the SCL
        // rise: START_B 0-200, START_C 200-400, START_D 400-600 (the DUT's own
        // SDA fall), START_E 600-800 with SCL low.  Take SDA inside C and give
        // it back inside E.
        u_oth.steal_during_start(250, 450);
      join

      u_log.check(!to, "arb_lost: command never retired after a START collision");
      u_log.check(al === 1'b1,
        "STATUS.AL must be set when another master takes SDA during our START setup");
      u_log.check(dut_sda_oen === 1'b1 && dut_scl_oen === 1'b1,
        "the DUT must release the bus after losing arbitration during a START");

      u_mon.reset_decode();
      u_sb.flush();
      u_api.mem_write(SLAVE_ADDR, 8'h32, 8'h55, ok);
      u_log.check(ok, "no recovery after losing arbitration during a START");
      u_sb.check_mem(8'h32, 8'h55);
    end
  endtask

  //======================================================================
  // 8. bus_busy: BUSY tracks traffic from another master
  //======================================================================
  task automatic test_bus_busy;
    reg [31:0] st;
    reg        ok;
    begin
      u_api.configure(PRESCALE_DEF, 1'b0);

      u_api.get_status(st);
      u_log.check(st[ST_BUSY] === 1'b0, "BUSY must be low on an idle bus");

      u_oth.foreign_start(2000);
      u_api.get_status(st);
      u_log.check(st[ST_BUSY] === 1'b1, "BUSY must follow a foreign START");

      u_oth.foreign_stop();
      repeat (20) @(posedge pclk);
      u_api.get_status(st);
      u_log.check(st[ST_BUSY] === 1'b0, "BUSY must clear on a foreign STOP");

      u_api.mem_write(SLAVE_ADDR, 8'h31, 8'h44, ok);
      u_log.check(ok, "transfer failed after foreign bus traffic");
      u_sb.check_mem(8'h31, 8'h44);
    end
  endtask

  //======================================================================
  // 9. prescale: SCL timing must follow the divider
  //======================================================================
  task automatic test_prescale;
    reg     ok;
    integer i;
    integer pre;
    begin
      for (i = 0; i < 3; i = i + 1) begin
        case (i)
          0: pre = MIN_PRESCALE;   // fastest legal SCL
          1: pre = 12;
          2: pre = 40;
        endcase
        u_api.configure(pre[15:0], 1'b0);
        u_mon.arm_timing(pre);
        u_api.mem_write(SLAVE_ADDR, 8'h40 + i[7:0], 8'h60 + i[7:0], ok);
        u_log.check(ok, $sformatf("write failed at prescale %0d", pre));
        u_sb.check_mem(8'h40 + i[7:0], 8'h60 + i[7:0]);
        u_api.mem_read(SLAVE_ADDR, 8'h40 + i[7:0], 1, ok);
        u_log.check(ok, $sformatf("read failed at prescale %0d", pre));
        u_mon.disarm_timing();
      end
    end
  endtask

  //======================================================================
  // 10. disable_mid: clearing CTRL.EN mid byte must free the bus
  //======================================================================
  task automatic test_disable_mid;
    reg [31:0] st;
    reg        ok;
    begin
      u_api.configure(PRESCALE_DEF, 1'b0);
      u_mon.expect_disruption(4);

      u_apb.write(ADDR_TXR, {24'h0, SLAVE_ADDR, I2C_WRITE});
      u_apb.write(ADDR_CMD, (32'h1 << CMD_STA) | (32'h1 << CMD_WR));
      repeat (150) @(posedge pclk);       // somewhere inside the address byte

      u_apb.write(ADDR_CTRL, 32'h0);      // EN = 0
      repeat (10) @(posedge pclk);
      u_log.check(dut_scl_oen === 1'b1 && dut_sda_oen === 1'b1,
                  "a disabled core must release SCL and SDA");
      u_apb.read(ADDR_STATUS, st);
      u_log.check(st[ST_TIP] === 1'b0, "TIP must clear when the core is disabled");
      u_cov.sample_disable_mid();

      // and it comes back cleanly
      u_mon.reset_decode();
      u_sb.flush();
      u_api.configure(PRESCALE_DEF, 1'b0);
      u_api.mem_write(SLAVE_ADDR, 8'h32, 8'h88, ok);
      u_log.check(ok, "no recovery after the core was disabled mid transfer");
      u_sb.check_mem(8'h32, 8'h88);
    end
  endtask

  //======================================================================
  // 11. irq: IF/IEN behaviour
  //======================================================================
  task automatic test_irq;
    reg [31:0] st, d;
    reg        rxack, al, to;
    reg [7:0]  rxr;
    integer    guard;
    begin
      u_api.configure(PRESCALE_DEF, 1'b1);       // IEN = 1
      u_log.check(irq === 1'b0, "IRQ must be low before any command");

      u_apb.write(ADDR_TXR, {24'h0, SLAVE_ADDR, I2C_WRITE});
      u_apb.write(ADDR_CMD, (32'h1 << CMD_STA) | (32'h1 << CMD_WR));

      guard = 0;
      while (irq !== 1'b1 && guard < 20000) begin
        @(posedge pclk);
        guard = guard + 1;
      end
      u_log.check(irq === 1'b1, "IRQ must rise when the command completes");

      u_apb.read(ADDR_STATUS, st);
      u_log.check(st[ST_IF] === 1'b1, "STATUS.IF must be set with IRQ");
      u_sb.push_exp({24'h0, SLAVE_ADDR, I2C_WRITE}, st[ST_RXACK], DIR_ADDR);

      u_apb.write(ADDR_CMD, 32'h1 << CMD_IACK);
      repeat (3) @(posedge pclk);
      u_log.check(irq === 1'b0, "IACK must clear the interrupt");
      u_apb.read(ADDR_STATUS, st);
      u_log.check(st[ST_IF] === 1'b0, "IACK must clear STATUS.IF");

      // with IEN low the flag still sets but the pin stays quiet
      d = 32'h0;
      d[CTRL_EN] = 1'b1;
      u_apb.write(ADDR_CTRL, d);
      u_api.issue(1'b0, 1'b1, 1'b0, 1'b0, 1'b0, al, rxr, rxack, to);  // STOP only
      u_log.check(irq === 1'b0, "IRQ must stay low while CTRL.IEN is clear");
    end
  endtask

  //======================================================================
  // 12. random: seeded random traffic, everything checked by the scoreboard
  //======================================================================
  task automatic test_random;
    integer i, k, n, is_read;
    reg [7:0] ptr, base;
    reg       ok;
    begin
      u_api.configure(PRESCALE_DEF, 1'b0);
      u_mon.arm_timing(PRESCALE_DEF);

      for (i = 0; i < 12; i = i + 1) begin
        ptr     = ({$random(seed)} % 200);
        n       = 1 + ({$random(seed)} % 3);
        is_read = ({$random(seed)} % 2);
        base    = ({$random(seed)} % 256);

        if (is_read) begin
          u_api.mem_read(SLAVE_ADDR, ptr, n, ok);
          u_log.check(ok, $sformatf("random read %0d failed", i));
        end else begin
          u_api.mem_write_burst(SLAVE_ADDR, ptr, base, n, ok);
          u_log.check(ok, $sformatf("random write %0d failed", i));
          for (k = 0; k < n; k = k + 1)
            u_sb.check_mem(ptr + k[7:0], base + k[7:0]);
        end
      end
    end
  endtask

  //======================================================================
  // 13. foreign_stop: another master ends the transfer under our feet
  //
  // The DUT is not driving SDA while it clocks in a read bit, so the only
  // way it can notice is by decoding the STOP condition off the wire.
  //======================================================================
  task automatic test_foreign_stop;
    reg [31:0] st;
    reg        rxack, al, al2, to, to2, ok;
    reg [7:0]  d;
    begin
      u_api.configure(PRESCALE_DEF, 1'b0);

      // put an all ones byte at address 0 and leave the pointer on it, so
      // the slave releases SDA for every bit of the byte we are about to
      // read and the second master is free to move the line
      u_api.mem_write(SLAVE_ADDR, 8'h00, 8'hFF, ok);
      u_log.check(ok, "foreign_stop: setup write failed");
      u_api.tx_byte({SLAVE_ADDR, I2C_WRITE}, 1'b1, 1'b0, rxack, al, to);
      u_api.tx_byte(8'h00, 1'b0, 1'b1, rxack, al, to);   // pointer only

      u_mon.expect_disruption(6);
      fork
        begin
          u_api.tx_byte({SLAVE_ADDR, I2C_READ}, 1'b1, 1'b0, rxack, al, to);
          u_api.rx_byte(1'b1, 1'b0, 1'b1, d, al2, to2);
        end
        // 9 rises for the address byte, then inject during read bit 1
        u_oth.foreign_stop_mid_transfer(9, 100, 150);
      join

      u_log.check(!to && !to2, "foreign_stop: command never retired");
      u_log.check(al2 === 1'b1,
                  "a STOP from another master must raise STATUS.AL");
      u_log.check(dut_sda_oen === 1'b1 && dut_scl_oen === 1'b1,
                  "the DUT must let go of the bus after a foreign STOP");
      u_api.get_status(st);
      u_log.check(st[ST_BUSY] === 1'b0, "the foreign STOP must clear BUSY");

      // and the core recovers
      u_mon.reset_decode();
      u_sb.flush();
      u_api.mem_write(SLAVE_ADDR, 8'h34, 8'h99, ok);
      u_log.check(ok, "no recovery after a foreign STOP");
      u_sb.check_mem(8'h34, 8'h99);
    end
  endtask

`ifdef SV_RANDOM
  //======================================================================
  // 14. random_sv: the same traffic, but generated by a constrained
  //     random class.  Needs a simulator with class support, so it is
  //     compiled only for the XSim/Questa tier (-d SV_RANDOM).
  //======================================================================
  class i2c_stim;
    rand bit [7:0] ptr;
    rand int       nbytes;
    rand bit       is_read;
    rand bit [7:0] base;

    constraint c_ptr    { ptr < 8'd200; }        // leave room for the burst
    constraint c_nbytes { nbytes inside {[1:4]}; }
    constraint c_mix    { is_read dist {1'b0 := 1, 1'b1 := 1}; }

    function string show();
      return $sformatf("%0s ptr=0x%02h n=%0d base=0x%02h",
                       is_read ? "read " : "write", ptr, nbytes, base);
    endfunction
  endclass

  task automatic test_random_sv;
    i2c_stim s;
    reg      ok;
    integer  i, k;
    begin
      s = new();
      u_api.configure(PRESCALE_DEF, 1'b0);
      u_mon.arm_timing(PRESCALE_DEF);

      for (i = 0; i < 20; i = i + 1) begin
        if (!s.randomize()) u_log.error("constraint solver failed");
        u_log.info(s.show());
        if (s.is_read) begin
          u_api.mem_read(SLAVE_ADDR, s.ptr, s.nbytes, ok);
        end else begin
          u_api.mem_write_burst(SLAVE_ADDR, s.ptr, s.base, s.nbytes, ok);
          for (k = 0; k < s.nbytes; k = k + 1)
            u_sb.check_mem(s.ptr + k[7:0], s.base + k[7:0]);
        end
        u_log.check(ok, $sformatf("random_sv transfer %0d failed", i));
      end
    end
  endtask
`endif

  //======================================================================
  // dispatcher
  //======================================================================
  // RXR is software-visible state, not the working TX/RX shifter.
  task automatic test_rxr_retention;
    reg ok, al, rxack, to;
    reg [7:0] rxr;
    reg [31:0] d;
    begin
      u_api.configure(PRESCALE_DEF, 1'b0);
      u_api.mem_write(SLAVE_ADDR, 8'h32, 8'hA5, ok);
      u_log.check(ok, "RXR retention: preload A5");
      u_api.mem_write(SLAVE_ADDR, 8'h33, 8'h6C, ok);
      u_log.check(ok, "RXR retention: preload 6C");
      u_apb.read(ADDR_RXR, d);
      u_log.check_eq(d, 32'h00, "TX commands cannot change reset RXR");

      u_api.mem_read(SLAVE_ADDR, 8'h32, 1, ok);
      u_log.check(ok, "RXR retention: READ+STOP completed");
      u_apb.read(ADDR_RXR, d);
      u_log.check_eq(d, 32'hA5, "READ+STOP publishes the received byte");

      u_apb.write(ADDR_TXR, {24'h0, SLAVE_ADDR, I2C_WRITE});
      u_apb.write(ADDR_CMD, (32'h1 << CMD_STA) | (32'h1 << CMD_WR));
      u_apb.read(ADDR_STATUS, d);
      u_log.check(d[ST_TIP] === 1'b1, "RXR observed during START+WRITE");
      u_apb.read(ADDR_RXR, d);
      u_log.check_eq(d, 32'hA5, "RXR stable while START+WRITE shifts the address");
      u_api.wait_done(to);
      u_apb.read(ADDR_STATUS, d);
      u_log.check(!to && !d[ST_RXACK] && !d[ST_AL], "address transfer completed");
      u_sb.push_exp({24'h0, SLAVE_ADDR, I2C_WRITE}, d[ST_RXACK], DIR_ADDR);
      u_apb.read(ADDR_RXR, d);
      u_log.check_eq(d, 32'hA5, "RXR stable after START+WRITE finishes");
      u_apb.write(ADDR_CMD, 32'h1 << CMD_IACK);

      u_api.tx_byte(8'h33, 1'b0, 1'b0, rxack, al, to);
      u_log.check(!rxack && !al && !to, "pointer transfer completed");
      u_api.tx_byte({SLAVE_ADDR, I2C_READ}, 1'b1, 1'b0, rxack, al, to);
      u_log.check(!rxack && !al && !to, "repeated START completed");
      u_apb.read(ADDR_CMD, d);
      u_log.check(!d[CMD_RD], "no receive command pending before second read");
      u_apb.write(ADDR_CMD, (32'h1 << CMD_RD) | (32'h1 << CMD_ACK));
      u_apb.read(ADDR_STATUS, d);
      u_log.check(d[ST_TIP] === 1'b1, "RXR observed during READ");
      u_apb.read(ADDR_RXR, d);
      u_log.check_eq(d, 32'hA5, "RXR continues to show the last completed byte during READ");
      u_api.wait_done(to);
      u_log.check(!to, "RXR retention: READ without STOP completed");
      u_apb.read(ADDR_RXR, d);
      u_log.check_eq(d, 32'h6C, "READ without STOP publishes the new byte");
      u_sb.push_exp(8'h6C, 1'b1, DIR_RD);
      u_apb.write(ADDR_CMD, 32'h1 << CMD_IACK);

      u_api.issue(1'b0, 1'b1, 1'b0, 1'b0, 1'b0, al, rxr, rxack, to);
      u_log.check(!al && !to, "STOP-only completed");
      u_log.check_eq({24'h0, rxr}, 32'h6C, "STOP-only does not replace RXR");
    end
  endtask

  task automatic run_test;
    begin
      if      (test_name == "smoke")         test_smoke();
      else if (test_name == "csr")           test_csr();
      else if (test_name == "write_read")    test_write_read();
      else if (test_name == "nack_addr")     test_nack_addr();
      else if (test_name == "nack_data")     test_nack_data();
      else if (test_name == "clock_stretch") test_clock_stretch();
      else if (test_name == "arb_lost")      test_arb_lost();
      else if (test_name == "bus_busy")      test_bus_busy();
      else if (test_name == "prescale")      test_prescale();
      else if (test_name == "disable_mid")   test_disable_mid();
      else if (test_name == "irq")           test_irq();
      else if (test_name == "random")        test_random();
      else if (test_name == "foreign_stop")  test_foreign_stop();
      else if (test_name == "rxr_retention") test_rxr_retention();
`ifdef SV_RANDOM
      else if (test_name == "random_sv")     test_random_sv();
`endif
      else u_log.error({"unknown test name: ", test_name});
    end
  endtask
