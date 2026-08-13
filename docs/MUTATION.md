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
4. records which test killed it, or reports it as a survivor.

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
mutation score: 26/26 killed (100%)
```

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
- The score is only meaningful for the defects in the catalog.  It says
  nothing about bug classes nobody thought to inject.
