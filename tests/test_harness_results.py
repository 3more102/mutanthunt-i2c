from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import mutate
import regress


class SimulatorVerdictTest(unittest.TestCase):
    def simulate(self, program, timeout=2):
        real_run = subprocess.run
        with patch.object(regress.subprocess, "run", side_effect=lambda _argv, **opts:
                          real_run([sys.executable, "-c", program], **opts)):
            return regress.run_test("smoke", timeout=timeout)[:3]

    def test_accepts_explicit_matching_pass_and_fail(self):
        self.assertEqual(self.simulate('print("TEST_RESULT: PASS smoke checks=9")'), ("PASS", 9, 0))
        self.assertEqual(self.simulate('print("TEST_RESULT: FAIL smoke checks=0 errors=1")'), ("FAIL", 0, 1))

    def test_rejects_wrong_duplicate_or_inconsistent_results(self):
        for out in ("TEST_RESULT: PASS csr checks=9",
                    "TEST_RESULT: PASS smoke checks=9\nTEST_RESULT: FAIL smoke checks=9 errors=1",
                    "TEST_RESULT: FAIL smoke checks=9",
                    "TEST_RESULT: PASS smoke checks=9 errors=1"):
            with self.subTest(out=out):
                self.assertEqual(self.simulate(f"print({out!r})")[0], "BADRESULT")

    def test_requires_clean_exit_and_preserves_timeout(self):
        self.assertEqual(self.simulate('print("TEST_RESULT: PASS smoke checks=9"); raise SystemExit(3)')[0],
                         "SIMERROR")
        self.assertEqual(self.simulate('print("simulator notice")')[0], "NORESULT")
        self.assertEqual(self.simulate('import time; time.sleep(1)', timeout=0.1)[0], "TIMEOUT")


class MutationClassificationTest(unittest.TestCase):
    def hunt(self, statuses):
        class WorkDir:
            def relative_to(self, _root):
                return Path("fixture")
            def __truediv__(self, _name):
                return self
            def mkdir(self, **_options):
                pass
        with patch.object(mutate, "apply_mutant", return_value=WorkDir()), \
             patch.object(mutate, "build_mutant", return_value=(True, "")), \
             patch.object(mutate, "run_test", side_effect=[(val, 0, 0, "") for val in statuses]):
            return mutate.hunt({"id": "fixture"}, ["smoke", "csr"])[:2]

    def test_process_failure_does_not_kill(self):
        self.assertEqual(self.hunt(["NORESULT", "PASS"]), ("INCONCLUSIVE", ["smoke(noresult)"]))

    def test_keeps_searching_for_confirmed_testbench_failure(self):
        self.assertEqual(self.hunt(["TIMEOUT", "FAIL"]), ("KILLED", ["csr", "smoke(timeout)"]))

    def test_two_clean_runs_prove_survival_for_this_suite(self):
        self.assertEqual(self.hunt(["PASS", "PASS"]), ("SURVIVED", []))
