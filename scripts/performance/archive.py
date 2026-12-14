"""有界的本地快照归档。单独运行，写盘和检索均不占用业务线程。"""

import argparse
import json
import math
import sqlite3
from contextlib import closing
from pathlib import Path

from diagnose import inspect
from gate import digest, require, valid_id

LIMIT = 1024 * 1024
CAPACITY = 32


def validate(snapshot):
    require(type(snapshot["schema"]) is int and snapshot["schema"] == 1, "未知快照版本")
    require(type(snapshot["total"]) is int and snapshot["total"] >= 0, "事件量无效")
    require(
        len(snapshot["details"]) <= 128 and len(snapshot["groups"]) <= 64,
        "快照超过采集上限",
    )
    require(len(snapshot.get("recent", [])) <= 8, "近期窗口超过上限")
    events = list(snapshot["details"])
    events.extend(snapshot.get("recent", []))
    for group in snapshot["groups"]:
        events.extend((group["first"], group["worst"]))
    for e in events:
        require(
            e["schema"] == 1 and all(valid_id(e[k]) for k in ("id", "span", "action")),
            "事件缺字段",
        )
        require(e["outcome"] in ("ok", "failed", "cancelled", "rejected"), "结果未知")
        for field in ("durationMs", "atMs"):
            v = e[field]
            require(
                type(v) in (int, float) and math.isfinite(v) and v >= 0, "无效毫秒数"
            )
    counters = snapshot["counters"]
    require(isinstance(counters, dict) and len(counters) <= 64, "指标数量超过上限")
    require(
        all(
            valid_id(k)
            and isinstance(v, dict)
            and type(v.get("total")) is int
            and 0 <= v["total"] <= snapshot["total"]
            for k, v in counters.items()
        ),
        "无效计数",
    )
    inspect([("local", snapshot)])
    require(
        sum(v["total"] for v in snapshot["counters"].values()) == snapshot["total"],
        "汇总不完整",
    )


def save(db, path, scene, version):
    require(valid_id(scene) and valid_id(version), "场景或版本无效")
    with path.open("rb") as file:
        data = file.read(LIMIT + 1)
    require(len(data) <= LIMIT, "单份原始快照超过 1 MiB")
    snapshot = json.loads(data)
    validate(snapshot)
    fingerprint = digest(snapshot)
    with closing(sqlite3.connect(db, timeout=0.25)) as conn, conn:
        conn.execute("""CREATE TABLE IF NOT EXISTS recordings(
          seq INTEGER PRIMARY KEY, scene TEXT NOT NULL, version TEXT NOT NULL,
          fingerprint TEXT NOT NULL, sample BLOB NOT NULL, UNIQUE(scene,version,fingerprint))""")
        conn.execute(
            "INSERT OR IGNORE INTO recordings(scene,version,fingerprint,sample) VALUES(?,?,?,?)",
            (scene, version, fingerprint, data),
        )
        removed = conn.execute(
            """DELETE FROM recordings WHERE seq IN
          (SELECT seq FROM recordings ORDER BY seq DESC LIMIT -1 OFFSET ?)""",
            (CAPACITY,),
        ).rowcount
    return dict(stored=fingerprint, evicted=removed)


def fetch(db, scene, version):
    with closing(
        sqlite3.connect(db.resolve().as_uri() + "?mode=ro", uri=True, timeout=0.25)
    ) as conn:
        row = conn.execute(
            """SELECT sample,fingerprint FROM recordings
          WHERE scene=? AND version=? ORDER BY seq DESC LIMIT 1""",
            (scene, version),
        ).fetchone()
    require(row is not None, "无对应记录，可能未采集或已淘汰")
    snapshot = json.loads(row[0])
    require(digest(snapshot) == row[1], "存储摘要不一致")
    validate(snapshot)
    return snapshot


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("db", type=Path)
    p.add_argument("scene")
    p.add_argument("version")
    group = p.add_mutually_exclusive_group()
    group.add_argument("--import-file", type=Path)
    group.add_argument("--compare")
    args = p.parse_args()
    if args.import_file:
        return save(args.db, args.import_file, args.scene, args.version)
    current = fetch(args.db, args.scene, args.version)
    if not args.compare:
        return current
    other = fetch(args.db, args.scene, args.compare)
    return inspect([(args.compare, other), (args.version, current)])


if __name__ == "__main__":
    try:
        print(json.dumps(main(), allow_nan=False, ensure_ascii=False))
    except (
        KeyError,
        ValueError,
        OverflowError,
        TypeError,
        AttributeError,
        sqlite3.Error,
        OSError,
    ) as exc:
        raise SystemExit(f"BLOCKED {exc}") from exc
