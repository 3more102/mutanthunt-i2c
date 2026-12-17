# Mutation campaign — qualifying the testbench

## Why

A green regression proves the tests did not fail.  It does not prove they
would have failed if the design were broken.  Coverage does not close that
gap either: coverage records that stimulus reached a state, not that a
checker was watching.

So the testbench is qualified the same way the design is: by breaking
things on purpose.  26 realistic single point defects are injected into
the RTL, one at a time, and the whole suite is re-run against each.  A
mutant that **survives** is a hole in the verification, not a curiosity.

## How it works

`mutants/catalog.py` holds the defects as exact text substitutions.  Each
`old` string must appear **exactly once** in its file, so the catalog
fails loudly if the RTL is refactored underneath it instead of quietly
testing nothing (`make mutants` starts with that check).

For each mutant `scripts/mutate.py`:

1. copies `rtl/` into a private work directory and applies the defect,
2. rebuilds against the unmodified testbench,
3. runs tests in a fixed order until one fails (early exit),
4. records which test killed it, or reports it as a survivor only when every
   selected test returned a valid PASS.

Only an explicit FAIL from the requested test counts as a kill. A missing,
unmatched or contradictory verdict, simulator process error, or harness
timeout is not evidence of detection. The driver continues after such an
outcome to look for a confirmed failure; if none occurs the mutant is
inconclusive. Build failures and inconclusive mutants remain in the score
denominator and cause a nonzero campaign exit. A testbench watchdog that
reports an explicit FAIL is still a valid kill.

Runaway mutants cannot hang the campaign: the driver times out waiting for
STATUS.IF, the testbench has a 20 ms watchdog, and the harness has a
subprocess timeout on top.

```bash
make mutants                       # full campaign, ~9 s
python3 scripts/mutate.py --check  # only validate the catalog
python3 scripts/mutate.py --only M09 --all-tests
```

## Result

```
mutation score: 36/38 killed (94%)
```

The catalog is in two waves.  **M01-M26** are coarse defects — tie a signal
off, invert it, swap two expressions — and the suite kills all of them.
**M27-M38** are deliberately subtle: a range bound moved by one, an action
brought one phase earlier, a condition widened slightly.  Six of those
twelve survived their first run.  Five were real holes and were closed;
the remaining two are analysed under *Honest notes*.

| id | injected defect | first killed by |
|----|-----------------|-----------------|
| M01 | clock stretching ignored | `clock_stretch` |
| M02 | read bit sampled one phase too late | `smoke` |
| M03 | arbitration detection removed | `arb_lost` |
| M04 | foreign STOP not detected | `foreign_stop` |
| M05 | BUSY never clears | `smoke` |
| M06 | START/STOP conditions swapped | `bus_busy` |
| M07 | no SDA check during write bits | `arb_lost` |
| M08 | STOP does not release SCL | `smoke` |
| M09 | prescale counter off by one | `smoke` |
| M10 | input synchroniser stage removed | `smoke` |
| M11 | START setup phase removed | `smoke` |
| M12 | transmit LSB first | `smoke` |
| M13 | only 7 bits written | `smoke` |
| M14 | RXACK inverted | `smoke` |
| M15 | shift register loaded only on START | `smoke` |
| M16 | STOP after a byte never issued | `smoke` |
| M17 | receive path never shifts | `smoke` |
| M18 | ACK bit not driven after a read | `write_read` |
| M19 | CMD accepted during a transfer | `csr` |
| M20 | CMD accepted while disabled | `arb_lost` |
| M21 | AL flag not sticky | `arb_lost` |
| M22 | IACK does not clear IF | `smoke` |
| M23 | PSLVERR tied low | `csr` |
| M24 | TIP always low | `csr` |
| M25 | command bits never cleared | `smoke` |
| M26 | disable does not abort the transfer | `disable_mid` |
| M27 | stretch compensation off by one stage | `smoke` |
| M28 | our own STOP counted as a foreign one | `smoke` |
| M29 | AL latched sticky inside the bit engine | `arb_lost` |
| M30 | no SDA check during the START setup | `arb_lost` |
| M31 | write bit acknowledged one phase early | **survives** (see notes) |
| M32 | read bit sampled one phase early | **survives** (equivalent) |
| M33 | byte after a repeated START is 7 bits | `smoke` |
| M34 | RXACK overwritten during a read | `write_read` |
| M35 | `go` ignores the completion pulse | `smoke` |
| M36 | AL cleared by any CMD write | `arb_lost` |
| M37 | TIP does not cover STOP-only commands | `csr` |
| M38 | CMD bits not cleared on arbitration loss | `arb_lost` |

Machine readable results land in `results/mutation.md`.

## What the campaign changed

The first run scored **21/26**.  Every survivor was a real gap, and each
one was closed by adding a checker or a test — not by deleting the mutant:

| survivor | the hole it exposed | what was added |
|---|---|---|
| M04 foreign STOP not detected | arbitration was only ever lost through the "SDA readback" path; the "someone else ended the transfer" path was never exercised | new test `foreign_stop`: a second master fakes a STOP during a read bit, where the DUT is not driving SDA and can only notice by decoding the wire |
| M08 STOP does not release SCL | nothing checked that a transfer actually *ended*; a STOP that never appeared on the wire looked identical to success | `check_bus_released()` after every full transfer (STATUS.BUSY is derived from the wire) plus monitor rule **P7** |
| M16 STOP after a byte never issued | same hole, from the byte sequencer side | same two checks |
| M11 START setup phase removed | the START condition was still generated, just with half the setup time — legal looking, and no checker measured it | monitor rule **P6**: SCL must have been high for two full phases before SDA moves |
| M20 CMD accepted while disabled | the `& ctrl_en` term is redundant against the `!ctrl_en` priority branch — *except* on the AL clear path, which lives in a different always block | `arb_lost` now disables the core, writes CMD.STA, and checks STATUS.AL survived |

That is the point of the exercise: five defects that a 100% covered,
fully passing suite would have shipped.

### The second wave

A perfect score against coarse mutants is weak evidence, so twelve subtle
ones were added afterwards.  **Six survived**, and five of those were
genuine holes:

| survivor | the hole it exposed | what was added |
|---|---|---|
| M27 stretch compensation off by one | the P5 timing rule allowed a tolerance of one whole PCLK — and the mutation's error is exactly one PCLK, so it landed on the boundary and slipped through the `>` comparison | tolerance set to **zero**.  Both SCL edges come from a register clocked on PCLK, so a correct design lands on an exact multiple and the check never needed slack |
| M30 no SDA check during the START setup | the arbitration test synchronises on the DUT's own SDA fall, so it can only collide on a *data* bit; the check covering the START phases was never exercised.  A naive test still fails to isolate it — hold SDA past the first data bit and the ordinary data-bit check catches it instead | `steal_during_start()`: take SDA inside the setup window and release it while the DUT is itself driving SDA low, so the theft leaves no trace afterwards and the START check is the only thing that can notice |
| M34 RXACK captured after a read | RXACK was only ever read after a write.  During a read the master drives the ACK bit itself, so the flag must not move | read back a byte of `0xFF` and assert RXACK still reports the last transmitted byte |
| M37 TIP does not cover STOP-only | TIP was checked once, on a START+WRITE, which leaves any single term free to go missing | `issue_check_tip()` brackets a command with TIP high/low assertions and is run against START-only and STOP-only |
| M36 / M38 AL flag handling | reachable once `arb_lost` was extended for M30 | — |

## Honest notes

- **Early exit** means the table shows the *first* test that killed each
  mutant, not every test that would.  `--all-tests` runs the full suite
  per mutant.
- **M10 is killed for the wrong reason.**  Removing a synchroniser stage
  is a CDC defect, and simulation cannot see metastability.  It dies here
  because the stretch detector deliberately delays `scl_oen` to match the
  synchroniser depth, so removing a stage lengthens tLOW by 40 ns and
  trips the P5 timing rule.  Real CDC intent needs lint or formal.
- **Equivalent mutants** are the standard hazard of this technique: a
  mutation that cannot change observable behaviour can never be killed and
  will drag the score down forever.  M20 was nearly one — it only became
  killable because of a second, unguarded write path.  The catalog is kept
  small and deliberate rather than auto-generated, which keeps this rare
  and reviewable.

- **The two survivors are told apart mechanically, not by argument.**
  `scripts/equiv.py` builds the clean and mutated RTL, runs the same tests
  against both with `+WAVES`, and compares the transition list of the DUT's
  two output pins.  Everything a testbench can observe is a function of
  those waveforms, so if they match, no wire-level check could have
  separated the designs:

  ```bash
  python3 scripts/equiv.py M31 M32
  ```

  - **M32 — read bit sampled one phase early: genuinely equivalent.**  Pin
    waveforms are identical across `smoke`, `write_read`, `clock_stretch`,
    `prescale` and `random` (1047 SCL transitions in `random` alone).  Both
    sample points lie inside the SCL-high window, where I2C requires SDA to
    be stable, so no *legal* stimulus can separate them.  Killing it would
    mean writing a slave that violates the protocol.

  - **M31 — write bit acknowledged one phase early: observable, but not
    from the wire.**  The pins *do* differ: everything after the first read
    shifts 200 ns (one phase) earlier.  The shift lands at a byte boundary,
    and that gap is normally paced by software polling STATUS, so the
    monitor cannot demand a fixed duration of it without failing on legal
    traffic.  The contract belongs white-box instead, and is stated as
    `a_ack_only_on_last_phase` in [`sva/i2c_sva.sv`](../sva/i2c_sva.sv):
    `cmd_ack` may only pulse out of the final phase of a command.  That
    assertion lives in the XSim tier, which is why the Icarus campaign
    reports M31 live regardless.

    **Measured, not asserted.**  With M31 applied to
    `rtl/i2c_bit_ctrl.sv`, XSim reports 49 assertion failures in `smoke`
    and 149 in `write_read`, and both tests fail:

    ```
      [FAIL] smoke          49 assertion failure(s)
             Error: BIT: cmd_ack pulsed before the command's last phase
      [FAIL] write_read     149 assertion failure(s)
    ```

    With the mutant removed, all 14 XSim tests pass and all 17 assertions
    hold.  So M31 is killed in the XSim tier and survives only in the
    portable Icarus tier, which cannot compile concurrent assertions.

    Checking this turned up a bug in the tier itself, which is the more
    useful finding.  `run_xsim.ps1` counted assertion failures by matching
    `Assertion|assert`, but XSim renders `$error` as `Error: <message>` —
    the word never appears.  Every real failure counted as zero, and the
    verdict came only from the testbench's own `TEST_RESULT` line, so the
    tier printed `[ok]` for a design violating its assertions on almost
    every bit.  Both halves are fixed: failures are matched on `^Error:`,
    and any non-zero count now fails the test.  **The assertion tier was
    reporting green without ever being able to fail.**

  Note what `equiv.py` does and does not prove.  "Identical over these
  tests" is strong evidence, not a theorem — a stimulus nobody has written
  might still separate them.  The tool reports it as exactly that.
- The score is only meaningful for the defects in the catalog.  It says
  nothing about bug classes nobody thought to inject.
