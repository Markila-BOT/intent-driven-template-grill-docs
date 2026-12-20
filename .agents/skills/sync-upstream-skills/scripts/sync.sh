#!/usr/bin/env bash
# .agents/skills/sync-upstream-skills/scripts/sync.sh
# Sync mapped skills from upstream GitHub repositories defined in sources.yaml.
# Requires: git, python3 (standard library only).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
MANIFEST="${SKILL_DIR}/sources.yaml"
REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"

exec python3 - "${MANIFEST}" "${REPO_ROOT}" "$@" <<'PY'
import argparse
import difflib
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

IGNORE_NAMES = {".DS_Store", "__pycache__"}


def parse_manifest(path: Path):
    """Parse the restricted YAML subset used by sources.yaml without third-party deps."""
    protected = []
    sources = []
    section = None
    current_source = None
    current_skill = None
    in_to = False

    for lineno, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue

        indent = len(raw) - len(raw.lstrip(" "))

        if indent == 0:
            in_to = False
            current_skill = None
            if stripped == "protected:":
                section = "protected"
            elif stripped == "sources:":
                section = "sources"
            else:
                raise ValueError(f"Unexpected top-level key at line {lineno}: {stripped}")
            continue

        if section == "protected":
            if stripped.startswith("- "):
                protected.append(stripped[2:].strip().strip("\"'"))
            else:
                raise ValueError(f"Invalid protected entry at line {lineno}: {stripped}")
            continue

        if section == "sources":
            if indent == 2 and stripped.startswith("- id:"):
                in_to = False
                current_skill = None
                current_source = {
                    "id": stripped.split(":", 1)[1].strip().strip("\"'"),
                    "repo": "",
                    "branch": "main",
                    "discover_dir": "",
                    "skills": [],
                }
                sources.append(current_source)
            elif indent == 4 and current_source is not None:
                in_to = False
                current_skill = None
                if stripped == "skills:":
                    continue
                key, _, val = stripped.partition(":")
                key = key.strip()
                val = val.strip().strip("\"'")
                if key in ("repo", "branch", "discover_dir"):
                    current_source[key] = val
                else:
                    raise ValueError(f"Unknown source field at line {lineno}: {key}")
            elif indent == 6 and stripped.startswith("- name:") and current_source is not None:
                in_to = False
                current_skill = {
                    "name": stripped.split(":", 1)[1].strip().strip("\"'"),
                    "from": "",
                    "to": [],
                }
                current_source["skills"].append(current_skill)
            elif indent == 8 and current_skill is not None:
                if stripped == "to:":
                    in_to = True
                    continue
                in_to = False
                key, _, val = stripped.partition(":")
                key = key.strip()
                val = val.strip().strip("\"'")
                if key == "from":
                    current_skill["from"] = val
                else:
                    raise ValueError(f"Unknown skill field at line {lineno}: {key}")
            elif indent == 10 and in_to and stripped.startswith("- ") and current_skill is not None:
                current_skill["to"].append(stripped[2:].strip().strip("\"'"))
            else:
                raise ValueError(f"Unexpected line {lineno}: {raw}")

    return set(protected), sources


def collect_files(root: Path):
    """Return a dict mapping relative POSIX path -> bytes for all files under root."""
    files = {}
    if not root.exists():
        return files
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d not in IGNORE_NAMES)
        for fname in sorted(filenames):
            if fname in IGNORE_NAMES:
                continue
            fpath = Path(dirpath) / fname
            rel = fpath.relative_to(root).as_posix()
            files[rel] = fpath.read_bytes()
    return files


def diff_trees(src_dir: Path, dst_dir: Path, show_diff: bool):
    src_files = collect_files(src_dir)
    dst_files = collect_files(dst_dir)

    if not dst_dir.exists():
        return "NEW", []

    if src_files == dst_files:
        return "UNCHANGED", []

    diff_lines = []
    if show_diff:
        all_keys = sorted(set(src_files) | set(dst_files))
        for rel in all_keys:
            if src_files.get(rel) == dst_files.get(rel):
                continue
            old_b = dst_files.get(rel, b"")
            new_b = src_files.get(rel, b"")
            try:
                old_lines = old_b.decode("utf-8").splitlines(keepends=True)
                new_lines = new_b.decode("utf-8").splitlines(keepends=True)
                diff_lines.extend(
                    difflib.unified_diff(
                        old_lines,
                        new_lines,
                        fromfile=f"local/{rel}",
                        tofile=f"upstream/{rel}",
                    )
                )
            except UnicodeDecodeError:
                diff_lines.append(f"Binary file differs: {rel}\n")

    return "UPDATED", diff_lines


def sync_dir(src_dir: Path, dst_dir: Path):
    if dst_dir.exists():
        shutil.rmtree(dst_dir)
    dst_dir.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(
        src_dir,
        dst_dir,
        ignore=shutil.ignore_patterns(*IGNORE_NAMES),
    )


def discover_unmapped(clone_dir: Path, discover_dir: str, mapped_froms: set):
    if not discover_dir:
        return []
    base = clone_dir / discover_dir
    if not base.exists():
        return []
    unmapped = []
    for skill_md in sorted(base.rglob("SKILL.md")):
        rel_dir = skill_md.parent.relative_to(clone_dir).as_posix()
        if rel_dir not in mapped_froms:
            unmapped.append(rel_dir)
    return unmapped


def main():
    manifest_path = Path(sys.argv[1])
    repo_root = Path(sys.argv[2])

    parser = argparse.ArgumentParser(description="Sync upstream skills from sources.yaml.")
    parser.add_argument("--dry-run", action="store_true", help="Preview changes without writing (default).")
    parser.add_argument("--apply", action="store_true", help="Write updated and new skills to disk.")
    parser.add_argument("--diff", action="store_true", help="Show unified diffs for updated skills.")
    parser.add_argument("--source", action="append", default=[], help="Limit sync to one or more source IDs.")
    args = parser.parse_args(sys.argv[3:])

    if args.dry_run and args.apply:
        print("Error: --dry-run and --apply cannot be used together.", file=sys.stderr)
        sys.exit(1)

    apply_mode = args.apply
    protected, sources = parse_manifest(manifest_path)

    if args.source:
        known_ids = {s["id"] for s in sources}
        unknown = [sid for sid in args.source if sid not in known_ids]
        if unknown:
            print(f"Error: unknown source id(s): {', '.join(unknown)}. Known: {', '.join(sorted(known_ids))}", file=sys.stderr)
            sys.exit(1)
        sources = [s for s in sources if s["id"] in args.source]

    # Guard: ensure no mapped skill or target path touches a protected skill.
    for src in sources:
        for sk in src["skills"]:
            if sk["name"] in protected:
                print(f"Error: skill '{sk['name']}' is in protected list and cannot be mapped.", file=sys.stderr)
                sys.exit(1)
            for target in sk["to"]:
                if Path(target).name in protected:
                    print(f"Error: target '{target}' matches a protected skill.", file=sys.stderr)
                    sys.exit(1)

    mode_label = "APPLY" if apply_mode else "DRY-RUN"
    print(f"=== Upstream Skill Sync ({mode_label}) ===")
    print(f"Protected (never modified): {', '.join(sorted(protected)) or '(none)'}")

    total_updated = 0
    total_new = 0
    total_unchanged = 0
    total_missing_upstream = 0

    tmpdir = Path(tempfile.mkdtemp(prefix="sync-upstream-skills-"))
    try:
        for src in sources:
            sid = src["id"]
            clone_dir = tmpdir / sid
            print(f"\n--- Source: {sid} ({src['repo']} @ {src['branch']}) ---")
            proc = subprocess.run(
                ["git", "clone", "--depth", "1", "--branch", src["branch"], src["repo"], str(clone_dir)],
                capture_output=True,
                text=True,
            )
            if proc.returncode != 0:
                print(f"Error cloning {src['repo']}: {proc.stderr.strip()}", file=sys.stderr)
                sys.exit(1)

            rev = subprocess.check_output(
                ["git", "-C", str(clone_dir), "rev-parse", "--short", "HEAD"],
                text=True,
            ).strip()
            print(f"Upstream commit: {rev}")

            mapped_froms = {sk["from"] for sk in src["skills"]}
            updated, new_items, unchanged, missing = [], [], [], []

            for sk in src["skills"]:
                src_dir = clone_dir / sk["from"]
                if not src_dir.is_dir():
                    missing.append(f"{sk['name']} (missing upstream path: {sk['from']})")
                    total_missing_upstream += 1
                    continue

                for target_rel in sk["to"]:
                    dst_dir = repo_root / target_rel
                    status, diff_lines = diff_trees(src_dir, dst_dir, args.diff)
                    if status == "UNCHANGED":
                        unchanged.append(target_rel)
                        total_unchanged += 1
                    elif status == "NEW":
                        new_items.append(target_rel)
                        total_new += 1
                        if apply_mode:
                            sync_dir(src_dir, dst_dir)
                    elif status == "UPDATED":
                        updated.append((target_rel, diff_lines))
                        total_updated += 1
                        if apply_mode:
                            sync_dir(src_dir, dst_dir)

            print(f"  Updated ({len(updated)}):")
            for target_rel, diff_lines in updated:
                print(f"    - {target_rel}")
                if args.diff and diff_lines:
                    for line in diff_lines:
                        print(f"      {line}", end="")
                    if not diff_lines[-1].endswith("\n"):
                        print()

            print(f"  New ({len(new_items)}):")
            for target_rel in new_items:
                print(f"    - {target_rel}")

            print(f"  Unchanged ({len(unchanged)}):")
            if unchanged:
                print(f"    {', '.join(unchanged)}")

            if missing:
                print(f"  Missing upstream ({len(missing)}):")
                for item in missing:
                    print(f"    - {item}")

            unmapped = discover_unmapped(clone_dir, src["discover_dir"], mapped_froms)
            print(f"  Unmapped upstream skills ({len(unmapped)}):")
            for rel_dir in unmapped:
                print(f"    - {rel_dir}")
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)

    print(
        f"\n=== Summary ({mode_label}): "
        f"{total_updated} updated, {total_new} new, "
        f"{total_unchanged} unchanged, {total_missing_upstream} missing upstream ==="
    )


if __name__ == "__main__":
    main()
PY
