#!/usr/bin/env python3
"""Point a scan copy at the Sonar Gradle plugin that works on Gradle 9."""

from __future__ import annotations

import re
import sys
from pathlib import Path

VERSION = "7.6.0.18749"
VERSION_PATTERN = re.compile(
    r"""(id\s*\(?\s*["']org\.sonarqube["']\s*\)?\s+version\s+["'])[^"']+(["'])"""
)


def gradle_files(root: Path) -> list[Path]:
    found = []
    for name in ("settings.gradle", "settings.gradle.kts", "build.gradle", "build.gradle.kts"):
        path = root / name
        if path.is_file():
            found.append(path)
    return found


def mentions_plugin(root: Path) -> bool:
    for path in gradle_files(root):
        if "org.sonarqube" in path.read_text(encoding="utf-8", errors="replace"):
            return True
    return False


def ensure_plugin(text: str, kotlin: bool) -> tuple[str, str]:
    updated, count = VERSION_PATTERN.subn(lambda match: match.group(1) + VERSION + match.group(2), text)
    if count:
        if updated == text:
            return updated, f"org.sonarqube is already {VERSION}"
        return updated, f"set org.sonarqube to {VERSION}"

    plugin_line = (
        f'id("org.sonarqube") version "{VERSION}"'
        if kotlin
        else f'id "org.sonarqube" version "{VERSION}"'
    )
    marker = re.search(r"pluginManagement\s*\{", text)
    if marker:
        plugins = re.search(r"plugins\s*\{", text[marker.end() :])
        if plugins:
            at = marker.end() + plugins.end()
            return text[:at] + "\n        " + plugin_line + text[at:], f"added org.sonarqube {VERSION}"
        return text, "pluginManagement has no plugins block"

    block = (
        "pluginManagement {\n"
        "    plugins {\n"
        f"        {plugin_line}\n"
        "    }\n"
        "    repositories {\n"
        "        gradlePluginPortal()\n"
        "        mavenCentral()\n"
        "    }\n"
        "}\n\n"
    )
    return block + text, f"added pluginManagement for org.sonarqube {VERSION}"


def patch(root: Path) -> str:
    settings = None
    for name in ("settings.gradle", "settings.gradle.kts"):
        candidate = root / name
        if candidate.is_file():
            settings = candidate
            break
    if settings is None:
        if not mentions_plugin(root):
            return "no Gradle Sonar plugin in this copy"
        settings = root / "settings.gradle"
        settings.write_text("", encoding="utf-8")

    original = settings.read_text(encoding="utf-8", errors="replace")
    if "org.sonarqube" not in original and not mentions_plugin(root):
        return "no Gradle Sonar plugin in this copy"

    updated, message = ensure_plugin(original, settings.suffix == ".kts")
    if updated != original:
        settings.write_text(updated, encoding="utf-8")
        return f"{settings.name}: {message}"
    return f"{settings.name}: {message}"


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: patch_gradle.py ROOT", file=sys.stderr)
        return 2
    print(patch(Path(sys.argv[1])))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
