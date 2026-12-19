"""Exercise the regression CLI's selection contract before invoking Icarus."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class SelectionTests(unittest.TestCase):
    def check_usage_error(self, selectors, text):
        with tempfile.TemporaryDirectory() as scratch:
            results = Path(scratch) / "must-not-be-created"
            trial = subprocess.run(
                [sys.executable, str(ROOT / "scripts/regress.py"),
                 "--results", str(results), "--tests", *selectors],
                cwd=ROOT, capture_output=True, text=True, timeout=45,
            )
            self.assertEqual(trial.returncode, 2, trial.stdout + trial.stderr)
            self.assertIn(text, trial.stderr)
            self.assertNotIn("building", trial.stdout)
            self.assertFalse(results.exists(), "invalid selections must not touch results")

    def test_repeated_names_cannot_count_the_same_verdict_twice(self):
        self.check_usage_error(["smoke", "smoke"], "duplicate test selection: smoke")

    def test_unknown_test_is_rejected_before_simulation(self):
        self.check_usage_error(["smook"], "unknown or unsupported test: smook")

    def test_missing_explicit_test_does_not_start_the_whole_regression(self):
        self.check_usage_error([], "expected at least one argument")


if __name__ == "__main__":
    unittest.main()
