"""按登记摘要核验同一源码的监测开关增量。禁止在此建立或替换历史基线。"""
import argparse
import json
import math
from collections import deque
from pathlib import Path
from statistics import median

from gate import digest, num, require, valid_id

SCENES = ("cold", "warm", "scroll", "paging", "load", "storm", "idle", "recovery")
SOURCES = ("scheduler", "rss", "io", "wake", "network", "energy", "business")


def limits(scene, hz):
    require(scene in SCENES and num(hz) and 1 <= hz <= 1000, "场景或刷新率")
    idle = scene == "idle"
    result = {"cpu": .1 if idle else 1, "rss": 8, "energy": 2 if idle else 3}
    if scene in ("cold", "warm", "recovery"):
        result.update(first=20 if scene == "cold" else 30, ready=20 if scene == "cold" else 30)
    if scene in ("scroll", "paging", "load", "storm"):
        scroll = scene in ("scroll", "paging")
        frame = 1000 / hz * (.02 if scroll else .03)
        result.update(ui=frame, raster=frame, late=.10 if scroll else .20)
    return result


def integer(n):
    return type(n) is int and n >= 0


def writes(events, idle, duration):
    q, total = deque(), 0
    prev = -60001
    require(isinstance(events, list), "缺少写入轨迹")
    for window, cap in ((1000, 131072), (60000, 245760)):
        q.clear()
        total = 0
        prev = -60001
        for at, size in events:
            require(type(at) is int and prev <= at <= duration and integer(size), "时序或字节")
            prev = at
            while q and at - q[0][0] >= window:
                total -= q.popleft()[1]
            q.append((at, size))
            total += size
            if total > cap or (idle and at >= 0 and size):
                return False
    return True


def metrics(row, plan, bad):
    scene, hz = plan["scene"], plan["hz"]
    require(row["environment"] == digest(plan) and row["complete"] is True, "环境或窗口不符")
    require(all(valid_id(row["sources"][key]) for key in SOURCES), "计量来源")
    require(row["lost"] == 0 and integer(row["lost"]), "采集丢失")
    duration = row["ms"]
    minimum = 1800000 if scene == "idle" else 300000
    require(integer(duration) and duration >= minimum, "窗口太短")
    for key in ("networkBytes", "connections", "duplicates", "periodicWakes"):
        require(integer(row[key]), key)
        if row[key]:
            bad.add(key)
    if not writes(row["writes"], scene == "idle", duration):
        bad.add("writes")
    cpu = row["cpuMs"]
    samples = row["rssBytes"]
    require(cpu and samples and all(num(n) for n in cpu) and all(integer(n) for n in samples), "进程覆盖")
    energy = row["energyNwh"]
    require(len(energy) == 2 and all(integer(n) for n in energy) and energy[0] > energy[1]
            and row["discharging"] is True, "能量不可比")
    result = dict(cpu=100 * sum(cpu) / duration, rss=max(samples) / 1048576,
                  energy=energy[0] - energy[1])
    required = limits(scene, hz)
    if "first" in required:
        starts = row["startsMs"]
        require(len(starts) == 5 and all(num(a) and num(b) and 0 < a <= b for a, b in starts), "启动次数或顺序")
        result.update(first=median(a for a, _ in starts), ready=median(b for _, b in starts))
    if "ui" in required:
        if scene in ("scroll", "paging"):
            require(row["trips"] == 30 and integer(row["trips"]), "往返次数")
        frames = row["frames"]
        ids = row["expectedIds"]
        require(frames and [i for i, _, _ in frames] == ids == sorted(set(ids))
                and all(integer(i) and integer(u) and integer(r) for i, u, r in frames)
                and row["drained"] is True, "缺帧、重复、乱序或未排空")
        n = len(frames)
        rank = math.ceil(n * .95) - 1
        ui = sorted(u for _, u, _ in frames)[rank] / 1000
        raster = sorted(r for _, _, r in frames)[rank] / 1000
        late = 100 * sum(max(u, r) * hz > 1000000 for _, u, r in frames) / n
        result.update(ui=ui, raster=raster, late=late)
        if plan["agent"] and row["on"] and scene == "paging" and (
            max(ui, raster) > 800 / hz or late >= 1
        ):
            bad.add("agent.frames")
    require(all(num(n) for n in result.values()), "数值溢出")
    return result


def evaluate(plan, samples, approved):
    require(digest(plan) == approved, "登记摘要不符")
    for field in ("device", "application", "revision", "dataset", "network", "procedure"):
        require(valid_id(plan[field]), field)
    require(type(plan["agent"]) is bool and plan["build"] in ("profile", "release"), "模式")
    caps = limits(plan["scene"], plan["hz"])
    require(plan["limits"] == caps and all(num(x) for x in plan["limits"].values()), "门槛变化")
    errors = {k: plan["uncertainty"][k] for k in caps}
    require(all(num(e) for e in errors.values()), "计量误差")
    require(type(plan["prePairs"]) is int and plan["prePairs"] >= 3, "预试轮次")
    pre = plan["prePairs"]
    bad, gaps, seen, detail = set(), [], set(), []
    require(len(samples) == 2 * (pre + 4), "完整轮次")
    require(len(set(plan["artifacts"])) == 2 and all(valid_id(a) for a in plan["artifacts"]), "制品")
    for i in range(pre + 4):
        a, b = samples[i*2:i*2+2]
        try:
            before = i < pre
            first = bool((i if before else i - pre) % 2)
            require(a["on"] is first and b["on"] is (first if before else not first), "配对顺序")
            for row in (a, b):
                require(valid_id(row["run"]) and row["run"] not in seen and
                        row["artifact"] == plan["artifacts"][int(row["on"])], "重复或制品不符")
                seen.add(row["run"])
            require(a["sources"] == b["sources"] and a["ms"] == b["ms"]
                    and a["work"] == b["work"] == plan["work"] and valid_id(plan["work"]), "负载不等")
            for k, tolerance in (("temperature", 2), ("batteryPct", 2)):
                require(num(a[k]) and num(b[k]) and abs(a[k]-b[k]) <= tolerance, k)
            ma, mb = [metrics(row, plan, bad) for row in (a, b)]
            off, on = (mb, ma) if first else (ma, mb)
            delta = {k: on[k] - off[k] for k in caps}
            delta["energy"] = 100 * (on["energy"] - off["energy"]) / off["energy"]
            detail.append(delta)
            for k, diff in delta.items():
                if before:
                    errors[k] = max(errors[k], abs(diff))
                elif diff - errors[k] > caps[k]:
                    bad.add(k)
                elif diff + errors[k] > caps[k] or errors[k] > caps[k] / 2:
                    gaps.append(f"{i}.{k}")
        except (ValueError, KeyError, TypeError, IndexError, ArithmeticError) as exc:
            gaps.append(f"{i}.{exc}")
    return {"overhead": "FAIL" if bad else "BLOCKED" if gaps else "PASS",
            "failed": sorted(bad), "gaps": gaps, "u": errors, "deltas": detail}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("plan", type=Path)
    p.add_argument("samples", type=Path)
    p.add_argument("--approved", required=True)
    args = p.parse_args()
    try:
        answer = evaluate(json.loads(args.plan.read_bytes()), json.loads(args.samples.read_bytes()), args.approved)
    except (ValueError, OSError, KeyError, TypeError, IndexError, ArithmeticError) as exc:
        answer = {"overhead": "BLOCKED", "reason": str(exc)}
    print(json.dumps(answer, ensure_ascii=False, allow_nan=False))
    return {"PASS": 0, "FAIL": 1, "BLOCKED": 2}[answer["overhead"]]


if __name__ == "__main__":
    raise SystemExit(main())
