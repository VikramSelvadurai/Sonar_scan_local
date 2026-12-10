#!/usr/bin/env python3
"""Build the pull-request scope from the base branch given on the command line.

The base ref is an argument. This file does not name a branch.
"""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

from diff_inclusions import module_roots, patterns_for

NO_MATCH = "sonar-pr-scope-has-no-matching-file"
TEST_DIR_NAMES = {"test", "androidTest", "testFixtures"}


def is_test_path(path: str) -> bool:
    parts = path.split("/")
    if "src" not in parts:
        return False
    src_at = parts.index("src")
    return any(part in TEST_DIR_NAMES for part in parts[src_at + 1 : src_at + 3])


def inclusion_value(patterns: list[str]) -> str:
    if not patterns:
        return NO_MATCH
    return ",".join(patterns)


def changed_lines(repo: Path, base_ref: str) -> dict[str, list[int]]:
    proc = subprocess.run(
        ["git", "-C", str(repo), "diff", "-U0", "--diff-filter=ACMR", f"{base_ref}...HEAD"],
        check=True,
        capture_output=True,
        text=True,
        errors="replace",
    )
    lines: dict[str, set[int]] = {}
    current: str | None = None
    for raw in proc.stdout.splitlines():
        if raw.startswith("diff --git "):
            parts = raw.split(" b/", 1)
            current = parts[1] if len(parts) == 2 else None
            if current:
                lines.setdefault(current, set())
            continue
        if current is None or not raw.startswith("@@"):
            continue
        plus = raw.split(" ")[2]
        if not plus.startswith("+"):
            continue
        plus = plus[1:]
        if "," in plus:
            start_text, count_text = plus.split(",", 1)
            start, count = int(start_text), int(count_text)
        else:
            start, count = int(plus), 1
        if count <= 0:
            continue
        lines.setdefault(current, set()).update(range(start, start + count))
    return {path: sorted(numbers) for path, numbers in lines.items()}


def build_scope(repo: Path, base_ref: str) -> dict:
    verify = subprocess.run(
        ["git", "-C", str(repo), "rev-parse", "--verify", "--quiet", base_ref],
        capture_output=True,
        text=True,
    )
    if verify.returncode != 0:
        raise SystemExit(f"Base branch {base_ref} is not in the clone.")
    files = changed_lines(repo, base_ref)
    modules = module_roots(repo)
    main_patterns: list[str] = []
    test_patterns: list[str] = []
    seen_main: set[str] = set()
    seen_test: set[str] = set()
    for path in sorted(files):
        target = test_patterns if is_test_path(path) else main_patterns
        seen = seen_test if is_test_path(path) else seen_main
        for pattern in patterns_for(path, modules):
            if "," in pattern or pattern in seen:
                continue
            seen.add(pattern)
            target.append(pattern)
    return {
        "base": base_ref,
        "fileCount": len(files),
        "mainInclusions": inclusion_value(main_patterns),
        "testInclusions": inclusion_value(test_patterns),
        "files": files,
        "testFiles": sorted(path for path in files if is_test_path(path)),
        "mainFiles": sorted(path for path in files if not is_test_path(path)),
    }


def main() -> int:
    if len(sys.argv) != 4:
        print("usage: pr_scope.py REPO BASE_REF OUTPUT_JSON", file=sys.stderr)
        return 2
    repo = Path(sys.argv[1])
    scope = build_scope(repo, sys.argv[2])
    output = Path(sys.argv[3])
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(scope, indent=2) + "\n", encoding="utf-8")
    print(f"Committed files to scan: {scope['fileCount']}", file=sys.stderr)
    print(f"Main files: {len(scope['mainFiles'])}", file=sys.stderr)
    print(f"Test files: {len(scope['testFiles'])}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
