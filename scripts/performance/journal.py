"""本地诊断明细。后台发送适配器按批写入，提交完成才确认，不将抽样用于计分。"""

import argparse
import json
import sqlite3
from contextlib import closing
from pathlib import Path

from archive import validate
from gate import digest, require, valid_id

LIMIT = 4096
MAX_BATCH = 16
MAX_BYTES = 2048


def _check_scope(source, scene, version):
    require(all(valid_id(k) for k in (source, scene, version)), "无效来源、场景或版本")


def _encode(events):
    require(isinstance(events, list) and 0 < len(events) <= MAX_BATCH, "批量大小超出限制")
    validate(dict(schema=1, total=0, counters={}, details=events, groups=[]))
    values = []
    for row in events:
        body = json.dumps(row, sort_keys=True, allow_nan=False, separators=(",", ":")).encode()
        require(len(body) <= MAX_BYTES, "明细超出单条限制")
        values.append((row["id"], row["span"], digest(row), body))
    return values


def append(db, source, scene, version, events):
    """按来源、场景、版本和跨度去重。整批提交，内容冲突时回滚整批。"""
    _check_scope(source, scene, version)
    values = _encode(events)
    inserted = 0
    with closing(sqlite3.connect(db, timeout=0.05)) as conn, conn:
        conn.execute("PRAGMA synchronous=FULL")
        conn.execute("BEGIN IMMEDIATE")
        conn.execute("""CREATE TABLE IF NOT EXISTS koi_events_v1(
          seq INTEGER PRIMARY KEY, source TEXT, scene TEXT, version TEXT, trace TEXT,
          span TEXT, fingerprint TEXT, body BLOB,
          UNIQUE(source,scene,version,trace,span))""")
        for trace, span, fingerprint, body in values:
            keys = (source, scene, version, trace, span)
            old = conn.execute(
                """SELECT fingerprint,body FROM koi_events_v1 WHERE
                source=? AND scene=? AND version=? AND trace=? AND span=?""",
                keys,
            ).fetchone()
            if old is not None:
                require(old == (fingerprint, body), "相同跨度重复写入不同内容")
                continue
            conn.execute(
                "INSERT INTO koi_events_v1 VALUES(NULL,?,?,?,?,?,?,?)", (*keys, fingerprint, body)
            )
            inserted += 1
        removed = conn.execute(
            """DELETE FROM koi_events_v1 WHERE seq <= (
            SELECT seq FROM koi_events_v1 ORDER BY seq DESC LIMIT 1 OFFSET ?)""",
            (LIMIT,),
        ).rowcount
    return dict(status="COMMITTED", accepted=len(values), inserted=inserted, evicted=removed)


def timeline(db, source, scene, version, trace=None):
    _check_scope(source, scene, version)
    require(trace is None or valid_id(trace), "无效追踪号")
    with closing(
        sqlite3.connect(Path(db).resolve().as_uri() + "?mode=ro", uri=True, timeout=0.05)
    ) as conn:
        rows = conn.execute(
            """SELECT body,fingerprint FROM koi_events_v1 WHERE
            source=? AND scene=? AND version=? AND (? IS NULL OR trace=?) ORDER BY seq LIMIT ?""",
            (source, scene, version, trace, trace, LIMIT),
        )
        events = []
        for body, fingerprint in rows:
            event = json.loads(body)
            require(digest(event) == fingerprint, "明细校验失败")
            events.append(event)
    return dict(coverage="sampled", observed=len(events), events=events)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("db", type=Path)
    for key in ("source", "scene", "version"):
        parser.add_argument(key)
    opt = parser.add_mutually_exclusive_group()
    opt.add_argument("--batch", type=Path)
    opt.add_argument("--trace")
    args = parser.parse_args()
    key = (args.db, args.source, args.scene, args.version)
    if args.batch:
        with args.batch.open("rb") as f:
            raw = f.read(MAX_BATCH * (MAX_BYTES + 1) + 2)
            require(not f.read(1), "输入过大")
        return append(*key, json.loads(raw))
    return timeline(*key, args.trace)


if __name__ == "__main__":
    try:
        print(json.dumps(main(), allow_nan=False, ensure_ascii=False))
    except (ValueError, TypeError, KeyError, AttributeError, OSError, sqlite3.Error) as exc:
        raise SystemExit(f"BLOCKED {exc}") from exc
