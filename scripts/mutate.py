#!/usr/bin/env python3
"""
Mutation campaign for MutantHunt-I2C.

A passing regression only proves the tests did not fail.  This injects one
realistic bug at a time into the RTL and re-runs the suite: a mutant that
survives is a hole in the testbench, not a curiosity.

    python3 scripts/mutate.py              # full campaign
    python3 scripts/mutate.py --check      # only validate the catalog
    python3 scripts/mutate.py --only M09 M14
    python3 scripts/mutate.py --all-tests  # do not stop at the first kill

Writes results/mutation.md and prints the kill score.
"""

import argparse
import importlib.util
import shutil
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "mutants"))

from regress import discover_tests, run_test  # noqa: E402

WORK = ROOT / "mutants" / "work"

# Cheap and highly discriminating tests first: with early exit most mutants
# die in the first one or two runs.
TEST_ORDER = [
    "smoke", "write_read", "csr", "nack_addr", "clock_stretch", "arb_lost",
    "bus_busy", "prescale", "irq", "disable_mid", "nack_data", "random",
]


def load_catalog():
    spec = importlib.util.spec_from_file_location(
        "catalog", ROOT / "mutants" / "catalog.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod.MUTANTS


def order_tests(available):
    ordered = [t for t in TEST_ORDER if t in available]
    ordered += [t for t in available if t not in ordered]
    return ordered


def check_catalog(mutants):
    """Every mutation must apply exactly once, or the catalog is stale."""
    bad = []
    for m in mutants:
        src = (ROOT / "rtl" / m["file"]).read_text()
        n = src.count(m["old"])
        if n != 1:
            bad.append((m["id"], m["file"], n))
    return bad


def apply_mutant(m):
    """Copy the RTL into a private work dir and inject the defect."""
    wdir = WORK / m["id"]
    if wdir.exists():
        shutil.rmtree(wdir)
    (wdir / "rtl").mkdir(parents=True)
    for f in (ROOT / "rtl").glob("*.sv"):
        shutil.copy(f, wdir / "rtl" / f.name)
    target = wdir / "rtl" / m["file"]
    src = target.read_text()
    if src.count(m["old"]) != 1:
        return None
    target.write_text(src.replace(m["old"], m["new"]))
    return wdir


def build_mutant(m, wdir):
    rtl_dir = wdir.relative_to(ROOT) / "rtl"
    build_dir = wdir.relative_to(ROOT) / "build"
    p = subprocess.run(
        ["make", f"RTL_DIR={rtl_dir.as_posix()}",
         f"BUILD={build_dir.as_posix()}", f"RESULTS={(wdir.relative_to(ROOT) / 'results').as_posix()}"],
        cwd=ROOT, capture_output=True, text=True)
    return p.returncode == 0, p.stdout + p.stderr


def hunt(m, tests, all_tests=False):
    """Return (status, killers, seconds)."""
    t0 = time.time()
    wdir = apply_mutant(m)
    if wdir is None:
        return "NOT_APPLIED", [], 0.0

    ok, log = build_mutant(m, wdir)
    if not ok:
        return "BUILD_ERROR", [], time.time() - t0

    build_dir = (wdir.relative_to(ROOT) / "build").as_posix()
    results_dir = (wdir.relative_to(ROOT) / "results").as_posix()
    (wdir / "results").mkdir(exist_ok=True)

    killers, invalid_runs = [], []
    for t in tests:
        status, checks, errors, log = run_test(
            t, build_dir=build_dir, results_dir=results_dir, timeout=300)
        if status == "FAIL":
            killers.append(t)
            if not all_tests:
                break
        elif status != "PASS":
            invalid_runs.append(f"{t}({status.lower()})")
    dt = time.time() - t0
    if killers:
        return "KILLED", killers + invalid_runs, dt
    if invalid_runs or not tests:
        return "INCONCLUSIVE", invalid_runs, dt
    return "SURVIVED", [], dt


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", nargs="*", default=None)
    ap.add_argument("--jobs", type=int, default=3)
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--all-tests", action="store_true")
    ap.add_argument("--keep", action="store_true",
                    help="keep the per mutant work directories")
    args = ap.parse_args()

    mutants = load_catalog()
    if args.only:
        mutants = [m for m in mutants if m["id"] in args.only]

    bad = check_catalog(load_catalog())
    if bad:
        print("catalog is stale, these patterns do not match exactly once:")
        for mid, f, n in bad:
            print(f"  {mid}  {f}  matches={n}")
        return 2
    print(f"catalog ok: {len(load_catalog())} mutants apply cleanly")
    if args.check:
        return 0

    tests = order_tests(discover_tests())
    print(f"hunting {len(mutants)} mutants over {len(tests)} tests "
          f"({args.jobs} jobs)\n")

    WORK.mkdir(parents=True, exist_ok=True)
    rows = []
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        futs = {m["id"]: pool.submit(hunt, m, tests, args.all_tests)
                for m in mutants}
        for m in mutants:
            status, killers, dt = futs[m["id"]].result()
            rows.append((m, status, killers, dt))
            tag = {"KILLED": "kill", "SURVIVED": "LIVE",
                   "BUILD_ERROR": "berr", "NOT_APPLIED": "napp", "INCONCLUSIVE": "inc"}[status]
            by = ", ".join(killers) if killers else "-"
            print(f"  [{tag}] {m['id']} {m['name']:<32} {by:<28} {dt:5.1f}s")

    killed = sum(1 for _, s, _, _ in rows if s == "KILLED")
    survived = [(m, k) for m, s, k, _ in rows if s == "SURVIVED"]
    incomplete = sum(s not in {"KILLED", "SURVIVED"} for _, s, _, _ in rows)
    score = (100 * killed // len(rows)) if rows else 0

    print("")
    print(f"mutation score: {killed}/{len(rows)} killed ({score}%)")
    if incomplete:
        print(f"incomplete evidence for {incomplete} mutant(s)")
    if survived:
        print("survivors:")
        for m, _ in survived:
            print(f"  {m['id']} {m['name']} -- expected: {m['expect']}")

    md = ["# Mutation campaign", "",
          f"- mutants: **{len(rows)}**",
          f"- killed: **{killed}**",
          f"- incomplete evidence: **{incomplete}**",
          f"- mutation score: **{score}%**", "",
          "| id | file | injected defect | result | evidence | s |",
          "|---|---|---|---|---|---|"]
    for m, s, k, dt in rows:
        by = ", ".join(k) if k else "-"
        md.append(f"| {m['id']} | {m['file']} | {m['name']} | {s} | {by} | {dt:.0f} |")
    md.append("")
    if survived:
        md += ["## Survivors", ""]
        for m, _ in survived:
            md.append(f"- **{m['id']} {m['name']}** - expected to be caught by: {m['expect']}")
        md.append("")
    (ROOT / "results").mkdir(exist_ok=True)
    (ROOT / "results" / "mutation.md").write_text("\n".join(md) + "\n")

    if not args.keep:
        shutil.rmtree(WORK, ignore_errors=True)
    return 2 if incomplete else 0


if __name__ == "__main__":
    sys.exit(main())
