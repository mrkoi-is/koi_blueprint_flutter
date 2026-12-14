"""Compare two isolated generated trees to a project. Writes require explicit apply."""

import argparse
import hashlib
import json
import os
import stat
import sys
import tempfile
from pathlib import Path

SKIP = {
    ".koi-runtime",
    ".git",
    ".coverage",
    ".koi-sources.json",
    ".mypy_cache",
    "node_modules",
    "dist",
    "build",
    ".dart_tool",
    ".venv",
    "__pycache__",
    ".pytest_cache",
    ".ruff_cache",
    ".idea",
    "coverage",
    "test-results",
    "playwright-report",
    ".env",
    ".DS_Store",
    ".koi-upgrade",
    "Pods",
    ".gradle",
    ".fvm",
    ".flutter-plugins",
    ".plugin_symlinks",
    ".symlinks",
    ".pub",
    ".swiftpm",
    "ephemeral",
    "local.properties",
    "Generated.xcconfig",
    "flutter_export_environment.sh",
    ".flutter-plugins-dependencies",
}


def check(condition, message):
    if not condition:
        raise ValueError(message)


def sha(data):
    return None if data is None else hashlib.sha256(data).hexdigest()


def contents(path):
    check(not path.is_symlink(), f"symlink: {path}")
    if path.exists():
        check(path.is_file(), f"not a file: {path}")
        return path.read_bytes()
    return None


def file_at(root, key):
    rel = Path(key)
    check(
        not rel.is_absolute()
        and rel.parts
        and ".." not in rel.parts
        and not SKIP.intersection(rel.parts),
        "unsafe path",
    )
    path = root / rel
    check(path.resolve() == path, f"indirect path: {path}")
    return path


def walk_error(error):
    raise error


def index(root):
    result = {}
    for directory, dirs, files in os.walk(root, onerror=walk_error):
        dirs[:] = sorted(d for d in dirs if d not in SKIP)
        base = Path(directory)
        for d in dirs:
            check(not (base / d).is_symlink(), f"symlink: {d}")
        for name in sorted(files):
            if (
                name in SKIP
                or (name.startswith(".env.") and name != ".env.example")
                or name.endswith((".pyc", ".tsbuildinfo", ".log"))
            ):
                continue
            k = (base / name).relative_to(root).as_posix()
            result[k] = sha(contents(file_at(root, k)))
    check(result, "missing source")
    return result


def identity(items):
    return sha(json.dumps(items, sort_keys=True).encode())


def protected(name):
    return (
        Path(name).name
        in {
            "package-lock.json",
            "npm-shrinkwrap.json",
            "pnpm-lock.yaml",
            "Podfile.lock",
            "Package.resolved",
            "gradle.lockfile",
        }
        or name.endswith(".lock")
        or name.startswith("history/")
        or "/performance/history/" in name
        or name.startswith(".blueprint/upgrades/")
        or name.startswith(
            (
                ".blueprint/baseline/",
                ".blueprint/reference-history/",
                "performance/history/",
                "docs/validation/",
            )
        )
        or name.endswith((".db", ".sqlite", ".sqlite3", ".db-wal", ".db-shm"))
    )


def seal(root, version):
    """由生成方在已核验的输出上执行一次。禁止在待升级的业务目录补造来源。"""
    check(isinstance(version, str) and version.strip(), "missing source version")
    files = index(root)
    entry = {"schema": 1, "version": version, "files": files, "digest": identity(files)}
    with (root / ".koi-sources.json").open("x", encoding="utf-8") as stream:
        json.dump(entry, stream, sort_keys=True, ensure_ascii=False)
    return {"version": version, "digest": entry["digest"]}


def verified(root):
    metadata = contents(root / ".koi-sources.json")
    check(metadata, "source manifest missing")
    row = json.loads(metadata)
    files = index(root)
    check(
        row["schema"] == 1
        and row["version"]
        and row["files"] == files
        and row["digest"] == identity(files),
        "incomplete or changed source",
    )
    return files, row["version"]


def allowed(k, before, after):
    if k.startswith(".blueprint/baseline/"):
        return (
            before is None and after is not None and k == ".blueprint/baseline/" + after
        )
    return after is not None and not protected(k)


def validate_flutter(root):
    """旧工程的来源不全或历史损坏时保留原件，不能由当前工作文件反推历史。"""
    raw = contents(file_at(root, "blueprint.json"))
    check(raw is not None, "missing Flutter provenance")
    meta = json.loads(raw)
    check(
        isinstance(meta, dict) and meta.get("schema") == 2,
        "unsupported Flutter history schema",
    )
    source = meta.get("source")
    managed = meta.get("managedFiles")

    def valid(digest):
        return (
            isinstance(digest, str)
            and len(digest) == 64
            and all(c in "0123456789abcdef" for c in digest)
        )

    check(
        isinstance(source, dict)
        and valid(source.get("sourceSha256"))
        and source.get("generatorVersion"),
        "incomplete Flutter source",
    )
    check(isinstance(managed, dict) and managed, "missing Flutter managed files")
    for name, item in managed.items():
        check(
            isinstance(name, str)
            and isinstance(item, dict)
            and valid(item.get("sha256"))
            and (
                valid(item.get("sourceSha256"))
                or (
                    "source" in item
                    and item["source"] is None
                    and "sourceSha256" not in item
                )
            ),
            "missing managed digest",
        )
        file_at(root, name)
        key = item["sha256"]
        check(
            sha(contents(file_at(root, ".blueprint/baseline/" + key))) == key,
            "missing or damaged Flutter baseline",
        )
    return identity(meta)


def preview(base, source, project):
    for root in (base, source, project):
        check(root.is_dir(), "missing directory")
    for a, b in ((base, source), (base, project), (source, project)):
        check(
            not a.is_relative_to(b) and not b.is_relative_to(a),
            "trees must be separate",
        )
    old, original_version = verified(base)
    new, target_version = verified(source)
    if (
        "blueprint.json" in old
        or "blueprint.json" in new
        or (
            (project / ".blueprint/baseline").exists()
            and (project / "blueprint.py").exists()
        )
    ):
        old_meta = validate_flutter(base)
        new_meta = validate_flutter(source)
        local_meta = validate_flutter(project)
        check(
            local_meta in (old_meta, new_meta),
            "unmatched Flutter metadata, resolve provenance first",
        )
        descriptors = [
            json.loads((d / "blueprint.json").read_bytes())
            for d in (base, source, project)
        ]
        for field in ("name", "app", "template", "platforms", "configurationSha256"):
            check(
                all(d.get(field) == descriptors[0].get(field) for d in descriptors),
                f"Flutter project identity differs: {field}",
            )
    # 声明变化会改变工作区解析。锁发生变化时不单独覆盖任一成员的依赖。
    # 已手动合并的文件同样绑定到计划，在中断恢复前重新核对。
    paths = old.keys() | new.keys()
    manifests = {
        k
        for k in paths
        if Path(k).name in ("pubspec.yaml", "pubspec.lock")
        and not k.startswith(".blueprint/")
    }
    guards = {}
    paired = set()
    locks = {k for k in manifests if Path(k).name == "pubspec.lock"}
    for k in sorted(manifests):
        current = sha(contents(file_at(project, k)))
        guards[k] = current
        if k in locks and (old.get(k) != new.get(k) or current != new.get(k)):
            for manifest in manifests - locks:
                if old.get(manifest) != new.get(manifest) and Path(
                    manifest
                ).is_relative_to(Path(k).parent):
                    paired.update((manifest, k))
    retained = []
    updates = []
    conflicts = []
    # 同目录 npm 锁文件受保护时，不能只应用清单，留下无法 npm ci 的工程。
    # 清单和锁文件由维护者在副本中成对核对。两者均匹配后才继续其他文件。
    npm_pairs = set()
    for lock in old.keys() | new.keys():
        if Path(lock).name not in {"package-lock.json", "npm-shrinkwrap.json"}:
            continue
        manifest = Path(lock).with_name("package.json").as_posix()
        if manifest in new and old.get(lock) != new.get(lock):
            npm_pairs.update((lock, manifest))
    for k in sorted(paths):
        if k in paired and guards[k] != new.get(k):
            conflicts.append(k)
            continue
        if old.get(k) == new.get(k):
            continue
        local = sha(contents(file_at(project, k)))
        if local == new.get(k):
            continue
        if k in npm_pairs:
            conflicts.append(k)
            continue
        if k.startswith(".blueprint/baseline/") and k in new:
            check(allowed(k, None, new[k]), "invalid baseline blob")
            if local is not None:
                conflicts.append(k)
            else:
                updates.append(dict(path=k, before=None, after=new[k]))
            continue
        if protected(k) or k not in new:
            retained.append(
                {
                    "path": k,
                    "reason": "protected" if protected(k) else "missing_in_new_source",
                }
            )
            continue
        if local != old.get(k):
            conflicts.append(k)
        else:
            updates.append(dict(path=k, before=local, after=new.get(k)))
    plan = dict(
        projectRoot=str(project),
        dependencyGuards={
            k: v for k, v in guards.items() if k not in {r["path"] for r in updates}
        },
        retained=retained,
        versions=[original_version, target_version],
        original=identity(old),
        target=identity(new),
        updates=updates,
        conflicts=conflicts,
    )
    return {**plan, "planId": identity(plan)}


def replace(path, data, mode):
    if data is None:
        path.unlink()
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        try:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
            os.chmod(f.name, mode)
            os.replace(f.name, path)
        finally:
            Path(f.name).unlink(missing_ok=True)


def check_guards(project, plan):
    for k, expected in plan.get("dependencyGuards", {}).items():
        check(
            sha(contents(file_at(project, k))) == expected,
            f"changed Flutter dependency: {k}",
        )


def mode_check(path, row):
    if path.exists() and "targetMode" in row:
        check(
            stat.S_IMODE(path.stat().st_mode) == row["targetMode"],
            f"changed file mode: {path}",
        )


def apply(base, source, project, backup, expected):
    plan = preview(base, source, project)
    check(
        plan["planId"] == expected and not plan["conflicts"],
        "changed preview or unresolved conflicts",
    )
    check(
        all(not backup.is_relative_to(d) for d in (base, source, project)),
        "backup must be separate",
    )
    if not plan["updates"]:
        return plan
    backup.mkdir(mode=0o700, parents=True, exist_ok=False)
    folders = set()
    for row in plan["updates"]:
        path = file_at(project, row["path"])
        for parent in path.parents:
            if parent == project:
                break
            if not parent.exists():
                folders.add(parent.relative_to(project).as_posix())
        data = contents(path)
        check(sha(data) == row["before"], "changed locally")
        if data is not None:
            out = file_at(backup / "files", row["path"])
            out.parent.mkdir(parents=True, exist_ok=True)
            with out.open("xb") as saved:
                saved.write(data)
                saved.flush()
                os.fsync(saved.fileno())
            row["mode"] = stat.S_IMODE(path.stat().st_mode)
        src = file_at(source, row["path"])
        row["targetMode"] = row.get("mode", 0o755 if os.access(src, os.X_OK) else 0o644)
    plan["folders"] = sorted(folders, key=len, reverse=True)
    plan["project"] = str(project)
    plan["journalDigest"] = identity(plan)
    with (backup / "journal.json").open("x", encoding="utf-8") as f:
        json.dump(plan, f, indent=2)
        f.flush()
        os.fsync(f.fileno())
    check_guards(project, plan)
    for row in plan["updates"]:
        path = file_at(project, row["path"])
        mode_check(path, row)
        source_path = file_at(source, row["path"])
        data = contents(source_path)
        check(
            sha(contents(path)) == row["before"] and sha(data) == row["after"],
            "changed during operation",
        )
        check(allowed(row["path"], row["before"], row["after"]), "unsupported mutation")
        mode = row["targetMode"]
        replace(path, data, mode)
    return plan


def rollback(project, backup):
    plan = json.loads((backup / "journal.json").read_bytes())
    expected = plan.pop("journalDigest")
    check(
        identity(plan) == expected and plan["project"] == str(project),
        "wrong project or damaged journal",
    )
    check_guards(project, plan)
    restore = []
    for row in plan["updates"]:
        path = file_at(project, row["path"])
        check(allowed(row["path"], row["before"], row["after"]), "unsupported rollback")
        local = sha(contents(path))
        mode_check(path, row)
        if local == row["before"]:
            continue
        check(local == row["after"], f"local edits: {path}")
        data = contents(file_at(backup / "files", row["path"]))
        check(sha(data) == row["before"], "backup mismatch")
        restore.append((path, data, row))
    for path, data, row in restore:
        mode_check(path, row)
        check(sha(contents(path)) == row["after"], "changed during rollback")
        replace(path, data, row.get("mode", 0o644))
    for folder in plan["folders"]:
        path = file_at(project, folder)
        if path.is_dir() and not any(path.iterdir()):
            path.rmdir()
    return {"restored": len(restore)}


def resume(base, source, project, backup, expected):
    journal = json.loads((backup / "journal.json").read_bytes())
    stored = journal.pop("journalDigest")
    check(
        identity(journal) == stored
        and journal["project"] == str(project)
        and journal["planId"] == expected,
        "wrong project, plan or journal",
    )
    original, old_version = verified(base)
    target, new_version = verified(source)
    check(
        journal["original"] == identity(original)
        and journal["target"] == identity(target)
        and journal["versions"] == [old_version, new_version],
        "changed input",
    )
    check_guards(project, journal)
    remaining = []
    for row in journal["updates"]:
        k = row["path"]
        check(
            k in target
            and target[k] == row["after"]
            and allowed(k, row["before"], row["after"]),
            "unsupported mutation",
        )
        path = file_at(project, k)
        mode_check(path, row)
        current = sha(contents(path))
        # 已升级、尚未升级的文件都必须可恢复。完整预检通过后才可继续写入。
        check(
            sha(contents(file_at(backup / "files", k))) == row["before"],
            f"missing or changed backup: {k}",
        )
        if current == row["after"]:
            continue
        check(current == row["before"], f"changed local file: {k}")
        remaining.append(row)
    for row in remaining:
        path = file_at(project, row["path"])
        mode_check(path, row)
        src = file_at(source, row["path"])
        data = contents(src)
        check(
            data is not None
            and sha(data) == row["after"]
            and sha(contents(path)) == row["before"],
            "changed during resume",
        )
        replace(
            path,
            data,
            row.get(
                "targetMode",
                row.get("mode", 0o755 if os.access(src, os.X_OK) else 0o644),
            ),
        )
    return {"resumed": len(remaining)}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("mode", choices=("seal", "preview", "apply", "rollback", "resume"))
    p.add_argument("--project", type=Path)
    p.add_argument("--version")
    p.add_argument("--base", type=Path)
    p.add_argument("--source", type=Path)
    p.add_argument("--backup", type=Path)
    p.add_argument("--plan-id")
    args = p.parse_args()
    if args.mode == "seal":
        check(
            args.source and not args.project, "--source required, do not seal project"
        )
        return seal(args.source.resolve(strict=True), args.version)
    check(args.project, "--project required")
    project = args.project.resolve(strict=True)
    if args.mode == "rollback":
        check(args.backup, "--backup required")
        return rollback(project, args.backup.resolve())
    check(args.source and args.base, "--source and --base required")
    base = args.base.resolve(strict=True)
    source = args.source.resolve(strict=True)
    if args.mode == "resume":
        check(args.backup and args.plan_id, "backup and plan id required")
        return resume(
            base, source, project, args.backup.resolve(strict=True), args.plan_id
        )
    if args.mode == "preview":
        return preview(base, source, project)
    check(args.backup and args.plan_id, "--backup and --plan-id required")
    return apply(base, source, project, args.backup.resolve(), args.plan_id)


if __name__ == "__main__":
    try:
        result = main()
    except (ValueError, OSError, KeyError, TypeError) as exc:
        print(f"BLOCKED: {exc}", file=sys.stderr)
        raise SystemExit(2) from exc
    print(json.dumps(result, indent=2, ensure_ascii=False))
    if result.get("conflicts"):
        raise SystemExit(2)
