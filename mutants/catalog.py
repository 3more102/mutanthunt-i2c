"""
Mutant catalog.

Each entry injects one realistic single point defect into the RTL.  `old`
must appear exactly once in `file`, so the catalog breaks loudly if the RTL
is refactored underneath it instead of silently testing nothing.

`expect` documents which property should catch the mutant.  It is not used
to decide pass/fail - the regression does that - but it makes an unexpected
survivor easy to spot.
"""

MUTANTS = [
    # ---------------- bit engine: bus timing and conditions ----------------
    dict(
        id="M01", file="i2c_bit_ctrl.sv", name="ignore_clock_stretching",
        expect="clock_stretch: data corrupts when the slave holds SCL low",
        old="wire slave_wait = scl_oen_dly[2] & ~scl_s;",
        new="wire slave_wait = 1'b0;",
    ),
    dict(
        id="M02", file="i2c_bit_ctrl.sv", name="sample_read_bit_too_late",
        expect="scoreboard: received byte differs from the wire",
        old="if (state == ST_RD_C) dout <= sda_s;",
        new="if (state == ST_RD_D) dout <= sda_s;",
    ),
    dict(
        id="M03", file="i2c_bit_ctrl.sv", name="no_arbitration_detection",
        expect="arb_lost: STATUS.AL never set, DUT keeps driving",
        old="wire arb_lost = (sda_chk & sda_oen & ~sda_s) |",
        new="wire arb_lost = 1'b0 & (sda_chk & sda_oen & ~sda_s) |",
    ),
    dict(
        id="M04", file="i2c_bit_ctrl.sv", name="no_foreign_stop_detection",
        expect="a STOP from another master goes unnoticed",
        old="((state != ST_IDLE) & stop_cond & ~cmd_stop_active);",
        new="1'b0;",
    ),
    dict(
        id="M05", file="i2c_bit_ctrl.sv", name="busy_never_clears",
        expect="bus_busy: STATUS.BUSY stuck high after a STOP",
        old="else        busy <= (start_cond | busy) & ~stop_cond;",
        new="else        busy <= (start_cond | busy);",
    ),
    dict(
        id="M06", file="i2c_bit_ctrl.sv", name="start_stop_conditions_swapped",
        expect="bus_busy: BUSY tracks the wrong edge",
        old="wire start_cond = ~sda_s &  sda_d & scl_s;  // SDA falls while SCL high",
        new="wire start_cond =  sda_s & ~sda_d & scl_s;  // SDA falls while SCL high",
    ),
    dict(
        id="M07", file="i2c_bit_ctrl.sv", name="no_sda_check_during_write",
        expect="arb_lost: collision on a data bit is missed",
        old="ST_WR_C   : begin nscl = 1'b1; nsda = din;  nchk = 1'b1;   end",
        new="ST_WR_C   : begin nscl = 1'b1; nsda = din;  nchk = 1'b0;   end",
    ),
    dict(
        id="M08", file="i2c_bit_ctrl.sv", name="stop_does_not_release_scl",
        expect="P4/bus_busy: no STOP condition is ever generated",
        old="ST_STOP_B : begin nscl = 1'b1; nsda = 1'b0;                end",
        new="ST_STOP_B : begin nscl = 1'b0; nsda = 1'b0;                end",
    ),
    dict(
        id="M09", file="i2c_bit_ctrl.sv", name="prescale_off_by_one",
        expect="P5: SCL high/low time no longer matches the divider",
        old="cnt    <= prescale;",
        new="cnt    <= prescale - 16'd1;",
    ),
    dict(
        id="M10", file="i2c_bit_ctrl.sv", name="drop_input_synchroniser",
        expect="nothing in simulation: a known equivalent mutant (see docs)",
        old="scl_s    <= scl_sync[1];",
        new="scl_s    <= scl_i;",
    ),
    dict(
        id="M11", file="i2c_bit_ctrl.sv", name="start_setup_phase_removed",
        expect="P1: START edge produced while SCL is still low",
        old="ST_START_B: begin nscl = 1'b1; nsda = 1'b1;                end",
        new="ST_START_B: begin nscl = 1'b0; nsda = 1'b1;                end",
    ),

    # ---------------- byte engine: shifting and sequencing -----------------
    dict(
        id="M12", file="i2c_byte_ctrl.sv", name="transmit_lsb_first",
        expect="scoreboard: every transmitted byte is wrong",
        old="assign core_txd = (state == B_ACK) ? ack_in : sr[7];",
        new="assign core_txd = (state == B_ACK) ? ack_in : sr[0];",
    ),
    dict(
        id="M13", file="i2c_byte_ctrl.sv", name="write_only_seven_bits",
        expect="P1/scoreboard: byte framing breaks",
        old="""            if (dcnt == 3'd0) begin
              core_cmd <= BIT_CMD_READ;  // 9th bit: sample the slave's ACK""",
        new="""            if (dcnt == 3'd1) begin
              core_cmd <= BIT_CMD_READ;  // 9th bit: sample the slave's ACK""",
    ),
    dict(
        id="M14", file="i2c_byte_ctrl.sv", name="rxack_inverted",
        expect="nack_addr/nack_data: STATUS.RXACK reports the wrong level",
        old="if (write) ack_out <= core_rxd;",
        new="if (write) ack_out <= ~core_rxd;",
    ),
    dict(
        id="M15", file="i2c_byte_ctrl.sv", name="load_only_on_start",
        expect="scoreboard: continuation bytes send stale data",
        old="wire ld = ena & ~i2c_al & (state == B_IDLE) & go & (start | write);",
        new="wire ld = ena & ~i2c_al & (state == B_IDLE) & go & (start);",
    ),
    dict(
        id="M16", file="i2c_byte_ctrl.sv", name="no_stop_after_byte",
        expect="P4/bus_busy: the STOP requested with the byte never happens",
        old="""            if (stop) begin
              core_cmd <= BIT_CMD_STOP;
              state    <= B_STOP;
            end else begin
              core_cmd <= BIT_CMD_NOP;
              state    <= B_IDLE;
              cmd_ack  <= 1'b1;
            end""",
        new="""            begin
              core_cmd <= BIT_CMD_NOP;
              state    <= B_IDLE;
              cmd_ack  <= 1'b1;
            end""",
    ),
    dict(
        id="M17", file="i2c_byte_ctrl.sv", name="read_never_shifts",
        expect="scoreboard: received bytes are garbage",
        old="""          if (core_ack) begin
            shift <= 1'b1;
            if (dcnt == 3'd0) begin""",
        new="""          if (core_ack) begin
            shift <= 1'b0;
            if (dcnt == 3'd0) begin""",
    ),
    dict(
        id="M18", file="i2c_byte_ctrl.sv", name="ack_bit_not_driven",
        expect="read bursts: the slave sees NACK and stops early",
        old="assign core_txd = (state == B_ACK) ? ack_in : sr[7];",
        new="assign core_txd = (state == B_ACK) ? 1'b1 : sr[7];",
    ),

    # ---------------- CSR block ------------------------------------------
    dict(
        id="M19", file="i2c_master.sv", name="cmd_accepted_during_transfer",
        expect="csr: a CMD write mid transfer corrupts the running command",
        old="wire cmd_write = wr_en & (paddr == ADDR_CMD) & ctrl_en & ~tip;",
        new="wire cmd_write = wr_en & (paddr == ADDR_CMD) & ctrl_en;",
    ),
    dict(
        id="M20", file="i2c_master.sv", name="cmd_accepted_while_disabled",
        expect="csr: CMD is honoured even with CTRL.EN low",
        old="wire cmd_write = wr_en & (paddr == ADDR_CMD) & ctrl_en & ~tip;",
        new="wire cmd_write = wr_en & (paddr == ADDR_CMD) & ~tip;",
    ),
    dict(
        id="M21", file="i2c_master.sv", name="al_flag_not_sticky",
        expect="arb_lost: STATUS.AL is lost before software can read it",
        old="else if (al_pulse)                           st_al <= 1'b1;",
        new="else if (al_pulse)                           st_al <= 1'b0;",
    ),
    dict(
        id="M22", file="i2c_master.sv", name="iack_does_not_clear_if",
        expect="irq: the interrupt cannot be acknowledged",
        old="else if (iack)             st_if <= 1'b0;",
        new="else if (iack)             st_if <= 1'b1;",
    ),
    dict(
        id="M23", file="i2c_master.sv", name="pslverr_tied_low",
        expect="csr: an unmapped access no longer reports an error",
        old="assign pslverr = access & ~addr_valid;",
        new="assign pslverr = 1'b0;",
    ),
    dict(
        id="M24", file="i2c_master.sv", name="tip_always_low",
        expect="csr: TIP never reports a transfer in progress",
        old="wire       tip = cmd_sta | cmd_sto | cmd_rd | cmd_wr;",
        new="wire       tip = 1'b0;",
    ),
    dict(
        id="M25", file="i2c_master.sv", name="command_bits_never_cleared",
        expect="the command re-triggers forever after it completes",
        old="""    end else if (done | al_pulse) begin
      cmd_sta <= 1'b0;
      cmd_sto <= 1'b0;
      cmd_rd  <= 1'b0;
      cmd_wr  <= 1'b0;
    end""",
        new="""    end else if (1'b0) begin
      cmd_sta <= 1'b0;
      cmd_sto <= 1'b0;
      cmd_rd  <= 1'b0;
      cmd_wr  <= 1'b0;
    end""",
    ),
    dict(
        id="M26", file="i2c_master.sv", name="disable_does_not_abort",
        expect="disable_mid: a disabled core keeps driving the bus",
        old="""    end else if (!ctrl_en) begin
      // disabling the core aborts whatever was pending
      cmd_sta <= 1'b0;
      cmd_sto <= 1'b0;
      cmd_rd  <= 1'b0;
      cmd_wr  <= 1'b0;
    end""",
        new="""    end else if (1'b0) begin
      // disabling the core aborts whatever was pending
      cmd_sta <= 1'b0;
      cmd_sto <= 1'b0;
      cmd_rd  <= 1'b0;
      cmd_wr  <= 1'b0;
    end""",
    ),
]
