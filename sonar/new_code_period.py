#!/usr/bin/env python3
"""Set the new-code reference to the base branch from the command line.

The Sonar branch key is read from the server. This file does not name a branch.
"""

from __future__ import annotations

import json
import sys
import urllib.parse
from pathlib import Path

from sonar_api import SonarClient, load_env


def project_branch(client: SonarClient, project: str) -> str:
    status, body = client.request(
        "GET",
        "/api/project_branches/list?project=" + urllib.parse.quote(project),
    )
    if status != 200:
        raise SystemExit(
            f"The server did not return a branch for {project} (HTTP {status}). "
            "The base branch still comes from the command line, but the new-code "
            "period needs the branch key the server is using."
        )
    branches = body.get("branches") or []
    marked = [branch for branch in branches if branch.get("isMain")]
    if len(marked) == 1:
        return marked[0]["name"]
    if len(branches) == 1:
        return branches[0]["name"]
    names = ", ".join(branch.get("name", "") for branch in branches) or "none"
    raise SystemExit(
        "The server did not identify one default branch "
        f"({names}). Refusing to guess a branch name."
    )


def set_reference(client: SonarClient, project: str, branch: str, base: str) -> None:
    status, body = client.request(
        "POST",
        "/api/new_code_periods/set",
        {
            "project": project,
            "branch": branch,
            "type": "REFERENCE_BRANCH",
            "value": base,
        },
    )
    if status not in (200, 204):
        detail = body.get("error") or body
        raise SystemExit(f"Sonar rejected the new-code base branch {base} (HTTP {status}): {detail}")
    query = urllib.parse.urlencode({"project": project, "branch": branch})
    status, shown = client.request("GET", "/api/new_code_periods/show?" + query)
    if status != 200 or shown.get("type") != "REFERENCE_BRANCH" or shown.get("value") != base:
        raise SystemExit(
            f"New code on the server branch {branch} is not the base branch {base}: {shown}"
        )


def main() -> int:
    if len(sys.argv) != 5:
        print("usage: new_code_period.py ENV HOST PROJECT BASE", file=sys.stderr)
        return 2
    env_path, host, project, base = sys.argv[1:5]
    client = SonarClient(host, load_env(Path(env_path))["SONAR_TOKEN"])
    branch = project_branch(client, project)
    set_reference(client, project, branch, base)
    print(f"SERVER_BRANCH {branch}")
    print(f"REFERENCE {base}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
