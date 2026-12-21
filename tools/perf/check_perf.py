#!/usr/bin/env python3
"""Compare un rapport de performance (tools/perf/perf_bench.gd) à la référence suivie.

Usage :
    python3 tools/perf/check_perf.py report.json
    python3 tools/perf/check_perf.py report.json --markdown summary.md
    python3 tools/perf/check_perf.py report.json --update   # réécrit la référence

Deux familles de mesures :

* les mesures structurelles (compute lists, synchronisations CPU/GPU, lectures)
  ne dépendent pas de la machine : elles sont déterministes pour une graine
  donnée. Toute augmentation par rapport à la référence est une régression ;
* les temps (simulation, GPU par phase) dépendent du matériel : ils échouent
  seulement au-delà de ``--time-tolerance`` fois la référence (2,5 par défaut),
  ce qui détecte une régression grossière sans dépendre du bruit des runners.
  Un temps meilleur n'échoue jamais ; mettre la référence à jour (--update)
  après une amélioration vérifiée.

Le code de sortie est 0 si aucune mesure ne régresse, 1 sinon.
"""
from __future__ import annotations

import argparse
import json
import pathlib
import sys

DEFAULT_BASELINE = pathlib.Path(__file__).with_name("perf_baseline.json")
STRUCTURAL = ("queued_compute_lists", "sync_count", "readback_count")
TIMES = ("simulation_ms", "gpu_total_ms")
KEPT = STRUCTURAL + TIMES


def load(path: pathlib.Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def reference_from(report: dict, environment: str) -> dict:
    sizes = {}
    for name, entry in report.get("sizes", {}).items():
        kept = {key: entry[key] for key in KEPT if key in entry}
        kept["gpu_phase_ms"] = {
            phase: round(float(ms), 1) for phase, ms in entry.get("gpu_phase_ms", {}).items()
        }
        for key in TIMES:
            if key in kept:
                kept[key] = round(float(kept[key]), 1)
        sizes[name] = kept
    return {
        "schema": 1,
        "environment": environment,
        "godot": report.get("godot", ""),
        "adapter": report.get("adapter", ""),
        "sizes": sizes,
    }


def compare(report: dict, baseline: dict, tolerance: float) -> tuple[list[str], list[str]]:
    failures: list[str] = []
    rows = [
        "| Taille | Mesure | Référence | Mesuré | Rapport | État |",
        "|---|---|---:|---:|---:|---|",
    ]
    for size, ref in baseline.get("sizes", {}).items():
        entry = report.get("sizes", {}).get(size)
        if entry is None:
            continue
        for key in STRUCTURAL + TIMES:
            if key not in ref or key not in entry:
                continue
            ref_value = float(ref[key])
            value = float(entry[key])
            ratio = value / ref_value if ref_value > 0 else 1.0
            if key in STRUCTURAL:
                ok = value <= ref_value
            else:
                ok = ratio <= tolerance
            if not ok:
                failures.append(
                    f"{size} {key} : {value:g} contre {ref_value:g} (rapport {ratio:.2f})"
                )
            rows.append(
                f"| {size} | {key} | {ref_value:g} | {value:g} | {ratio:.2f} | "
                f"{'✅' if ok else '❌'} |"
            )
    return failures, rows


def phase_table(report: dict) -> list[str]:
    rows = ["| Phase (GPU, ms) | " + " | ".join(report.get("sizes", {}).keys()) + " |",
            "|---|" + "---:|" * len(report.get("sizes", {}))]
    phases: list[str] = []
    for entry in report.get("sizes", {}).values():
        for phase in entry.get("gpu_phase_ms", {}):
            if phase not in phases:
                phases.append(phase)
    for phase in phases:
        cells = []
        for entry in report["sizes"].values():
            value = entry.get("gpu_phase_ms", {}).get(phase)
            cells.append(f"{value:.0f}" if value is not None else "–")
        rows.append(f"| {phase} | " + " | ".join(cells) + " |")
    return rows


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("report", type=pathlib.Path)
    parser.add_argument("--baseline", type=pathlib.Path, default=DEFAULT_BASELINE)
    parser.add_argument("--time-tolerance", type=float, default=2.5)
    parser.add_argument("--markdown", type=pathlib.Path, help="écrit un tableau Markdown (résumé de job)")
    parser.add_argument("--update", action="store_true", help="remplace la référence par ce rapport")
    parser.add_argument("--environment", default="runner GitHub ubuntu-24.04, Mesa lavapipe")
    args = parser.parse_args()

    report = load(args.report)
    if args.update:
        args.baseline.write_text(
            json.dumps(reference_from(report, args.environment), indent=2, sort_keys=True) + "\n",
            encoding="utf-8",
        )
        print(f"Référence écrite : {args.baseline}")
        return 0

    baseline = load(args.baseline)
    failures, rows = compare(report, baseline, args.time_tolerance)
    lines = [
        "## Référence de performance",
        "",
        f"Référence : {baseline.get('environment', '?')} ({baseline.get('adapter', '?')}). "
        f"Mesure : {report.get('adapter', '?')}. Tolérance sur les temps : ×{args.time_tolerance:g}.",
        "",
        *rows,
        "",
        *phase_table(report),
        "",
    ]
    if failures:
        lines += ["**Régressions :**", ""] + [f"- {item}" for item in failures] + [""]
    text = "\n".join(lines)
    print(text)
    if args.markdown:
        args.markdown.write_text(text, encoding="utf-8")
    if failures:
        print("PERF REGRESSION", file=sys.stderr)
        return 1
    print("PERF OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
