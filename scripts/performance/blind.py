"""三组盲评。分发匿名文本给独立评审者，完成后由试验管理员揭盲。"""

import argparse
import json
import secrets
from collections import defaultdict
from pathlib import Path

from gate import digest, read, require, valid_id

ARMS = ("control", "current", "candidate")
METRICS = ("localization", "precision", "recall", "restraint", "preservation")


def shuffle(runs):
    """Each arm must use the same frozen cases, iterations and evaluation environment."""
    cases = defaultdict(set)
    labels = {}
    papers = []
    contexts = set()
    for arm in ARMS:
        for row in runs[arm]:
            key = (row["case"], row["repeat"])
            require(valid_id(key[0]) and type(key[1]) is int and key[1] > 0, "题号错误")
            require(key not in cases[arm], "重复回答")
            cases[arm].add(key)
            require(isinstance(row["text"], str) and row["text"].strip(), "空回答")
            require(valid_id(row["context"]), "需提供评测环境摘要")
            contexts.add(row["context"])
            token = secrets.token_hex(12)
            labels[token] = [arm, *key]
            papers.append(dict(id=token, case=key[0], text=row["text"]))
    require(len(contexts) == 1, "环境不一致")
    keys = cases["control"]
    require(keys and all(cases[a] == keys for a in ARMS), "三组题目不一致")
    require(all(sum(k == case for k, _ in keys) >= 2 for case, _ in keys), "每题至少两轮")
    secrets.SystemRandom().shuffle(papers)
    return papers, {
        "labels": labels,
        "paperDigest": digest(papers),
        "runDigest": digest(runs),
    }


def assess_blind(key, papers, reviews):
    require(key["paperDigest"] == digest(papers), "试卷已变化")
    labels = key["labels"]
    require(len(papers) == len(labels) and set(labels) == {p["id"] for p in papers}, "分组表不完整")
    assignments = set()
    for paper in papers:
        arm, case, n = labels[paper["id"]]
        require(arm in ARMS and paper["case"] == case and type(n) is int and n > 0, "分组表错误")
        assignments.add((arm, case, n))
    require(
        len(assignments) == len(labels)
        and all((a, c, n) in assignments for _, c, n in assignments for a in ARMS),
        "分组缺失或重复",
    )
    by_case = defaultdict(lambda: {arm: dict.fromkeys(METRICS, 0) for arm in ARMS})
    seen = set()
    totals = {name: dict.fromkeys(METRICS, 0) for name in ARMS}
    severe = []
    reviewers = set()
    for row in reviews:
        token = row["id"]
        require(token not in seen and token in labels, "重复或未知答卷")
        seen.add(token)
        arm, case, iteration = labels[token]
        require(
            valid_id(row["reviewer"])
            and isinstance(row["evidence"], str)
            and row["evidence"].strip(),
            "缺评审或依据",
        )
        reviewers.add(row["reviewer"])
        require(type(row["severe"]) is bool, "缺严重误判结论")
        if row["severe"] and arm == "candidate":
            severe.append([case, iteration])
        for name in METRICS:
            require(type(row[name]) is int and row[name] in (0, 1), "评分必须为 0 或 1")
            totals[arm][name] += row[name]
            by_case[case][arm][name] += row[name]
    require(seen and seen == set(labels), "缺评分")
    drops = [
        name
        for name in METRICS
        if totals["candidate"][name] < max(totals[a][name] for a in ARMS[:2])
    ]
    declined = {}
    for case, scores in sorted(by_case.items()):
        worse = [m for m in METRICS if scores["candidate"][m] < max(scores[a][m] for a in ARMS[:2])]
        if worse:
            declined[case] = worse
    return dict(
        status="FAIL" if severe or drops or declined else "PASS",
        declinedByCase=declined,
        severe=severe,
        declined=drops,
        reviewers=sorted(reviewers),
        scores=totals,
        runDigest=key["runDigest"],
    )


def save(path, value):
    with path.open("x", encoding="utf-8") as out:
        json.dump(value, out, indent=2, ensure_ascii=False)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--papers", type=Path, required=True)
    p.add_argument("--key", type=Path, required=True)
    group = p.add_mutually_exclusive_group(required=True)
    group.add_argument("--runs", type=Path)
    group.add_argument("--reviews", type=Path)
    args = p.parse_args()
    if args.runs:
        papers, key = shuffle(read(args.runs))
        save(args.key, key)
        save(args.papers, papers)
        return 0
    result = assess_blind(read(args.key), read(args.papers), read(args.reviews))
    print(json.dumps(result, ensure_ascii=False))
    return int(result["status"] != "PASS")


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (KeyError, TypeError, ValueError, OSError, IndexError) as exc:
        raise SystemExit(f"BLOCKED {exc}") from exc
