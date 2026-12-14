"""三组盲评。分发匿名文本给独立评审者，完成后由试验管理员揭盲。"""

import argparse
import json
import secrets
from collections import defaultdict
from pathlib import Path

from gate import digest, num, read, require, valid_id

ARMS = ("control", "current", "candidate")
METRICS = ("localization", "precision", "recall", "restraint", "preservation")


def shuffle(runs):
    """Each arm must use the same frozen cases, iterations and evaluation environment."""
    require(set(runs) == set(ARMS), "必须且只能有三组")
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
    require(
        all(sum(k == case for k, _ in keys) >= 2 for case, _ in keys), "每题至少两轮"
    )
    secrets.SystemRandom().shuffle(papers)
    return papers, {
        "labels": labels,
        "paperDigest": digest(papers),
        "runDigest": digest(runs),
    }


def assess_blind(key, papers, reviews):
    require(key["paperDigest"] == digest(papers), "试卷已变化")
    labels = key["labels"]
    require(
        len(papers) == len(labels) and set(labels) == {p["id"] for p in papers},
        "分组表不完整",
    )
    assignments = set()
    for paper in papers:
        arm, case, n = labels[paper["id"]]
        require(
            arm in ARMS and paper["case"] == case and type(n) is int and n > 0,
            "分组表错误",
        )
        assignments.add((arm, case, n))
    require(
        len(assignments) == len(labels)
        and all((a, c, n) in assignments for _, c, n in assignments for a in ARMS),
        "分组缺失或重复",
    )
    for case in {case for _, case, _ in assignments}:
        require(
            sum(arm == "control" and c == case for arm, c, _ in assignments) >= 2,
            "重复轮次不足",
        )
    paired = defaultdict(dict)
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
        paired[case, iteration][arm] = row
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
        worse = [
            m
            for m in METRICS
            if scores["candidate"][m] < max(scores[a][m] for a in ARMS[:2])
        ]
        if worse:
            declined[case] = worse
    # 同一题内的交叉得失也可能在总分上抵消。未确认的差异需要独立复核。
    unmatched = []
    for (case, repeat), trials in sorted(paired.items()):
        losses = [
            m for m in METRICS
            if trials["candidate"][m] < max(trials[a][m] for a in ARMS[:2])
        ]
        if losses:
            unmatched.append(dict(case=case, repeat=repeat, metrics=losses))
    status = "FAIL" if severe or drops or declined else ("BLOCKED" if unmatched else "PASS")
    return dict(
        status=status,
        reviewByRepeat=unmatched,
        declinedByCase=declined,
        severe=severe,
        declined=drops,
        reviewers=sorted(reviewers),
        scores=totals,
        runDigest=key["runDigest"],
    )


def evidence(runs):
    """成本与环境仅给管理员核对。不得把臂名、模型或耗时发给评分者。"""
    require(set(runs) == set(ARMS), "三组不完整")
    totals = {}
    environments = set()
    answers = {}
    for arm in ARMS:
        total = dict(elapsedMs=0, tokens=0, cost=0)
        for row in runs[arm]:
            require(valid_id(row["author"]) and valid_id(row["model"]), "缺作者或模型")
            require(valid_id(row["tools"]) and valid_id(row["budget"]), "缺工具或预算")
            environments.add(
                (row["context"], row["model"], row["tools"], row["budget"])
            )
            require(type(row["tokens"]) is int and row["tokens"] > 0, "Token 数无效")
            require(
                num(row["elapsedMs"]) and row["elapsedMs"] > 0 and num(row["cost"]),
                "耗时或成本无效",
            )
            for field in total:
                total[field] += row[field]
            index = (arm, row["case"], row["repeat"])
            require(index not in answers, "重复回答")
            answers[index] = row
        totals[arm] = total
    require(len(environments) == 1, "同一环境标签下的实际条件发生变化")
    return totals, answers


def verify_review(key, papers, reviews, runs, seal):
    """分卷时的摘要必须独立保存，不能从交回的分组表自证来源。"""
    require(
        seal == digest(key) and key["runDigest"] == digest(runs),
        "分组表或原始回答已变化",
    )
    costs, answers = evidence(runs)
    authors = {row["author"] for row in answers.values()}
    require(
        not any(r["reviewer"] in authors for r in reviews), "答题者不能评自己的试验"
    )
    require(len(answers) == len(papers), "原始回答不完整")
    for p in papers:
        index = tuple(key["labels"][p["id"]])
        require(
            index in answers and answers[index]["text"] == p["text"], "匿名答卷关联错误"
        )
    result = assess_blind(key, papers, reviews)
    result.update(costs=costs, seal=seal, reviewDigest=digest(reviews))
    return result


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
    p.add_argument("--source-runs", type=Path)
    p.add_argument("--seal")
    args = p.parse_args()
    if args.runs:
        runs = read(args.runs)
        papers, key = shuffle(runs)
        evidence(runs)
        require(
            not args.papers.exists() and args.papers.resolve() != args.key.resolve(),
            "试卷路径冲突",
        )
        save(args.key, key)
        save(args.papers, papers)
        print(json.dumps(dict(seal=digest(key))))
        return 0
    require(args.source_runs and args.seal, "缺原始答卷或独立保存的分卷摘要")
    result = verify_review(
        read(args.key),
        read(args.papers),
        read(args.reviews),
        read(args.source_runs),
        args.seal,
    )
    print(json.dumps(result, ensure_ascii=False))
    return {"PASS": 0, "FAIL": 1, "BLOCKED": 2}[result["status"]]


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (KeyError, TypeError, ValueError, OSError, IndexError) as exc:
        print(json.dumps(dict(status="BLOCKED", error=str(exc)), ensure_ascii=False))
        raise SystemExit(2) from exc
