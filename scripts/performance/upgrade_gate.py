"""独立核对已批准历史和升级前原始记录。只读，不登记基线。"""
import argparse
import json
from pathlib import Path

from gate import assess, digest, measure, read, require
from records import aggregate, evaluate, policy, run_fingerprints, verify

INVALID = (ValueError, OSError, KeyError, IndexError, ArithmeticError, TypeError, AttributeError)


def combined(current, proof, registry, history, before, approved):
    def compare(previous):
        data = read(current)
        raw = verify(data, proof)
        rule = policy(data, registry)
        if previous:
            original = read(before)
            require(digest(original) == approved, "升级前证据与留档不符")
            old = aggregate(original)
            require(old["captureId"] != data["captureId"] and
                    run_fingerprints(raw).isdisjoint(run_fingerprints(original)), "复用候选轮次")
            require(policy(old, registry)["stableId"] == rule["stableId"], "场景不一致")
            result = assess(data, {**old, "scenario": data["scenario"]}, trusted_rule=rule["ruleDigest"])
        else:
            result = evaluate(current, history, proof, registry)
            old = read(history)["sample"]
        if not result["missing"]:
            prior = measure(old)["summary"]
            for i, (left, right) in enumerate(zip(prior, result["summary"], strict=True)):
                if right["median"] * 10 > left["median"] * 11:
                    result["failed"].append(f"第 {i+1} 轮中位数退化超过 10%")
                    result["status"] = "FAIL"
        return result

    outcomes = {}
    for name in ("history", "before"):
        try:
            outcomes[name] = compare(name == "before")
        except INVALID as exc:
            outcomes[name] = {"status": "BLOCKED", "missing": [str(exc)]}
    statuses = {v["status"] for v in outcomes.values()}
    outcomes["status"] = ("FAIL" if "FAIL" in statuses else
                          "PASS" if statuses == {"PASS"} else "BLOCKED")
    return outcomes


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("current", "proof", "registry", "history", "before"):
        parser.add_argument(name, type=Path)
    parser.add_argument("--approved", required=True)
    answer = combined(**vars(parser.parse_args()))
    print(json.dumps(answer, ensure_ascii=False))
    raise SystemExit({"PASS": 0, "FAIL": 1, "BLOCKED": 2}[answer["status"]])
