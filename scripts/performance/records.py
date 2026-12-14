"""从逐次事件复算样本。受控登记表由操作者另行提供，禁止从候选报告推断阈值。"""

import hashlib
import json
from pathlib import Path

from gate import assess, digest, measure, num, read, register, require, valid_id

OUTCOMES = ("ok", "failed", "cancelled", "rejected", "pending")


def aggregate(raw):
    require(raw["schema"] == 2 and raw["kind"] == "platform.events", "需要平台逐次事件")
    head = raw["conditions"]
    require(
        isinstance(head, dict)
        and not ({"captureId", "rounds", "runs", "events", "id", "resources"} & head.keys()),
        "混入轮次字段",
    )
    require(
        head["platform"].lower() not in {"case", "fixture", "synthetic", "mock", "test"}, "合成数据"
    )
    require(valid_id(raw["captureId"]), "缺批次身份")
    require(
        num(head["rate"])
        and head["rate"] > 0
        and type(head["concurrency"]) is int
        and head["concurrency"] > 0,
        "采样速率与并发无效",
    )
    rows = []
    unique = set()
    require(isinstance(raw["runs"], list), "无轮次")
    for run in raw["runs"]:
        declared = run.get("conditions", {})
        require(isinstance(declared, dict) and declared.keys() <= head.keys(), "未知轮次条件")
        for key, value in head.items():
            for source in (declared, run):
                require(
                    key not in source or digest(source[key]) == digest(value),
                    f"轮次条件不一致 {key}",
                )
        times = []
        sent = on_time = 0
        failures = dict.fromkeys(OUTCOMES, 0)
        events = run["events"]
        require(isinstance(events, list) and events, "缺原始事件")
        correct = True
        active = []
        previous = 0
        for event in events:
            key = event["id"]
            require(valid_id(key) and key not in unique, "重复事件")
            unique.add(key)
            expected = sent * 1000 / head["rate"]
            actual = event["startMs"]
            end = event["endMs"]
            require(num(actual) and num(end) and end >= actual, "事件时间非法")
            require(actual + 0.001 >= expected and actual >= previous, "发送早于计划或乱序")
            previous = actual
            active = [finish for finish in active if finish > actual]
            active.append(end)
            require(len(active) <= head["concurrency"], "实际并发超出计划")
            on_time += int(actual <= expected + 1000 / head["rate"])
            sent += 1
            status = event["outcome"]
            require(status in OUTCOMES and type(event["correct"]) is bool, "状态不完整")
            failures[status] += 1
            correct = correct and event["correct"]
            if status == "ok":
                times.append(round(end - actual, 6))
        limits = head["rule"]["resources"]
        resources = run["resources"]
        require(all(num(resources[k]) for k in limits), "缺资源读数")
        rows.append(
            dict(
                id=run["id"],
                planned=run["planned"],
                sent=sent,
                deliveredOnTime=on_time,
                correct=correct,
                complete=run["complete"],
                withinBudget=all(resources[k] <= v for k, v in limits.items()),
                expectedCancelled=head.get("expectedCancelled", 0),
                timesMs=times,
                **{k: v for k, v in failures.items() if k != "ok"},
            )
        )
    return {**head, "captureId": raw["captureId"], "rounds": rows}


def extract(raw_path, output):
    """创建独立的样本和证明。已有输出一律保留。"""
    path = Path(raw_path).resolve(strict=True)
    raw_bytes = path.read_bytes()
    data = aggregate(json.loads(raw_bytes))
    measure(data)
    target = Path(output).resolve()
    require(target.parent == path.parent, "样本和事件应位于同一目录")
    proof = target.with_suffix(".proof.json")
    require(not proof.exists() and not target.exists(), "输出已存在")
    meta = dict(
        schema=2,
        source="platform",
        rawFile=path.name,
        rawSha256=hashlib.sha256(raw_bytes).hexdigest(),
        sampleDigest=digest(data),
    )
    for p, v in [(target, data), (proof, meta)]:
        with p.open("x", encoding="utf-8") as f:
            json.dump(v, f, ensure_ascii=False, allow_nan=False)
    return {"status": "EXTRACTED", "current": str(target), "proof": str(proof)}


def verify(sample, proof):
    require(proof, "缺原始证明")
    evidence = read(proof)
    require(evidence["schema"] == 2 and evidence["source"] == "platform", "未知证明格式")
    name = evidence["rawFile"]
    require(isinstance(name, str) and Path(name).name == name, "原始记录路径无效")
    file = Path(proof).resolve().parent / name
    require(file.is_file() and not file.is_symlink(), "原始记录缺失")
    body = file.read_bytes()
    require(hashlib.sha256(body).hexdigest() == evidence["rawSha256"], "原始记录摘要不一致")
    raw = json.loads(body)
    require(
        digest(aggregate(raw)) == digest(sample) == evidence["sampleDigest"], "逐次事件无法复算样本"
    )
    return raw


def workload(sample):
    """身份和规则单独管理，既有场景的别名继承同一登记项。"""
    report = measure(sample)
    return digest(
        {
            "condition": {k: v for k, v in report["condition"].items() if k != "scenario"},
            "planned": report["samples"],
            "rounds": len(sample["rounds"]),
            "expectedCancelled": sample.get("expectedCancelled", 0),
        }
    )


def policy(sample, registry):
    require(registry, "需提供预先设置的登记表")
    manifest = read(registry)
    row = manifest["scenarios"][sample["scenario"]]
    require(valid_id(row["stableId"]), "无效场景身份")
    require(row.get("origin") in {"new", "existing", "established"}, "未声明场景来源")
    require(row["ruleDigest"] == digest(sample["rule"]), "规则偏离登记值")
    require(row["workloadDigest"] == workload(sample), "环境或负载偏离登记值")
    return row


def run_fingerprints(raw):
    """比较实际事件，不受版本标签、批次名、轮次名或额外注释影响。"""
    return {
        digest(
            sorted(
                (e["id"], float(e["startMs"]), float(e["endMs"]), e["outcome"], e["correct"])
                for e in run["events"]
            )
        )
        for run in raw["runs"]
    }


def evaluate(current, reference, proof, registry=None, store=None):
    data = read(current)
    raw = verify(data, proof)
    row = policy(data, registry)
    if not reference:
        verdict = assess(data)
        if (
            row.get("origin") == "new"
            and store
            and not row.get("lastDigest")
            and not verdict["failed"]
            and verdict["missing"] == ["缺可比基线"]
        ):
            entry = register(data, registry, store, proof=proof)
            verdict.update(
                status="INITIAL", entry=entry["entry"], regression="NOT_APPLICABLE", missing=[]
            )
        return verdict
    historical = read(reference)
    require(
        row.get("origin") == "established" and row.get("entryDigest") == digest(historical),
        "基线未受登记表认可，或非当前批准版本",
    )
    old = historical["sample"]
    require(
        row["stableId"] == historical["stableId"]
        and digest(old) == historical["digest"] == row["lastDigest"],
        "历史摘要不一致",
    )
    require(digest(aggregate(historical["raw"])) == digest(old), "历史数据无法复算")
    require(old["captureId"] != data["captureId"], "复用了当前批次")
    require(
        run_fingerprints(raw).isdisjoint(run_fingerprints(historical["raw"])),
        "复用了历史轮次的逐次事件",
    )
    return assess(data, {**old, "scenario": data["scenario"]}, trusted_rule=row["ruleDigest"])
