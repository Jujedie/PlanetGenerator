#!/usr/bin/env python3
"""Vérifie que les étapes de CI échouent quand leur commande échoue.

Usage : python3 tools/ci/test_workflows.py

Sans ``shell: bash``, GitHub lance ``bash -e`` : dans ``commande | tee log``,
seul le code de sortie de ``tee`` compte. Avec ``shell: bash``, il ajoute
``-o pipefail`` et l'échec de la commande arrête l'étape (audit PG2-2).
"""
from __future__ import annotations

import json
import os
import pathlib
import re
import subprocess
import tempfile
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOWS = sorted((ROOT / ".github/workflows").glob("*.yml"))
# Commandes lancées par GitHub Actions sous Linux.
DEFAULT_SHELL = ["bash", "-e"]
BASH_SHELL = ["bash", "--noprofile", "--norc", "-eo", "pipefail"]
PIPE_TO_TEE = re.compile(r"\|\s*tee\b")


def run_steps(path: pathlib.Path):
    """Rend (nom, script, shell effectif) pour chaque étape ``run``."""
    workflow = yaml.safe_load(path.read_text(encoding="utf-8"))
    top = workflow.get("defaults", {}).get("run", {}).get("shell")
    for job in workflow["jobs"].values():
        job_shell = job.get("defaults", {}).get("run", {}).get("shell", top)
        for step in job.get("steps", []):
            if "run" in step:
                yield step.get("name", ""), step["run"], step.get("shell", job_shell)


class WorkflowTest(unittest.TestCase):
    def test_piped_commands_use_pipefail(self) -> None:
        for path in WORKFLOWS:
            for name, script, shell in run_steps(path):
                if PIPE_TO_TEE.search(script):
                    with self.subTest(workflow=path.name, step=name):
                        self.assertEqual(shell, "bash", "« | tee » sans pipefail masque l'échec")

    def run_perf_step(self, slowdown: float) -> subprocess.CompletedProcess:
        steps = {name: (script, shell) for name, script, shell in run_steps(ROOT / ".github/workflows/perf.yml")}
        script, shell = steps["Comparer à la référence"]
        report = json.loads((ROOT / "tools/perf/perf_baseline.json").read_text(encoding="utf-8"))
        for size in report["sizes"].values():
            size["sync_count"] = int(size["sync_count"] * slowdown)
        with tempfile.TemporaryDirectory() as tmp:
            work = pathlib.Path(tmp)
            (work / "tools").symlink_to(ROOT / "tools")
            (work / "perf_report.json").write_text(json.dumps(report), encoding="utf-8")
            (work / "step.sh").write_text(script, encoding="utf-8")
            return subprocess.run(
                [*(BASH_SHELL if shell == "bash" else DEFAULT_SHELL), "step.sh"],
                cwd=work, capture_output=True, text=True,
                env={**os.environ, "GITHUB_STEP_SUMMARY": str(work / "summary.md")},
            )

    def test_perf_step_accepts_the_baseline(self) -> None:
        result = self.run_perf_step(1.0)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_perf_step_fails_on_a_regression(self) -> None:
        result = self.run_perf_step(2.0)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
