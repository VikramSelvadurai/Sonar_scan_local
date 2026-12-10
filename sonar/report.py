#!/usr/bin/env python3
"""Write a Markdown and JSON report for a finished local scan."""

from __future__ import annotations

import base64
import json
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

from new_code_period import project_branch
from sonar_api import SonarClient

METRICS = (
    "ncloc,coverage,duplicated_lines_density,bugs,vulnerabilities,"
    "code_smells,security_hotspots,new_lines,new_coverage,"
    "new_duplicated_lines_density,new_violations,new_bugs,"
    "new_vulnerabilities,new_code_smells,new_security_hotspots"
)


def load_env(path: Path) -> dict[str, str]:
    values = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        values[key] = value
    return values


def get(host: str, token: str, path: str):
    auth = base64.b64encode((token + ":").encode()).decode()
    request = urllib.request.Request(host + path, headers={"Authorization": "Basic " + auth})
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return response.status, json.loads(response.read().decode())
    except urllib.error.HTTPError as error:
        body = error.read().decode(errors="replace")[:500]
        return error.code, {"error": body}


def facet_map(facets: list, name: str) -> dict[str, int]:
    for facet in facets:
        if facet.get("property") == name:
            return {item["val"]: item["count"] for item in facet.get("values", [])}
    return {}


def main() -> int:
    if len(sys.argv) not in (8, 9):
        print(
            "usage: report.py ENV HOST PROJECT_KEY PROJECT_NAME BRANCH COMMIT OUTPUT [new-code]",
            file=sys.stderr,
        )
        return 2
    env_path, host, project_key, project_name, branch, commit, output = sys.argv[1:8]
    scope = None
    if len(sys.argv) == 9 and sys.argv[8] != "new-code":
        scope = json.loads(Path(sys.argv[8]).read_text(encoding="utf-8"))
    new_code_only = scope is not None or (len(sys.argv) == 9 and sys.argv[8] == "new-code")
    diff_result = (scope or {}).get("result") or {}
    env = load_env(Path(env_path))
    token = env["SONAR_TOKEN"]
    out = Path(output)
    out.parent.mkdir(parents=True, exist_ok=True)

    gate_status, gate = get(
        host,
        token,
        "/api/qualitygates/project_status?projectKey=" + urllib.parse.quote(project_key),
    )
    measure_status, measures = get(
        host,
        token,
        "/api/measures/component?component="
        + urllib.parse.quote(project_key)
        + "&metricKeys="
        + METRICS,
    )
    issue_status, issues = get(
        host,
        token,
        "/api/issues/search?componentKeys="
        + urllib.parse.quote(project_key)
        + "&resolved=false&ps=20&facets=severities,types"
        + ("&inNewCodePeriod=true" if new_code_only and not diff_result else ""),
    )

    metric_values = {}
    if measure_status == 200:
        for item in measures.get("component", {}).get("measures", []):
            value = item.get("value")
            if value is None and isinstance(item.get("period"), dict):
                value = item["period"].get("value")
            metric_values[item.get("metric")] = value

    p3_new = None
    new_code_type = ""
    new_code_value = ""
    if new_code_only:
        p3_status, p3_issues = get(
            host,
            token,
            "/api/issues/search?componentKeys="
            + urllib.parse.quote(project_key)
            + "&resolved=false&tags=p3-standards&inNewCodePeriod=true&ps=1",
        )
        if p3_status == 200:
            p3_new = p3_issues.get("total")
        # Ask the server which branch key it stored. Do not assume a name.
        server_branch = ""
        try:
            server_branch = project_branch(SonarClient(host, token), project_key)
        except SystemExit as error:
            print(str(error), file=sys.stderr)
        period_query = {"project": project_key}
        if server_branch:
            period_query["branch"] = server_branch
        period_status, period = get(
            host,
            token,
            "/api/new_code_periods/show?" + urllib.parse.urlencode(period_query),
        )
        if period_status == 200:
            current = period.get("newCodePeriod") or period
            new_code_type = current.get("type") or ""
            new_code_value = current.get("value") or ""

    conditions = []
    gate_value = "UNKNOWN"
    if gate_status == 200:
        project_status = gate.get("projectStatus", {})
        gate_value = project_status.get("status", "UNKNOWN")
        conditions = project_status.get("conditions", [])

    severities = facet_map(issues.get("facets", []), "severities") if issue_status == 200 else {}
    types = facet_map(issues.get("facets", []), "types") if issue_status == 200 else {}
    total_issues = issues.get("total", 0) if issue_status == 200 else None
    examples = []
    if issue_status == 200:
        for issue in issues.get("issues", []):
            examples.append(
                {
                    "severity": issue.get("severity"),
                    "type": issue.get("type"),
                    "rule": issue.get("rule"),
                    "component": issue.get("component"),
                    "line": issue.get("line"),
                    "message": issue.get("message"),
                }
            )

    generated = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")
    dashboard = f"{host}/dashboard?id={urllib.parse.quote(project_key)}"
    issues_page = dashboard.replace("/dashboard?", "/project/issues?", 1)
    testclass_page = ""
    if diff_result:
        issues_page += "&issueStatuses=OPEN,CONFIRMED,REOPENED&tags=p3-standards"
        testclass_page = issues_page.replace("tags=p3-standards", "tags=testclass")
        p3_new = diff_result.get("p3Standards")
    elif new_code_only:
        issues_page += "&inNewCodePeriod=true&issueStatuses=OPEN,CONFIRMED&tags=p3-standards"
    payload = {
        "generatedAt": generated,
        "host": host,
        "projectKey": project_key,
        "projectName": project_name,
        "branch": branch,
        "commit": commit,
        "dashboard": dashboard,
        "issuesPage": issues_page,
        "newCodeOnly": new_code_only,
        "qualityGate": gate_value,
        "conditions": conditions,
        "measures": metric_values,
        "issueCount": total_issues,
        "p3StandardsOnNewCode": p3_new,
        "pullRequest": diff_result,
        "newCodeType": new_code_type,
        "newCodeValue": new_code_value,
        "issuesBySeverity": severities,
        "issuesByType": types,
        "sampleIssues": examples,
    }
    json_path = out.with_suffix(".json")
    json_path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")

    lines = [
        f"# Sonar report: {project_name}",
        "",
        f"- Generated: {generated}",
        f"- Branch: `{branch}`",
        f"- Commit: `{commit}`",
        f"- Project key: `{project_key}`",
        f"- Quality gate: **{gate_value}**",
        f"- Dashboard: {dashboard}",
        f"- Issues: {issues_page}",
        "",
        "## Measures",
        "",
        "| Measure | Value |",
        "|---|---|",
    ]
    if diff_result:
        base_name = (scope or {}).get("base") or ""
        coverage = diff_result.get("coveragePercent")
        coverage_text = "n/a" if coverage is None else f"{coverage}%"
        lines.insert(6, f"- Scope: committed diff against `{base_name}`")
        lines.insert(7, f"- P3 standards on the pull request: **{diff_result.get('p3Standards', 'n/a')}**")
        lines.insert(8, f"- testclass issues on the pull request: **{diff_result.get('testclass', 'n/a')}**")
        lines.insert(9, f"- Coverage on pull request lines: **{coverage_text}** ({diff_result.get('coveredLines', 0)}/{diff_result.get('coverableLines', 0)} coverable lines)")
        if testclass_page:
            lines.insert(10, f"- testclass: {testclass_page}")
        labels = [
            ("ncloc", "Lines of code in the upload"),
            ("coverage", "Overall coverage % on the upload"),
            ("new_lines", "Lines the Community scanner marked new"),
            ("new_coverage", "New coverage % on the overview"),
        ]
    elif new_code_only:
        lines.insert(6, "- Scope: new code, the committed diff against the base branch")
        lines.insert(7, f"- New code definition: `{new_code_type or 'unknown'}` `{new_code_value}`")
        lines.insert(8, f"- P3 standards on new code: **{p3_new if p3_new is not None else 'n/a'}**")
        lines.insert(9, f"- New coverage: **{metric_values.get('new_coverage', 'n/a')}%**")
        labels = [
            ("new_lines", "New lines"),
            ("new_coverage", "New coverage %"),
            ("new_duplicated_lines_density", "New duplicated lines %"),
            ("new_violations", "New violations"),
            ("new_bugs", "New bugs"),
            ("new_vulnerabilities", "New vulnerabilities"),
            ("new_code_smells", "New code smells"),
            ("new_security_hotspots", "New security hotspots"),
        ]
    else:
        labels = [
            ("ncloc", "Lines of code"),
            ("coverage", "Coverage %"),
            ("duplicated_lines_density", "Duplicated lines %"),
            ("bugs", "Bugs"),
            ("vulnerabilities", "Vulnerabilities"),
            ("code_smells", "Code smells"),
            ("security_hotspots", "Security hotspots"),
        ]
    for key, label in labels:
        lines.append(f"| {label} | {metric_values.get(key, 'n/a')} |")
    lines.extend(["", "## Quality gate", ""])
    if conditions:
        lines.extend(["| Metric | Operator | Threshold | Actual | Status |", "|---|---|---|---|---|"])
        for condition in conditions:
            lines.append(
                "| {metricKey} | {comparator} | {errorThreshold} | {actualValue} | {status} |".format(
                    **{field: condition.get(field, "") for field in (
                        "metricKey", "comparator", "errorThreshold", "actualValue", "status"
                    )}
                )
            )
    else:
        lines.append("No quality gate result was returned. The analysis may still be processing.")
    if diff_result:
        lines.extend(["", "## P3 standards on the pull request", ""])
        kept = diff_result.get("keptP3") or []
        if kept:
            for issue in kept:
                where = issue.get("path") or ""
                if issue.get("line"):
                    where += f":{issue['line']}"
                lines.append(f"- `{issue.get('rule')}` {issue.get('message')} ({where})")
        else:
            lines.append("No p3-standards issues are open on the committed diff.")
        lines.extend([
            "",
            "## Why the overview New code card is empty",
            "",
            "JaCoCo XML was imported. The overall coverage row above is that import, measured on every uploaded line.",
            "The overview New code card uses only lines the scanner marked as new.",
            "This Community Build does not send pull-request changed lines, so that card stays empty even when the JaCoCo files exist.",
            "The coverage percentage at the top is calculated from those JaCoCo reports on the committed pull-request lines.",
            "Test-file issues use the tag `testclass`. Sonar rejects `Testclass` because a tag must be lowercase.",
            "",
        ])
    lines.extend(["", "## Open issues on new code" if new_code_only and not diff_result else "## Open issues in the upload", ""])
    lines.append(f"Total open issues: {total_issues if total_issues is not None else 'n/a'}")
    if severities:
        lines.append("By severity: " + ", ".join(f"{name} {count}" for name, count in sorted(severities.items())))
    if types:
        lines.append("By type: " + ", ".join(f"{name} {count}" for name, count in sorted(types.items())))
    lines.extend(["", "## Sample issues", ""])
    if examples:
        for issue in examples:
            where = issue["component"] or ""
            if issue["line"]:
                where += f":{issue['line']}"
            lines.append(f"- `{issue['severity']}` `{issue['rule']}` {issue['message']} ({where})")
    else:
        lines.append("No issue sample was returned.")
    lines.append("")
    out.write_text("\n".join(lines), encoding="utf-8")
    print(out)
    print(json_path)
    print(f"QUALITY_GATE {gate_value}")
    if diff_result:
        coverage = diff_result.get("coveragePercent")
        print(f"P3_DIFF {diff_result.get('p3Standards', 'None')}")
        print(f"TESTCLASS {diff_result.get('testclass', 'None')}")
        print(f"DIFF_COVERAGE {coverage if coverage is not None else 'None'}")
        print(f"DIFF_COVERABLE {diff_result.get('coverableLines', 'None')}")
        print(f"DIFF_COVERED {diff_result.get('coveredLines', 'None')}")
    elif new_code_only:
        print(f"P3_NEW_ISSUES {p3_new if p3_new is not None else 'None'}")
        print(f"NEW_LINES {metric_values.get('new_lines', 'None')}")
        print(f"NEW_COVERAGE {metric_values.get('new_coverage', 'None')}")
        print(f"NEW_CODE_TYPE {new_code_type or 'None'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
