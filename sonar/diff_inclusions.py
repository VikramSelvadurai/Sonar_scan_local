#!/usr/bin/env python3
"""Turn a git diff into sonar.inclusions patterns for a Gradle multi-module tree.

Paths are relative to the repository root. A file inside a module is also
listed relative to that module, because the Sonar Gradle plugin matches
inclusions from each module directory.
"""

from __future__ import annotations

import sys
from pathlib import Path

SKIP_SUFFIXES = {
    ".jar", ".war", ".ear", ".zip", ".gz", ".tgz", ".class",
    ".png", ".jpg", ".jpeg", ".gif", ".webp", ".ico", ".pdf",
    ".woff", ".woff2", ".ttf", ".eot", ".mp4", ".mov",
}


def module_roots(repo: Path) -> list[str]:
    roots = []
    for child in repo.iterdir():
        if child.is_dir() and (child / "build.gradle").is_file():
            roots.append(child.name)
        elif child.is_dir() and (child / "build.gradle.kts").is_file():
            roots.append(child.name)
    return roots


def patterns_for(path: str, modules: list[str]) -> list[str]:
    normalized = path.strip().replace("\\", "/")
    if not normalized or normalized.endswith("/"):
        return []
    suffix = Path(normalized).suffix.lower()
    if suffix in SKIP_SUFFIXES:
        return []
    found = [normalized]
    for module in modules:
        prefix = module + "/"
        if normalized.startswith(prefix):
            found.append(normalized[len(prefix):])
            break
    return found


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: diff_inclusions.py REPO", file=sys.stderr)
        return 2
    repo = Path(sys.argv[1])
    modules = module_roots(repo)
    patterns: list[str] = []
    seen: set[str] = set()
    file_count = 0
    for line in sys.stdin:
        matched = patterns_for(line, modules)
        if matched:
            file_count += 1
        for pattern in matched:
            if "," in pattern:
                print(f"Skipping path that contains a comma: {pattern}", file=sys.stderr)
                continue
            if pattern not in seen:
                seen.add(pattern)
                patterns.append(pattern)
    sys.stdout.write(",".join(patterns))
    print(f"Committed files to scan: {file_count}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
