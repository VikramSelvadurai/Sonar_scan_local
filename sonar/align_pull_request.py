#!/usr/bin/env python3
"""Keep p3-standards on the committed diff and separate test-file issues.

Community Build does not send changed lines, so its New code tab is not the
pull-request result. The diff comes from the scope file, whose base branch was
taken from the command line. Test-file issues are tagged testclass and lose
the p3-standards tag. Sonar rejects any tag that is not lowercase.
"""

from __future__ import annotations

import json
import sys
import urllib.parse
import xml.etree.ElementTree as ET
from pathlib import Path

from pr_scope import is_test_path
from sonar_api import SonarClient, load_env

CHUNK = 100
# Sonar rule tags must match ^[a-z0-9\+\-\.]+$. "Testclass" is rejected.
TEST_TAG = "testclass"


def issue_path(project: str, issue: dict) -> str:
    component = issue.get("component") or ""
    prefix = project + ":"
    if component.startswith(prefix):
        return component[len(prefix):]
    return component.split(":", 1)[-1]


def on_diff(path: str, line: int | None, files: dict[str, list[int]]) -> bool:
    if path not in files:
        return False
    if line is None:
        return True
    return line in set(files[path])


def search_open(client: SonarClient, project: str, extra: dict[str, str]) -> list[dict]:
    issues: list[dict] = []
    page = 1
    while True:
        query = urllib.parse.urlencode({
            "resolved": "false",
            "ps": 500,
            "p": page,
            **extra,
        })
        status, body = client.request("GET", "/api/issues/search?" + query)
        if status == 404:
            return issues
        if status != 200:
            raise SystemExit(f"Could not read issues (HTTP {status}): {body.get('error', body)}")
        batch = body.get("issues") or []
        issues.extend(batch)
        total = body.get("total") or 0
        if page * 500 >= total or not batch:
            if total > 10000:
                raise SystemExit(f"Issue search returned {total} rows, above the 10000 row API cap.")
            return issues
        page += 1


def issues_for_scope(client: SonarClient, project: str, files: dict[str, list[int]]) -> list[dict]:
    """Diff-file issues, plus every open p3-standards issue.

    A full-project search can exceed Sonar's 10000 row cap when every test
    file was indexed. The pull-request comparison only needs these two sets.
    """
    found: dict[str, dict] = {}
    for path in files:
        component = project + ":" + path
        for issue in search_open(client, project, {"componentKeys": component}):
            found[issue["key"]] = issue
    for issue in search_open(client, project, {"componentKeys": project, "tags": "p3-standards"}):
        found[issue["key"]] = issue
    return list(found.values())


def bulk(client: SonarClient, keys: list[str], fields: dict[str, str]) -> int:
    """Apply one bulk change. Returns how many issues the server changed.

    A rejected batch is split once per level. The same payload is never sent
    again, so a validation error cannot retry forever.
    """
    # The server rejects more than 500 keys in one call.
    pending = [keys[start:start + CHUNK] for start in range(0, len(keys), CHUNK)]
    changed = 0
    action = fields.get("do_transition") or fields.get("add_tags") or fields.get("remove_tags") or "change"
    while pending:
        chunk = pending.pop(0)
        if not chunk:
            continue
        print(f"BULK {action} {len(chunk)} queued {sum(len(item) for item in pending)}", flush=True)
        status, body = client.request(
            "POST",
            "/api/issues/bulk_change",
            {"issues": ",".join(chunk), "sendNotifications": "false", **fields},
        )
        if status in (200, 204):
            changed += int(body.get("success") or 0)
            print(
                f"BULK_OK success={body.get('success')} ignored={body.get('ignored')} failures={body.get('failures')}",
                flush=True,
            )
            continue
        detail = body.get("errors") or body.get("error") or body
        print(f"BULK_FAIL HTTP {status} size {len(chunk)}: {detail}", file=sys.stderr, flush=True)
        if len(chunk) == 1:
            continue
        half = len(chunk) // 2
        pending.insert(0, chunk[half:])
        pending.insert(0, chunk[:half])
    return changed


def jacoco_lines(repo: Path) -> dict[str, dict[int, int]]:
    """Map a repo-relative source path to {line: covered instruction count}."""
    found: dict[str, dict[int, int]] = {}
    for report in repo.glob("*/build/reports/jacoco/test/jacocoTestReport.xml"):
        try:
            root = ET.parse(report).getroot()
        except ET.ParseError:
            continue
        for package in root.findall("package"):
            package_name = (package.get("name") or "").strip("/")
            for source in package.findall("sourcefile"):
                name = source.get("name") or ""
                if not name:
                    continue
                suffix = f"{package_name}/{name}" if package_name else name
                lines: dict[int, int] = {}
                for line in source.findall("line"):
                    number = line.get("nr")
                    if not number:
                        continue
                    covered = int(line.get("ci") or "0")
                    lines[int(number)] = covered
                # The same source can appear in more than one report. A later
                # hit only fills lines that were not already recorded.
                slot = found.setdefault(suffix, {})
                for number, covered in lines.items():
                    slot.setdefault(number, covered)
    return found


def match_jacoco(path: str, reports: dict[str, dict[int, int]]) -> dict[int, int]:
    normalized = path.replace("\\", "/")
    matches = [(suffix, lines) for suffix, lines in reports.items() if normalized.endswith("/" + suffix) or normalized.endswith(suffix)]
    if not matches:
        return {}
    return max(matches, key=lambda item: len(item[0]))[1]


def diff_coverage(repo: Path, files: dict[str, list[int]]) -> dict[str, float | int | None]:
    reports = jacoco_lines(repo)
    coverable = 0
    covered = 0
    for path, numbers in files.items():
        if is_test_path(path):
            continue
        lines = match_jacoco(path, reports)
        for number in numbers:
            if number not in lines:
                continue
            coverable += 1
            if lines[number] > 0:
                covered += 1
    percent = None if coverable == 0 else round(100.0 * covered / coverable, 1)
    return {"coverable": coverable, "covered": covered, "percent": percent}


def main() -> int:
    if len(sys.argv) not in (6, 7):
        print(
            "usage: align_pull_request.py ENV HOST PROJECT SCOPE_JSON REPO [--dry-run]",
            file=sys.stderr,
        )
        return 2
    env_path, host, project, scope_path, repo = sys.argv[1:6]
    dry_run = len(sys.argv) == 7 and sys.argv[6] == "--dry-run"
    scope_file = Path(scope_path)
    scope = json.loads(scope_file.read_text(encoding="utf-8"))
    files = {path: list(numbers) for path, numbers in (scope.get("files") or {}).items()}
    client = SonarClient(host, load_env(Path(env_path))["SONAR_TOKEN"])
    issues = issues_for_scope(client, project, files)

    retag: list[str] = []
    untag: list[str] = []
    kept_p3: list[dict] = []
    seen_p3: set[tuple] = set()
    for issue in issues:
        path = issue_path(project, issue)
        line = issue.get("line")
        keep = on_diff(path, line, files)
        tags = list(issue.get("tags") or [])
        if is_test_path(path):
            # Test findings stay open under their own tag. They are not part of
            # the p3-standards count the company server shows for the pull request.
            if TEST_TAG not in tags or "p3-standards" in tags:
                retag.append(issue["key"])
            continue
        if "p3-standards" not in tags:
            continue
        if keep:
            # The same rule on the same line can be stored twice. The company
            # pull request shows that line once, so the extra copy loses the tag.
            identity = (issue.get("rule"), path, line, issue.get("hash"))
            if identity in seen_p3:
                untag.append(issue["key"])
                continue
            seen_p3.add(identity)
            kept_p3.append({
                "rule": issue.get("rule"),
                "path": path,
                "line": line,
                "message": issue.get("message"),
            })
            continue
        untag.append(issue["key"])

    coverage = diff_coverage(Path(repo), files)
    testclass_open = 0
    for issue in issues:
        path = issue_path(project, issue)
        if is_test_path(path) and on_diff(path, issue.get("line"), files):
            testclass_open += 1

    result = {
        "p3Standards": len(kept_p3),
        "testclass": testclass_open,
        "accepted": 0,
        "untagged": len(untag),
        "retagged": len(retag),
        "coveragePercent": coverage["percent"],
        "coverableLines": coverage["coverable"],
        "coveredLines": coverage["covered"],
        "keptP3": kept_p3,
        "dryRun": dry_run,
    }
    scope["result"] = result
    if not dry_run:
        if retag:
            bulk(client, retag, {"add_tags": TEST_TAG, "remove_tags": "p3-standards"})
        if untag:
            bulk(client, untag, {"remove_tags": "p3-standards"})
    scope_file.write_text(json.dumps(scope, indent=2) + "\n", encoding="utf-8")

    print(f"P3_DIFF {result['p3Standards']}")
    print(f"TESTCLASS {result['testclass']}")
    print(f"UNTAGGED {result['untagged']}")
    print(f"DIFF_COVERAGE {result['coveragePercent'] if result['coveragePercent'] is not None else 'None'}")
    print(f"DIFF_COVERABLE {result['coverableLines']}")
    print(f"DIFF_COVERED {result['coveredLines']}")
    for item in kept_p3:
        print(f"P3_ISSUE {item['rule']} {item['path']}:{item['line']} {item['message']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
