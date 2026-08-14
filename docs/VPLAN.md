# Verification plan

## 1. What is being verified, and how it is judged

The DUT is an I2C master (see [SPEC.md](SPEC.md)).  A test only passes when
**three independent views agree**:

| view | source | what it proves |
|---|---|---|
| intent | `tb/i2c_reg_api.sv` — the driver, i.e. "the firmware" | what software asked the DUT to do |
| wire | `tb/i2c_monitor.sv` — passive bus decoder | what actually happened on SCL/SDA |
| model | `tb/i2c_slave_model.sv` — behavioural EEPROM | what a real slave made of it |

The scoreboard compares intent against wire byte by byte, including the ACK
bit and the transfer direction; it separately compares every byte the DUT
reported in RXR against the byte the monitor saw, and every read against
the reference model's memory.  A byte that reaches the bus but was never
requested — or vice versa — fails the end of test drain check.

Because the monitor never looks inside the DUT, a bug has to fool the
driver, the wire decoder and the reference model in the same direction to
go unnoticed.

## 2. Checkers

### Wire level protocol rules (`i2c_monitor.sv`, all simulators)

| id | rule |
|----|------|
| P1 | START/STOP may only appear on a byte boundary, never inside a byte |
| P2 | every byte is 8 data bits followed by exactly one ACK bit |
| P3 | after a NACK the master must issue STOP or a repeated START |
| P4 | both lines must be released shortly after a STOP |
| P5 | tHIGH/tLOW must match the programmed prescaler (2 and 3 phases) |
| P6 | START/STOP need two full phases of SCL-high setup before SDA moves |
| P7 | no transfer may still be open when a test ends |

### White box assertions (`sva/i2c_sva.sv`, XSim/Questa tier)

16 concurrent assertions bound into the RTL, covering what the wire cannot
show: APB setup/access phasing and signal stability, `PREADY`, CMD accepted
only when idle, the TIP definition, IF/AL latching, `irq == IF & IEN`,
command bits cleared on completion, open drain discipline, SDA stability
while SCL is high, legal FSM states, `cmd_ack` only after a real command,
the phase clock frozen while a slave stretches, and the bus released on
both arbitration loss and disable.

## 3. Feature to test traceability

| # | feature | tests | checked by |
|---|---------|-------|------------|
| F1 | CSR reset values, RW/RO behaviour | `csr` | scoreboard, direct readback |
| F2 | PSLVERR on unmapped addresses | `csr` | `apb_slverr`, direct check |
| F3 | CMD ignored while EN = 0 | `csr`, `arb_lost` | direct readback, AL side effect |
| F4 | CMD ignored while TIP = 1 | `csr` | direct readback, `a_cmd_write_needs_idle` |
| F5 | single byte write | `smoke`, `write_read` | scoreboard, model memory |
| F6 | multi byte burst write | `write_read`, `random` | scoreboard, model memory |
| F7 | read with repeated START | `write_read`, `random` | scoreboard, `read_acked_by_master` |
| F8 | master NACK on the last read byte | `write_read` | P3, `read_nacked_by_master` |
| F9 | slave NACKs the address | `nack_addr` | RXACK check, P3 |
| F10 | slave NACKs a data byte | `nack_data` | RXACK check, model memory |
| F11 | clock stretching | `clock_stretch` | data integrity, stretch counters, `a_stretch_freezes_engine` |
| F12 | arbitration loss to another master | `arb_lost` | AL check, bus release, P1 (expected) |
| F13 | foreign STOP during a read | `foreign_stop` | AL check, BUSY check |
| F14 | BUSY tracks foreign traffic | `bus_busy` | STATUS checks |
| F15 | SCL frequency follows PRESCALE | `prescale` | P5 at 3 divider settings |
| F16 | abort by clearing EN mid transfer | `disable_mid` | bus release, TIP check, `a_disabled_releases_bus` |
| F17 | interrupt flag and masking | `irq` | irq pin, IF checks, `a_irq_definition` |
| F18 | recovery after every error path | `nack_addr`, `arb_lost`, `foreign_stop`, `disable_mid` | a normal transfer must succeed afterwards |
| F19 | randomised mixed traffic | `random`, `random_sv` | scoreboard, model memory |

## 4. Functional coverage

31 bins, sampled at the driver, the monitor and the CSR layer, reported
per test and merged across the regression (`results/regression.md`).  The
same sampling points feed real covergroups on the XSim tier
(`-d SV_COVERGROUPS`), so nothing has to be maintained twice.

Groups: direction, address ACK/NACK, data ACK/NACK, master ACK/NACK on
reads, burst length (1 / 2 / 3+), repeated START, STOP-only command,
clock stretching, arbitration lost, prescale range (min / mid / slow),
command encodings, mid-transfer disable, PSLVERR, write to a read-only
register, IRQ asserted, BUSY/TIP observed, and byte values (0x00 / 0xFF /
other).

**Closure: 31/31 bins.**  Bins are counted as covered only when a test
actually hit them; the report lists misses by name.

## 5. How the plan itself is qualified

Coverage says the stimulus reached a state.  It does not say a checker
would have noticed if the state was wrong.  That question is answered by
the mutation campaign in [MUTATION.md](MUTATION.md): 26 realistic single
point defects are injected into the RTL one at a time, and the suite must
fail for every one of them.

The two are complementary and both are gates in CI:

```
coverage 31/31   →  the stimulus is complete
mutation 36/38   →  the checking is complete (2 survivors characterised)
```

## 6. Not covered

- 10 bit addressing and general call — not implemented in the DUT.
- Metastability itself: a zero delay simulation cannot show that the
  synchroniser is needed.  Removing it (mutant M10) is caught, but only
  because it also breaks the matched delay the stretch detector relies on —
  a timing argument, not a CDC one.  Proving the CDC intent needs lint or
  formal, not simulation.
- Real pad/bus electrical behaviour (rise times, bus capacitance).
- Multi master beyond a single aggressor: no full second master model.
