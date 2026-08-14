# MutantHunt-I2C

**An I2C master, and a verification environment that proves the testbench
itself works.**

![CI](../../actions/workflows/ci.yml/badge.svg)

Most verification repos show a passing regression. A passing regression only
proves that the tests did not fail. It does not prove they *would* have
failed if the design were broken — and neither does coverage, which records
that stimulus reached a state, not that anything was watching.

So this project answers the second question too. 38 realistic single point
bugs are injected into the RTL, one at a time, and the suite has to catch
them — and where it cannot, the reason is proved rather than excused.

| | |
|---|---|
| DUT | I2C master: APB4-lite CSRs + byte sequencer + bit engine (779 lines RTL) |
| Environment | driver, wire monitor, reference model, scoreboard, coverage (2.4k lines) |
| Tests | 14 (13 portable + 1 constrained random) |
| Checks per regression | **649** |
| Functional coverage | **31/31 bins** |
| Protocol checking | 7 wire level rules + 17 bound SystemVerilog assertions |
| **Mutation score** | **36/38 killed (94%)** — both survivors characterised, see below |
| Regression runtime | **1.0 s** |
| Tools | Icarus Verilog + Python (portable, runs in CI); Vivado XSim / Questa for SVA and covergroups |

---

## Quick start

Everything below runs with open source tools only — `iverilog` and
`python3`, nothing else.

```bash
make regress     # 13 tests, 649 checks, merged functional coverage
```

```bash
make mutants     # inject 38 RTL bugs and hunt for testbench holes
```

```bash
make waves TEST=arb_lost     # same test with a VCD, opened in GTKWave
```

<details>
<summary>Ubuntu/WSL setup</summary>

```bash
sudo apt install iverilog gtkwave python3
```
</details>

---

## How the checking is layered

A test passes only when three independent views of the same transfer agree.
A bug has to fool all three, in the same direction, to survive.

```mermaid
flowchart LR
    T[test<br/>tb/tests] --> API[driver<br/>i2c_reg_api]
    API -->|APB| DUT[i2c_master<br/>DUT]
    DUT <-->|SCL / SDA| BUS(( open drain bus ))
    BUS <--> SLV[reference model<br/>i2c_slave_model]
    BUS --> MON[wire monitor<br/>+ protocol rules]
    OTH[second master] <--> BUS
    API -->|intent| SB[scoreboard]
    MON -->|observed| SB
    SLV -->|memory audit| SB
    MON --> COV[coverage]
    API --> COV
    SVA[bound SVA<br/>XSim tier] -.->|white box| DUT
```

- **Driver** (`i2c_reg_api.sv`) is the firmware: every CSR sequence is
  written once, so tests read like driver code.
- **Monitor** (`i2c_monitor.sv`) sees nothing but SCL and SDA, exactly like
  a bus analyser, and enforces the I2C rules independently of the DUT.
- **Reference model** (`i2c_slave_model.sv`) is a behavioural EEPROM with
  injectable NACKs and clock stretching.
- **Scoreboard** compares intent against wire, byte by byte, including the
  ACK bit and direction, then audits the model's memory.

---

## The bug this found

While bringing the environment up, the wire monitor flagged a spurious
START condition. The cause was a real RTL defect, not a testbench artifact:

> The byte sequencer loaded its shift register through a **registered**
> load enable, so the new byte arrived one clock *after* the WRITE command
> was issued to the bit engine. If the bit engine's phase tick fell in that
> one cycle gap, it drove the *previous* byte's MSB and then changed SDA
> **exactly on the SCL rising edge** — a protocol violation that looks like
> a spurious START to every other device on the bus.

It only shows when two consecutive bytes differ in bit 7, which is why the
smoke test passed and the fix is a one line change ([`i2c_byte_ctrl.sv`](rtl/i2c_byte_ctrl.sv)):

```systemverilog
// the load must land on the same clock edge that issues the command
wire ld = ena & ~i2c_al & (state == B_IDLE) & go & (start | write);
```

Mutant **M15** reintroduces that class of defect permanently, so the
regression can never lose the ability to catch it again.

---

## Mutation testing

```
$ make mutants
catalog ok: 38 mutants apply cleanly
hunting 38 mutants over 13 tests (4 jobs)

  [kill] M01 ignore_clock_stretching          clock_stretch     0.9s
  [kill] M02 sample_read_bit_too_late         smoke             0.7s
  ...
  [LIVE] M31 write_ack_one_phase_early        -                12.3s
  [LIVE] M32 read_sample_one_phase_early      -                10.0s

mutation score: 36/38 killed (94%)
```

**The first run scored 21/26.** Each of the five survivors was a genuine
hole, and each was closed by adding a checker or a test — never by deleting
the mutant:

| survivor | hole it exposed | what was added |
|---|---|---|
| foreign STOP not detected | arbitration was only ever lost one way | new `foreign_stop` test: a second master ends the transfer during a read bit |
| STOP never released SCL | nothing checked a transfer actually *ended* | `check_bus_released()` + monitor rule P7 |
| STOP after byte not issued | same hole, other side | same |
| START setup phase removed | START was legal looking but had half the setup time | monitor rule P6 (condition setup timing) |
| CMD accepted while disabled | a redundant gate — except on one unguarded path | AL must survive a CMD write made while disabled |

### The 26/26 was flattering

Those 26 mutants are mostly *coarse*: tie a signal off, invert it, swap two
expressions. A suite that kills all of them has proved less than the score
suggests. So a second wave of twelve **subtle** mutants was added — change a
range bound by one, move an action one phase earlier, widen a condition
slightly. Each leaves the design working for the common case.

**Six of the twelve survived**, and five were real holes:

| survivor | hole it exposed | what was added |
|---|---|---|
| M27 stretch compensation off by one | the SCL timing check allowed one whole PCLK of slack — exactly the error size | tolerance tightened to zero; both edges are PCLK-registered, so the check can be exact |
| M30 no SDA check during START | the only arbitration test collided on a *data* bit, so the check over the START phases was untested | `steal_during_start()`: a second master takes SDA inside the setup window and gives it back before the first data bit, so the START check is the only thing that can catch it |
| M34 RXACK captured after a read | nothing ever read STATUS.RXACK after a read transfer | check that RXACK still reports the last byte the *master* sent |
| M37 TIP excludes STOP | TIP was only ever checked on a START+WRITE, leaving a term free to go missing | `issue_check_tip()`, run against START-only and STOP-only commands |
| M36, M38 (AL flag handling) | killed by the existing arbitration test once it was extended | — |

The remaining two are **not** holes, and the difference is proved rather
than asserted — see below.

### Proving a survivor is unkillable

The DUT reaches the world through two pins. `scripts/equiv.py` runs a test
against clean and mutated RTL, dumps both, and compares the pin transitions:

```
$ python3 scripts/equiv.py M31 M32

=== M31 write_ack_one_phase_early
    write_read     dut_scl_oen   DIFFERS at transition 190: ref (98690000, '1') vs mutant (98490000, '1')
    -> observable: this survivor is a testbench hole

=== M32 read_sample_one_phase_early
    write_read     dut_scl_oen   identical (439 transitions)
    random         dut_scl_oen   identical (1047 transitions)
    -> unobservable at the pins over these tests: equivalent mutant
```

- **M32** samples the read bit one phase early. Both sample points sit
  inside the SCL-high window, where I2C requires the data to be stable, so
  no legal stimulus can separate them. A genuine equivalent mutant.
- **M31** *is* observable — it pulls everything after it one phase earlier.
  But it only shows up at a byte boundary, and there the gap is normally
  paced by software polling STATUS, so the wire-level monitor cannot demand
  a fixed duration of it without failing on legal traffic. The contract
  belongs white-box, and is stated as the bound assertion
  `a_ack_only_on_last_phase` in the XSim tier. Injecting M31 there produces
  **49 assertion failures in `smoke` and 149 in `write_read`**, so it is
  killed — just not by the portable tier, which cannot compile concurrent
  assertions.

Checking that claim found a bug worth more than the claim itself: the XSim
runner counted assertion failures by matching `Assertion|assert`, but XSim
renders `$error` as `Error: …` — so every failure counted as zero, and the
verdict came only from the testbench's own result line. **The assertion tier
was reporting green without being able to fail.** Fixed, and the whole suite
still passes 14/14 with the stricter check.

Reporting 36/38 with both survivors characterised is worth more than a
100% that was never pushed on.

Full methodology, catalog and honest caveats (including an equivalent
mutant discussion and one mutant that dies for the wrong reason) in
[docs/MUTATION.md](docs/MUTATION.md).

---

## Two tiers, one environment

| | portable tier | XSim / Questa tier |
|---|---|---|
| runs on | Icarus Verilog, any machine, CI | Vivado XSim (also Questa) |
| stimulus | directed + seeded pseudo random | adds a constrained random class |
| checking | scoreboard + 7 wire level protocol rules | adds 16 bound SVA |
| coverage | 31 explicit bins, merged across the regression | the same sampling points also feed covergroups |

The second tier is additive: same RTL, same tests, same driver, enabled by
`-d SV_COVERGROUPS -d SV_RANDOM`. Nothing is maintained twice.

```powershell
.\scripts\run_xsim.ps1              # 14/14 tests, assertions active
```

Why two tiers: Icarus cannot compile classes, covergroups or concurrent
assertions, and XSim is not installable in CI. Rather than pick one, the
environment is written in the common subset and the simulator specific
parts are guarded — so a reviewer with no license can still run and
reproduce every number above.

---

## Layout

```
rtl/          i2c_pkg, i2c_bit_ctrl, i2c_byte_ctrl, i2c_master
tb/           tb_log, apb_master_bfm, i2c_slave_model, i2c_other_master,
              i2c_monitor, i2c_coverage, i2c_scoreboard, i2c_reg_api, tb_top
tb/tests/     i2c_tests.svh   -- the suite, one task per test
sva/          i2c_sva.sv      -- bound assertions (XSim/Questa tier)
mutants/      catalog.py      -- the 26 injected defects
scripts/      regress.py, mutate.py, run_xsim.ps1
docs/         SPEC.md, VPLAN.md, MUTATION.md
```

## Documentation

- [docs/SPEC.md](docs/SPEC.md) — register map, bus engine phases, timing
  formula, and the assumptions the design makes.
- [docs/VPLAN.md](docs/VPLAN.md) — verification plan: feature to test
  traceability, checker inventory, coverage model, and what is *not*
  covered.
- [docs/MUTATION.md](docs/MUTATION.md) — how the testbench is qualified.

## Make targets

| target | what it does |
|---|---|
| `make` | build the simulation |
| `make run TEST=smoke` | one test (`SEED=`, `VERB=0..3`, `WAVES=1`) |
| `make regress` | the whole suite + merged coverage |
| `make mutants` | the mutation campaign |
| `make waves TEST=x` | run with a VCD and open GTKWave |
| `make lint` | elaborate DUT and environment with warnings on |

## License

MIT — see [LICENSE](LICENSE).
