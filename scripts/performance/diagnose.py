"""Read one or more exported recorder snapshots. Do not infer missing spans."""

import argparse
import json
from collections import defaultdict
from pathlib import Path


def inspect(reports, trace=None):
    seen = {}
    timelines = defaultdict(list)
    totals = []
    reports = list(reports)
    for source, report in reports:
        if report["schema"] != 1:
            raise ValueError("unknown schema")
        totals.append(
            {
                "source": source,
                "failures": report.get("failures", report.get("exportFailures", 0)),
                **{
                    k: report[k]
                    for k in ("exportDropped", "exportFailures")
                    if k in report
                },
                **{
                    key: report.get(key, 0)
                    for key in (
                        "mode",
                        "total",
                        "merged",
                        "unconfirmed",
                        "trimmedDetails",
                        "dropped",
                        "skipped",
                        "pending",
                        "counters",
                    )
                },
            }
        )
        events = list(report["details"])
        events.extend(report.get("recent", []))
        for group in report["groups"]:
            events.extend([group["first"], group["worst"]])
        for row in events:
            if row.get("schema") != 1:
                raise ValueError("unsupported event version")
            if trace is not None and row["id"] != trace:
                continue
            key = (source, row["id"], row["span"])
            if key in seen:
                if seen[key] != row:
                    raise ValueError("同一来源、操作和跨度存在冲突事件")
                continue
            seen[key] = row
            timelines[row["id"]].append({**row, "source": source})
    for rows in timelines.values():
        rows.sort(key=lambda r: (r["source"], r["atMs"]))
    names = {name for name, _ in reports}
    coverage = {}
    for key, rows in timelines.items():
        present = {r["source"] for r in rows}
        spans = {r["span"] for r in rows}
        missing_parents = sorted(
            {
                r["parentSpan"]
                for r in rows
                if r.get("parentSpan") and r["parentSpan"] not in spans
            }
        )
        coverage[key] = {
            "observedSources": sorted(present),
            "unobservedSources": sorted(names - present),
            "unobservedParents": missing_parents,
            "attempts": sorted({r["attempt"] for r in rows if "attempt" in r}),
            "unclassifiedSamples": sum("sampleReason" not in r for r in rows),
        }
    return {
        "sources": totals,
        "traces": timelines,
        "coverage": coverage,
        "detailCoverage": "sampled",
    }


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("files", nargs="+", type=Path)
    p.add_argument("--trace")
    args = p.parse_args()
    print(
        json.dumps(
            inspect(
                [
                    (str(f), json.loads(f.read_text(encoding="utf-8")))
                    for f in args.files
                ],
                args.trace,
            ),
            ensure_ascii=False,
            indent=2,
            allow_nan=False,
        )
    )
