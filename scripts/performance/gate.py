"""离线性能验收。只接受可核验的等量样本，避免以当前结果覆盖旧版。"""

import argparse
import json
import math
import re
import statistics
import sys
from hashlib import sha256
from pathlib import Path


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(value):
    return sha256(
        json.dumps(value, sort_keys=True, allow_nan=False).encode()
    ).hexdigest()


def num(value):
    return type(value) in (float, int) and math.isfinite(value) and value >= 0


def valid_id(value):
    return isinstance(value, str) and re.fullmatch(
        r"[A-Za-z0-9][A-Za-z0-9._-]{0,95}", value
    )


def measure(sample):
    require(type(sample["schema"]) is int and sample["schema"] == 1, "未知格式")
    for key in (
        "scenario",
        "revision",
        "platform",
        "build",
        "device",
        "dataset",
        "network",
        "procedure",
        "clock",
        "metric",
        "version",
    ):
        require(valid_id(sample[key]), f"无效标识 {key}")
    identity = {
        k: v
        for k, v in sample.items()
        if k
        in (
            "platform",
            "scenario",
            "revision",
            "build",
            "device",
            "dataset",
            "network",
            "procedure",
            "clock",
            "metric",
        )
    }
    require(
        type(sample["cold"]) is bool
        and type(sample["concurrency"]) is int
        and sample["concurrency"] > 0
        and num(sample["rate"])
        and sample["rate"] > 0,
        "缺冷热、并发或速率",
    )
    identity.update({k: sample[k] for k in ("cold", "concurrency", "rate")})
    rule = sample["rule"]
    for k in ("maxMs", "minDeltaMs", "regressionPct", "noisePct"):
        require(num(rule[k]), f"目标缺失或无效 {k}")
    require(rule["maxMs"] > 0, "必须先配置体验目标")
    require(num(rule["maxLatePct"]) and rule["maxLatePct"] < 100, "迟发预算不合法")
    require(
        isinstance(rule["resources"], dict)
        and {"cpuPct", "rssMiB", "writeBytes", "networkBytes"}
        <= rule["resources"].keys()
        and all(num(limit) for limit in rule["resources"].values()),
        "资源目标缺失",
    )
    rows = sample["rounds"]
    require(isinstance(rows, list) and len(rows) >= 3, "少于三轮")
    summary, violations, missing = [], [], []
    require(
        type(sample.get("expectedCancelled", 0)) is int
        and sample.get("expectedCancelled", 0) >= 0,
        "期望取消次数必须是非负整数",
    )
    expected = rows[0]["planned"]
    require(type(expected) is int and expected > 0, "无效负载")
    ids = set()
    for i, row in enumerate(rows, 1):
        times = row["timesMs"]
        require(valid_id(row["id"]) and row["id"] not in ids, "重复或无效轮次")
        ids.add(row["id"])
        require(isinstance(times, list) and all(num(t) for t in times), "非法时延")
        for k in ("planned", "sent", "failed", "cancelled", "rejected", "pending"):
            require(type(row[k]) is int and row[k] >= 0, "计数必须为非负整数")
        if row["correct"] is False or row["withinBudget"] is False:
            violations.append(f"{i} 功能或资源超限")
        if row["failed"] or row["rejected"] or row["pending"]:
            violations.append(f"{i} 失败、拒绝或积压")
        total = len(times) + sum(
            row[k] for k in ("failed", "cancelled", "rejected", "pending")
        )
        if (
            row["sent"] != total
            or row["sent"] != row["planned"]
            or row["sent"] != expected
            or row["cancelled"] != row.get("expectedCancelled", 0)
            or type(row.get("expectedCancelled", 0)) is not int
            or row.get("complete") is not True
            or not times
            or type(row["correct"]) is not bool
            or type(row["withinBudget"]) is not bool
        ):
            missing.append(f"{i} 证据不完整或负载不一致")
        due = row.get("deliveredOnTime")
        if (
            type(due) is not int
            or not 0 <= due <= row["sent"]
            or (row["sent"] - due) * 100 > rule["maxLatePct"] * row["sent"]
        ):
            missing.append(f"{i} 实际送达节奏不足")
        if any(
            k in row and row[k] != sample[k] for k in ("cold", "concurrency", "rate")
        ):
            missing.append(f"{i} 轮次环境偏离")
        if row.get("expectedCancelled", 0) != sample.get("expectedCancelled", 0):
            missing.append(f"{i} 取消数量偏离")
        if times:
            ordered = sorted(times)
            ms = ordered[math.ceil(len(times) * 0.95) - 1]
            if ms > rule["maxMs"]:
                violations.append(f"{i} 体验超限")
            summary.append(
                {
                    "success": len(times),
                    "median": statistics.median(times),
                    "p95": ms,
                    "max": ordered[-1],
                }
            )
    for key in ("median", "p95"):
        values = [record[key] for record in summary]
        if values and max(values) - min(values) > max(
            rule["minDeltaMs"], statistics.median(values) * rule["noisePct"] / 100
        ):
            missing.append(f"{key} 波动超出预设范围，需复测")
    return dict(
        condition=identity,
        summary=summary,
        failed=violations,
        missing=missing,
        samples=expected,
        rule=rule,
        fingerprint=digest(sample),
    )


def assess(sample, baseline=None, *, trusted_rule=None):
    """未绑定独立规则时仅可报告缺口或明确失败。"""
    verdict = score(sample, baseline)
    if verdict["status"] == "PASS" and trusted_rule != digest(sample["rule"]):
        verdict.update(status="BLOCKED", regression="BLOCKED")
        verdict["missing"].append("缺独立规则摘要")
    return verdict


def score(sample, baseline=None):
    now = measure(sample)
    regression = "BLOCKED"
    if baseline is None:
        now["missing"].append("缺可比基线")
    else:
        old = measure(baseline)
        if (
            old["condition"] != now["condition"]
            or old["samples"] != now["samples"]
            or old["rule"] != now["rule"]
            or old["failed"]
            or old["missing"]
            or len(old["summary"]) != len(now["summary"])
            or old["fingerprint"] == now["fingerprint"]
            or baseline["version"] == sample["version"]
            or any(
                a["success"] != b["success"]
                for a, b in zip(old["summary"], now["summary"], strict=True)
            )
        ):
            now["missing"].append("版本或测量条件不可比")
        elif not now["missing"]:
            checks = []
            for a, b in zip(old["summary"], now["summary"], strict=True):
                rule = now["rule"]
                threshold = max(
                    rule["minDeltaMs"],
                    a["median"] * max(rule["regressionPct"], rule["noisePct"]) / 100,
                )
                tail_threshold = max(
                    rule["minDeltaMs"],
                    a["p95"] * max(rule["regressionPct"], rule["noisePct"]) / 100,
                )
                checks.append(
                    b["median"] - a["median"] > threshold
                    or b["p95"] - a["p95"] > tail_threshold
                )
            now["slower"] = checks
            regressed = any(sum(checks[i : i + 3]) >= 2 for i in range(len(checks) - 2))
            regression = "FAIL" if regressed else "PASS"
            if regressed:
                now["failed"].append("持续退化")
    now["regression"] = regression
    now["status"] = (
        "FAIL" if now["failed"] else ("BLOCKED" if now["missing"] else "PASS")
    )
    return now


def read(p):
    return json.loads(Path(p).read_text(encoding="utf-8"))


def register(sample, registry, store, approval=None, *, proof=None):
    """登记表独立于样本，首次仅接受显式分配的新标识。"""
    from records import policy, verify

    raw = verify(sample, proof)
    policy(sample, registry)
    manifest = read(registry)
    scenario = sample["scenario"]
    row = manifest["scenarios"][scenario]
    key = row["stableId"]
    require(valid_id(key), "stableId 无效")
    report = measure(sample)
    require(
        not report["failed"] and not report["missing"],
        "体验、正确性、资源或稳定性未达标",
    )
    require(digest(sample["rule"]) == row["ruleDigest"], "目标与登记值不一致")
    owners = [v for v in manifest["scenarios"].values() if v["stableId"] == key]
    directory = Path(store) / key
    directory.mkdir(parents=True, exist_ok=True)
    history = sorted(directory.glob("*.json"))
    if approval is None:
        require(
            all(v["origin"] == "new" and not v.get("lastDigest") for v in owners)
            and not history,
            "已有场景需人工批准",
        )
    else:
        require(
            approval.get("stableId") == key
            and approval.get("fingerprint") == digest(sample)
            and all(
                isinstance(approval.get(k), str) and approval[k].strip()
                for k in ("approvedBy", "reason", "approvedAt")
            ),
            "批准记录与样本不符",
        )
    index = 1 + max((int(p.stem) for p in history), default=0)
    entry = directory / f"{index:06}.json"
    record = dict(
        sample=sample, raw=raw, approval=approval, digest=digest(sample), stableId=key
    )
    require(all(v.get("lastDigest") != digest(sample) for v in owners), "不得重复登记")

    with entry.open("x", encoding="utf-8") as f:
        json.dump(
            record,
            f,
            ensure_ascii=False,
        )
    # 独立登记表留痕，即使今后样本文件缺失也不得重新首次登记。
    for owner in owners:
        owner["origin"] = "established"
        owner["lastDigest"] = digest(sample)
        owner["entryDigest"] = digest(record)
    temp = Path(str(registry) + ".new")
    with temp.open("x", encoding="utf-8") as f:
        json.dump(manifest, f, ensure_ascii=False, indent=2)
    temp.replace(registry)
    return {"status": "REBUILT" if approval else "INITIAL", "entry": str(entry)}


def select(files):
    levels = ["daily", "scenario", "architecture", "acceptance"]
    if not files:
        return levels[:3]
    risk = 0
    for p in files:
        if re.search(
            r"(^|/)(core|bootstrap|platform|scripts|tool|packages|\.agents?|\.codex)/|lock|manifest|pubspec|main\.",
            p,
        ):
            risk = 2
        elif re.search(r"\.(md|txt|arb)$", p):
            continue
        elif re.search(r"(^|/)(features|pages|modules|views|domain|tests?)/", p):
            risk = max(risk, 1)
        else:
            risk = 2
    return levels[: risk + 1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="mode", required=True)
    choice = sub.add_parser("select")
    choice.add_argument("paths", nargs="*")
    choice.add_argument("--acceptance", action="store_true")
    score = sub.add_parser("compare")
    score.add_argument("current")
    score.add_argument("--baseline")
    score.add_argument("--registry")
    score.add_argument("--proof")
    raw = sub.add_parser("extract")
    raw.add_argument("events")
    raw.add_argument("--output", required=True)
    record = sub.add_parser("register")
    record.add_argument("--proof", required=True)
    record.add_argument("current")
    record.add_argument("--registry", required=True)
    record.add_argument("--store", required=True)
    record.add_argument("--approval")
    args = parser.parse_args()
    if args.mode == "select":
        return {
            "checks": select([] if args.acceptance else args.paths)
            + (["acceptance"] if args.acceptance else [])
        }
    from records import evaluate, extract

    if args.mode == "extract":
        return extract(args.events, args.output)
    sample = read(args.current)
    if args.mode == "register":
        return register(
            sample,
            args.registry,
            args.store,
            read(args.approval) if args.approval else None,
            proof=args.proof,
        )
    return evaluate(args.current, args.baseline, args.proof, args.registry)


if __name__ == "__main__":
    try:
        result = main()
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
        result = {"status": "BLOCKED", "error": str(exc)}
    print(json.dumps(result, ensure_ascii=False, allow_nan=False))
    sys.exit({"FAIL": 1, "BLOCKED": 2}.get(result.get("status"), 0))
