#!/usr/bin/env python3
"""
Equivalent mutant checker.

A surviving mutant is normally a hole in the testbench.  Occasionally it is
not a bug at all: the injected change is unobservable, so no test could ever
catch it and adding one would be dishonest.  Claiming that by hand is weak,
so this proves it mechanically.

The DUT reaches the outside world through exactly two pins, `dut_scl_oen`
and `dut_sda_oen` (the open drain outputs; the `*_o` sides are tied low).
Everything a testbench can observe about the design is some function of
those two waveforms.  So: run a test against the clean RTL and against the
mutated RTL, dump both, and compare the pin transitions.

  identical  -> the mutant is unobservable at the pins for that stimulus,
                and no wire level check could distinguish it
  different  -> the mutant IS observable and a surviving mutant means the
                testbench is genuinely missing a check

    python3 scripts/equiv.py M31 M32
    python3 scripts/equiv.py M31 --tests smoke write_read clock_stretch

Note the direction of proof.  "Identical over these tests" is evidence, not
a theorem: a stimulus nobody has written might still separate them.  It is
reported as what it is.
"""

import argparse
import importlib.util
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

from regress import build, discover_tests  # noqa: E402

PINS = ("dut_scl_oen", "dut_sda_oen")

# Enough stimulus variety to exercise every phase of the bit engine.
DEFAULT_TESTS = ["smoke", "write_read", "clock_stretch", "prescale", "random"]


def load_catalog():
    spec = importlib.util.spec_from_file_location(
        "catalog", ROOT / "mutants" / "catalog.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return {m["id"]: m for m in mod.MUTANTS}


def parse_vcd_pins(path, pins):
    """Return {signal: [(time, value), ...]} for the named top level scalars."""
    code_of = {}
    series = {p: [] for p in pins}
    now = 0
    in_defs = True

    with open(path, "r", errors="replace") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            if in_defs:
                if line.startswith("$var"):
                    # $var wire 1 ! dut_scl_oen $end
                    parts = line.split()
                    if len(parts) >= 5:
                        code, name = parts[3], parts[4]
                        if name in pins and name not in code_of.values():
                            code_of[code] = name
                elif line.startswith("$enddefinitions"):
                    in_defs = False
                continue

            if line[0] == "#":
                now = int(line[1:])
            elif line[0] in "01xzXZ":
                code = line[1:]
                name = code_of.get(code)
                if name:
                    series[name].append((now, line[0]))
    return series


def run_wave(build_dir, results_dir, test):
    sim = ROOT / build_dir / "sim.vvp"
    out = ROOT / results_dir
    out.mkdir(parents=True, exist_ok=True)
    cmd = ["vvp", str(sim), f"+TEST={test}", "+SEED=1", "+VERB=0",
           "+WAVES", f"+RESULTS={results_dir}"]
    subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=900)
    return out / f"{test}.vcd"


def prepare_mutant(mut, work):
    if work.exists():
        shutil.rmtree(work)
    shutil.copytree(ROOT / "rtl", work)
    target = work / mut["file"]
    src = target.read_text()
    if src.count(mut["old"]) != 1:
        raise SystemExit(f"{mut['id']}: anchor does not appear exactly once")
    target.write_text(src.replace(mut["old"], mut["new"]))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("mutants", nargs="+")
    ap.add_argument("--tests", nargs="*", default=None)
    args = ap.parse_args()

    catalog = load_catalog()
    available = discover_tests()
    tests = args.tests or [t for t in DEFAULT_TESTS if t in available]

    print(f"comparing DUT pin waveforms over {len(tests)} tests: "
          f"{', '.join(tests)}\n")

    if not build(rtl_dir="rtl", build_dir="build_equiv_ref"):
        raise SystemExit("reference build failed")
    ref_waves = {t: parse_vcd_pins(run_wave("build_equiv_ref",
                                            "results/equiv_ref", t), PINS)
                 for t in tests}

    rc = 0
    for mid in args.mutants:
        if mid not in catalog:
            raise SystemExit(f"unknown mutant {mid}")
        mut = catalog[mid]
        work = ROOT / "mutants" / "equiv_work"
        prepare_mutant(mut, work)

        bdir = f"build_equiv_{mid}"
        if not build(rtl_dir=str(work.relative_to(ROOT)), build_dir=bdir):
            raise SystemExit(f"{mid}: build failed")

        print(f"=== {mid} {mut['name']}")
        all_same = True
        for t in tests:
            mut_wave = parse_vcd_pins(
                run_wave(bdir, f"results/equiv_{mid}", t), PINS)
            for pin in PINS:
                a, b = ref_waves[t].get(pin, []), mut_wave.get(pin, [])
                if a == b:
                    print(f"    {t:<14} {pin:<13} identical "
                          f"({len(a)} transitions)")
                else:
                    all_same = False
                    first = next((i for i, (x, y) in
                                  enumerate(zip(a, b)) if x != y), min(len(a),
                                                                       len(b)))
                    ta = a[first] if first < len(a) else "(end)"
                    tb = b[first] if first < len(b) else "(end)"
                    print(f"    {t:<14} {pin:<13} DIFFERS at transition "
                          f"{first}: ref {ta} vs mutant {tb}")
        if all_same:
            print(f"    -> unobservable at the pins over these tests: "
                  f"equivalent mutant\n")
        else:
            rc = 1
            print(f"    -> observable: this survivor is a testbench hole\n")

        shutil.rmtree(ROOT / bdir, ignore_errors=True)

    shutil.rmtree(ROOT / "build_equiv_ref", ignore_errors=True)
    shutil.rmtree(ROOT / "mutants" / "equiv_work", ignore_errors=True)
    return rc


if __name__ == "__main__":
    sys.exit(main())
