#!/usr/bin/env python3
"""
Regression driver for MutantHunt-I2C.

Builds the simulation once, runs every test in the suite, merges the
functional coverage databases and prints a table.  Exit status is non zero
if any test failed, so CI can gate on it.

    python3 scripts/regress.py                 # whole suite
    python3 scripts/regress.py --tests smoke csr
    python3 scripts/regress.py --jobs 4 --quiet
"""

import argparse
import os
import re
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TESTS_FILE = ROOT / "tb" / "tests" / "i2c_tests.svh"

RESULT_RE = re.compile(
    r"TEST_RESULT:\s+(PASS|FAIL)\s+(\S+)\s+checks=(\d+)(?:\s+errors=(\d+))?"
)
COV_LINE_RE = re.compile(r"^(\S+)\s+(\d+)$")


def discover_tests():
    """
    The dispatcher in i2c_tests.svh is the single source of truth.

    Tests whose name ends in _sv need class support and are compiled only
    for the XSim/Questa tier, so they are skipped here; run_xsim.ps1 runs
    those.
    """
    text = TESTS_FILE.read_text()
    names = re.findall(r'test_name\s*==\s*"([A-Za-z0-9_]+)"', text)
    seen, out = set(), []
    for n in names:
        if n in seen or n.endswith("_sv"):
            continue
        seen.add(n)
        out.append(n)
    return out


def build(rtl_dir="rtl", build_dir="build", quiet=False):
    cmd = ["make", f"RTL_DIR={rtl_dir}", f"BUILD={build_dir}"]
    p = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    if p.returncode != 0:
        if not quiet:
            sys.stderr.write(p.stdout + p.stderr)
        return False
    return True


def run_test(test, seed=1, build_dir="build", results_dir="results", timeout=600):
    """Run one test, return (status, checks, errors, log)."""
    sim = ROOT / build_dir / "sim.vvp"
    cmd = [
        "vvp", str(sim),
        f"+TEST={test}", f"+SEED={seed}", "+VERB=1",
        f"+RESULTS={results_dir}",
    ]
    try:
        p = subprocess.run(cmd, cwd=ROOT, capture_output=True,
                           text=True, timeout=timeout)
        log = p.stdout + p.stderr
    except subprocess.TimeoutExpired as e:
        out = e.stdout or b""
        if isinstance(out, bytes):
            out = out.decode(errors="replace")
        return "TIMEOUT", 0, 1, out + "\n*** killed by harness timeout ***\n"

    except OSError as e:
        return "SIMERROR", 0, 1, f"could not run simulator: {e}\n"

    if p.returncode != 0:
        return "SIMERROR", 0, 1, log + f"\n*** simulator exited {p.returncode} ***\n"

    lines = [line.strip() for line in p.stdout.splitlines()
             if line.lstrip().startswith("TEST_RESULT:")]
    if not lines:
        return "NORESULT", 0, 1, log
    match = RESULT_RE.fullmatch(lines[0]) if len(lines) == 1 else None
    if match is None or match.group(2) != test:
        return "BADRESULT", 0, 1, log
    status, _, checks, errors = match.groups()
    if (status == "PASS" and errors is not None) or (status == "FAIL" and not int(errors or 0)):
        return "BADRESULT", 0, 1, log
    return status, int(checks), int(errors or 0), log


def merge_coverage(results_dir="results"):
    """Union the per test bin counts."""
    merged = {}
    order = []
    for f in sorted((ROOT / results_dir).glob("*.cov")):
        for line in f.read_text().splitlines():
            m = COV_LINE_RE.match(line.strip())
            if not m:
                continue
            name, cnt = m.group(1), int(m.group(2))
            if name not in merged:
                merged[name] = 0
                order.append(name)
            merged[name] += cnt
    return [(n, merged[n]) for n in order]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tests", nargs="*", default=None)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--quiet", action="store_true")
    ap.add_argument("--results", default="results")
    args = ap.parse_args()

    tests = args.tests or discover_tests()
    results_dir = ROOT / args.results
    if results_dir.exists():
        for f in results_dir.glob("*.cov"):
            f.unlink()
    results_dir.mkdir(parents=True, exist_ok=True)

    print(f"building ...")
    if not build(quiet=args.quiet):
        print("BUILD FAILED")
        return 2

    print(f"running {len(tests)} tests with {args.jobs} jobs\n")
    rows = []
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        futures = {t: pool.submit(run_test, t, args.seed,
                                  results_dir=args.results) for t in tests}
        for t in tests:
            status, checks, errors, log = futures[t].result()
            rows.append((t, status, checks, errors))
            (results_dir / f"{t}.log").write_text(log)
            mark = "ok  " if status == "PASS" else "FAIL"
            print(f"  [{mark}] {t:<15} checks={checks:<5} errors={errors}")
            if status != "PASS" and not args.quiet:
                for line in log.splitlines():
                    if "ERROR" in line or "TEST_RESULT" in line:
                        print(f"          {line.strip()}")

    npass = sum(1 for r in rows if r[1] == "PASS")
    total_checks = sum(r[2] for r in rows)

    cov = merge_coverage(args.results)
    hit = sum(1 for _, c in cov if c > 0)
    pct = (100 * hit // len(cov)) if cov else 0

    print("")
    print(f"tests   : {npass}/{len(rows)} passed")
    print(f"checks  : {total_checks}")
    print(f"coverage: {hit}/{len(cov)} bins ({pct}%)")
    misses = [n for n, c in cov if c == 0]
    if misses:
        print(f"uncovered: {', '.join(misses)}")

    # markdown summary for the README / CI artifacts
    md = ["# Regression", "",
          f"- tests: **{npass}/{len(rows)}** passed",
          f"- checks: **{total_checks}**",
          f"- functional coverage: **{hit}/{len(cov)} bins ({pct}%)**", "",
          "| test | result | checks | errors |", "|---|---|---|---|"]
    for t, s, c, e in rows:
        md.append(f"| {t} | {s} | {c} | {e} |")
    md += ["", "| coverage bin | hits |", "|---|---|"]
    for n, c in cov:
        md.append(f"| {n} | {c} |")
    (results_dir / "regression.md").write_text("\n".join(md) + "\n")

    return 0 if npass == len(rows) else 1


if __name__ == "__main__":
    sys.exit(main())
