"""Run deterministic checks and select local performance tests from changed paths."""

import argparse
import json
import shutil
import subprocess
import time
import unittest
from pathlib import Path

from gate import require, select
from records import evaluate

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]


def changes():
    git = shutil.which("git")
    if not git:
        return []
    result = set()
    for cmd in (
        ["diff", "--name-only", "HEAD", "-z"],
        ["ls-files", "--others", "--exclude-standard", "-z"],
    ):
        p = subprocess.run(  # noqa: S603 - literal argv, no input from filenames
            [git, "--no-pager", *cmd],
            cwd=ROOT,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            stdin=subprocess.DEVNULL,
            check=False,
        )
        if p.returncode:
            return []
        result.update(p.stdout.decode(errors="replace").strip("\0").split("\0"))
    return sorted(x for x in result if x)


def exercise(size):
    """Reproduce single-step dilution, recovery and input-shape sensitivity without network."""
    begin = time.perf_counter_ns()
    frames = 0
    starting = 0
    over = 0
    for i in range(size):
        for j in range(74):
            value = 21 if i % 2 and j == 0 else 5
            frames += 1
            over += int(value > 16.95)
            starting += int(value > 16.95 and j == 0)
    if over / frames >= 0.01 or starting * 2 != size:
        raise ValueError("lost first-step slowdown")
    return {
        "fixture": "synthetic",
        "actions": size,
        "frames": frames,
        "over": over,
        "slowStarts": starting,
        "driverMs": (time.perf_counter_ns() - begin) / 1e6,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--paths", nargs="*")
    parser.add_argument("--acceptance", action="store_true")
    parser.add_argument("--report", type=Path)
    parser.add_argument("--current", type=Path)
    parser.add_argument("--baseline", type=Path)
    parser.add_argument("--proof", type=Path)
    parser.add_argument("--registry", type=Path)
    parser.add_argument("--store", type=Path)
    args = parser.parse_args()
    paths = changes() if args.paths is None else args.paths
    levels = select([] if args.acceptance else paths)
    suite = unittest.defaultTestLoader.discover(str(HERE), pattern="test_*.py")
    result = unittest.TextTestRunner().run(suite)
    ok = result.wasSuccessful() and result.testsRun > 0 and not result.skipped
    info = {
        "checks": levels,
        "assertionTests": result.testsRun,
        "local": "PASS" if ok else "FAIL",
        "platform": "NOT_RUN",
        "regression": "NOT_RUN",
    }
    if "scenario" in levels:
        info["scenario"] = exercise(60)
    if "architecture" in levels:
        info["stress"] = exercise(6000)
    if args.acceptance:
        info["platform"] = "BLOCKED"
        info["regression"] = "BLOCKED"
        try:
            require(
                args.current and args.proof,
                "需提供 --current 和 --proof，合成夹具不能验收",
            )
            require(ok, "本地检查失败")
            score = evaluate(args.current, args.baseline, args.proof, args.registry, args.store)
            info.update(
                platform="PASS" if score["status"] == "INITIAL" else score["status"],
                regression=score["regression"],
                performance=score["status"],
                result=score,
            )
        except (
            OSError,
            KeyError,
            IndexError,
            ValueError,
            TypeError,
            AttributeError,
            OverflowError,
            ZeroDivisionError,
        ) as exc:
            info.update(performance="BLOCKED", reason=str(exc))
    report = json.dumps(info)
    if args.report:
        args.report.write_text(report, encoding="utf-8")
    print(report)
    if not ok or info.get("performance") == "FAIL":
        return 1
    return 2 if info.get("performance") == "BLOCKED" else 0


if __name__ == "__main__":
    raise SystemExit(main())
