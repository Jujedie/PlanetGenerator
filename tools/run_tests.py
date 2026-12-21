#!/usr/bin/env python3
"""Run every Planet Generator test scene, each in its own Godot process.

Usage:
    python3 tools/run_tests.py /path/to/godot
    python3 tools/run_tests.py /path/to/godot --filter plausibility
    python3 tools/run_tests.py /path/to/godot --list

Scenes are discovered automatically: every ``*.tscn`` under a directory named
``tests`` (hidden directories and ``.godot`` are skipped). A scene passes when
Godot exits with code 0, prints none of the fatal markers below and finishes
before the per-scene timeout; on timeout the whole process tree is killed and
the scene fails.

Plausibility scenes additionally print ``PLAUSIBILITY_CHECK {json}`` lines.
Each check is compared with ``tests/plausibility/known_failures.json``:

* check passes and is not listed            -> pass
* check fails and is listed                 -> known failure (does not fail CI)
* check fails and is not listed             -> regression (fails CI)
* check passes but is listed                -> unexpected pass (fails CI: the
  lot that fixed it must remove it from known_failures.json)
* check listed but never reported           -> stale entry (fails CI on a full run)

The JSON report (``--output``) lists every scene and every check. Exit code is
0 only when every scene passes and no check is a regression, an unexpected pass
or a stale entry.
"""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import signal
import subprocess
import sys
import time

FATAL_MARKERS = (
    "SCRIPT ERROR",
    "Assertion failed",
    "Parse Error",
    "Compile Error",
    "ERROR: Failed to load script",
    "FATAL",
)
CHECK_PREFIX = "PLAUSIBILITY_CHECK "
KNOWN_FAILURES = pathlib.Path("tests/plausibility/known_failures.json")
SKIPPED_DIRS = {".godot", ".git", ".github", ".import"}


def _text(value: object) -> str:
    if value is None:
        return ""
    if isinstance(value, bytes):
        return value.decode("utf-8", errors="replace")
    return str(value)


def discover(project: pathlib.Path) -> list[str]:
    scenes: list[str] = []
    for path in sorted(project.rglob("*.tscn")):
        rel = path.relative_to(project)
        parts = rel.parts
        if any(p in SKIPPED_DIRS or p.startswith(".") for p in parts[:-1]):
            continue
        if "tests" not in parts[:-1]:
            continue
        scenes.append("res://" + rel.as_posix())
    return scenes


def load_known_failures(project: pathlib.Path) -> dict[str, str]:
    path = project / KNOWN_FAILURES
    if not path.exists():
        return {}
    data = json.loads(path.read_text(encoding="utf-8"))
    return {str(entry["id"]): str(entry.get("reason", "")) for entry in data.get("known_failures", [])}


def parse_checks(output: str) -> list[dict[str, object]]:
    checks: list[dict[str, object]] = []
    for line in output.splitlines():
        index = line.find(CHECK_PREFIX)
        if index < 0:
            continue
        try:
            payload = json.loads(line[index + len(CHECK_PREFIX):])
        except json.JSONDecodeError:
            checks.append({"id": "<invalid>", "ok": False, "detail": line.strip()})
            continue
        checks.append(payload)
    return checks


def run_scene(godot: str, project: pathlib.Path, scene: str, timeout: int, headless: bool) -> dict[str, object]:
    cmd = [godot, "--audio-driver", "Dummy", "--path", str(project)]
    if headless:
        cmd.append("--headless")
    cmd.append(scene)
    started = time.perf_counter()
    options: dict[str, object] = {}
    if os.name == "nt":
        startupinfo = subprocess.STARTUPINFO()
        startupinfo.dwFlags |= subprocess.STARTF_USESHOWWINDOW
        startupinfo.wShowWindow = subprocess.SW_HIDE
        options = {
            "creationflags": subprocess.CREATE_NO_WINDOW | subprocess.CREATE_NEW_PROCESS_GROUP,
            "startupinfo": startupinfo,
        }
    else:
        # New session so a timeout can kill xvfb-run, Xvfb and Godot together.
        options = {"start_new_session": True}
    proc = subprocess.Popen(
        cmd,
        cwd=project,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        **options,
    )
    timed_out = False
    try:
        raw, _ = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        timed_out = True
        _kill_tree(proc)
        raw, _ = proc.communicate()
    output = _text(raw)
    fatal = [m for m in FATAL_MARKERS if m in output]
    ok = not timed_out and proc.returncode == 0 and not fatal
    return {
        "scene": scene,
        "ok": ok,
        "returncode": proc.returncode,
        "timeout": timed_out,
        "fatal_markers": fatal,
        "elapsed_ms": round((time.perf_counter() - started) * 1000.0, 1),
        "checks": parse_checks(output),
        "output_tail": output[-8000:],
    }


def _kill_tree(proc: subprocess.Popen) -> None:
    try:
        if os.name == "nt":
            subprocess.run(["taskkill", "/F", "/T", "/PID", str(proc.pid)], capture_output=True)
        else:
            os.killpg(proc.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError, OSError):
        proc.kill()


def classify(results: list[dict[str, object]], known: dict[str, str], full_run: bool) -> dict[str, list]:
    summary: dict[str, list] = {"passed": [], "known_failures": [], "regressions": [], "unexpected_passes": [], "stale_known_failures": []}
    seen: set[str] = set()
    for result in results:
        for check in result["checks"]:  # type: ignore[union-attr]
            check_id = str(check.get("id"))
            seen.add(check_id)
            ok = bool(check.get("ok", False))
            listed = check_id in known
            if ok and not listed:
                status = "pass"
                summary["passed"].append(check_id)
            elif not ok and listed:
                status = "known_failure"
                summary["known_failures"].append(check_id)
            elif not ok:
                status = "regression"
                summary["regressions"].append(check_id)
            else:
                status = "unexpected_pass"
                summary["unexpected_passes"].append(check_id)
            check["status"] = status
            if listed:
                check["known_failure_reason"] = known[check_id]
    if full_run:
        summary["stale_known_failures"] = sorted(set(known) - seen)
    return summary


def write_report(path: pathlib.Path, scenes: list[str], results: list[dict[str, object]], summary: dict[str, list], ok: bool) -> None:
    report = {
        "report_version": 1,
        "result": "PASS" if ok else "FAIL",
        "completed_tests": len(results),
        "expected_tests": len(scenes),
        "summary": {k: len(v) for k, v in summary.items()},
        "checks": summary,
        "tests": results,
    }
    path.write_text(json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8")


def main(argv: list[str] | None = None) -> int:
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(errors="replace")
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("godot", help="Godot 4 executable, or a wrapper script (see tools/ci/godot_xvfb.sh)")
    parser.add_argument("--headless", action="store_true")
    parser.add_argument("--timeout", type=int, default=600, help="seconds per scene before the scene is killed and fails")
    parser.add_argument("--filter", action="append", default=[], help="only run scenes whose path contains this text (repeatable)")
    parser.add_argument("--output", default="test_report.json")
    parser.add_argument("--list", action="store_true", help="list discovered scenes and exit")
    args = parser.parse_args(argv)

    project = pathlib.Path(__file__).resolve().parents[1]
    scenes = discover(project)
    if args.filter:
        scenes = [s for s in scenes if any(f in s for f in args.filter)]
    if args.list:
        print("\n".join(scenes))
        return 0
    if not scenes:
        print("No test scene found.")
        return 1

    out = pathlib.Path(args.output)
    if not out.is_absolute():
        out = project / out
    known = load_known_failures(project)
    full_run = not args.filter
    results: list[dict[str, object]] = []
    for index, scene in enumerate(scenes, 1):
        print(f"[{index:02d}/{len(scenes)}] RUN  {scene}", flush=True)
        result = run_scene(args.godot, project, scene, args.timeout, args.headless)
        results.append(result)
        label = "PASS" if result["ok"] else ("TIMEOUT" if result["timeout"] else "FAIL")
        print(f"[{index:02d}/{len(scenes)}] {label} {scene} ({result['elapsed_ms'] / 1000.0:.1f} s)", flush=True)
        for check in result["checks"]:  # type: ignore[union-attr]
            mark = "ok  " if check.get("ok") else ("KNOWN" if check.get("id") in known else "FAIL")
            print(f"    {mark} {check.get('id')}: {check.get('measured')} (attendu {check.get('expected')})", flush=True)
        if not result["ok"]:
            print("--- Godot output tail ---\n" + str(result["output_tail"]).strip()[-4000:] + "\n--- end output tail ---", flush=True)

    summary = classify(results, known, full_run)
    scenes_ok = all(bool(r["ok"]) for r in results)
    ok = scenes_ok and not summary["regressions"] and not summary["unexpected_passes"] and not summary["stale_known_failures"]
    write_report(out, scenes, results, summary, ok)

    failed_scenes = [str(r["scene"]) for r in results if not r["ok"]]
    print()
    print(f"Scenes: {len(results) - len(failed_scenes)}/{len(results)} passed")
    print(f"Checks: {len(summary['passed'])} passed, {len(summary['known_failures'])} known failures, "
          f"{len(summary['regressions'])} regressions, {len(summary['unexpected_passes'])} unexpected passes")
    for scene in failed_scenes:
        print(f"  FAILED SCENE      {scene}")
    for check_id in summary["regressions"]:
        print(f"  REGRESSION        {check_id}")
    for check_id in summary["unexpected_passes"]:
        print(f"  UNEXPECTED PASS   {check_id}  -> remove it from {KNOWN_FAILURES.as_posix()}")
    for check_id in summary["stale_known_failures"]:
        print(f"  STALE KNOWN FAIL  {check_id}  -> no scene reports it any more")
    print(f"Report: {out}")
    print("RESULT:", "PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
