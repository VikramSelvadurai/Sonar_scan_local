#!/usr/bin/env python3
"""Check or install the local SonarQube used by prerequisites.sh.

Nothing in this file contacts the company SonarQube server.
"""

from __future__ import annotations

import base64
import json
import os
import secrets
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent
HOST = "http://127.0.0.1:9000"
ENV_PATH = Path.home() / ".config" / "ads" / "sonar.env"
PLUGIN_DIR = ROOT / "plugins"
PROFILE_DIR = ROOT / "profiles"
COMPOSE_FILE = ROOT / "docker-compose.yml"
PUBLIC_PLUGINS = {
    "checkstyle-sonar-plugin-13.4.1.jar":
        "https://github.com/checkstyle/sonar-checkstyle/releases/download/13.4.1/checkstyle-sonar-plugin-13.4.1.jar",
    "sonar-findbugs-plugin-4.6.0.jar":
        "https://github.com/spotbugs/sonar-findbugs/releases/download/v4.6.0/sonar-findbugs-plugin-v4.6.0.jar",
    "sonar-pmd-plugin-4.2.1.jar":
        "https://github.com/jborgers/sonar-pmd/releases/download/4.2.1/sonar-pmd-plugin-4.2.1.jar",
}
REQUIRED_PLUGIN_KEYS = ("p3JavaRules", "checkstyle", "findbugs", "pmd")
GATE_CONDITIONS = (
    ("new_coverage", "LT", "90"),
    ("new_duplicated_lines_density", "GT", "3"),
    ("new_security_hotspots_reviewed", "LT", "100"),
    ("new_violations", "GT", "0"),
    ("new_software_quality_maintainability_rating", "GT", "1"),
    ("new_software_quality_reliability_rating", "GT", "1"),
    ("new_software_quality_security_rating", "GT", "1"),
)


def docker_base() -> list[str]:
    if shutil.which("docker") is None:
        raise SystemExit("Docker is not installed.")
    if subprocess.call(["docker", "info"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) == 0:
        return ["docker"]
    if subprocess.call(["sudo", "docker", "info"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) == 0:
        return ["sudo", "docker"]
    subprocess.run(["sudo", "systemctl", "enable", "--now", "docker"], check=False)
    if subprocess.call(["sudo", "docker", "info"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) == 0:
        return ["sudo", "docker"]
    raise SystemExit("Docker is installed, but the Docker service did not start. Check: sudo systemctl status docker")


def run(cmd: list[str], **kwargs) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, check=True, text=True, **kwargs)


def compose(args: list[str]) -> None:
    run(docker_base() + ["compose", "-f", str(COMPOSE_FILE), "--project-directory", str(ROOT), *args])


def http(user: str, password: str, path: str, data: dict | None = None, files=None, method: str | None = None):
    auth = base64.b64encode(f"{user}:{password}".encode()).decode()
    headers = {"Authorization": "Basic " + auth}
    body = None
    if files:
        boundary = "----ads" + secrets.token_hex(8)
        chunks = []
        for name, filename, content, ctype in files:
            chunks.append(
                f"--{boundary}\r\n"
                f'Content-Disposition: form-data; name="{name}"; filename="{filename}"\r\n'
                f"Content-Type: {ctype}\r\n\r\n".encode()
                + content
                + b"\r\n"
            )
        body = b"".join(chunks) + f"--{boundary}--\r\n".encode()
        headers["Content-Type"] = f"multipart/form-data; boundary={boundary}"
    elif data is not None:
        body = urllib.parse.urlencode(data).encode()
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    verb = method or ("POST" if data is not None or files else "GET")
    request = urllib.request.Request(HOST + path, data=body, headers=headers, method=verb)
    try:
        with urllib.request.urlopen(request, timeout=120) as response:
            raw = response.read()
            return response.status, raw
    except urllib.error.HTTPError as error:
        return error.code, error.read()


def public_status() -> str:
    try:
        with urllib.request.urlopen(HOST + "/api/system/status", timeout=5) as response:
            payload = json.loads(response.read().decode())
            return payload.get("status", "UNKNOWN")
    except Exception:
        return "DOWN"


def wait_until_up(timeout_s: int = 450) -> None:
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        if public_status() == "UP":
            return
        time.sleep(5)
    raise SystemExit("SonarQube did not become UP at http://127.0.0.1:9000")


def read_env() -> dict[str, str]:
    values: dict[str, str] = {}
    if not ENV_PATH.exists():
        return values
    for line in ENV_PATH.read_text(encoding="utf-8").splitlines():
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        values[key] = value
    return values


def write_env(token: str, password: str) -> None:
    ENV_PATH.parent.mkdir(parents=True, exist_ok=True)
    ENV_PATH.write_text(
        "SONAR_HOST_URL=http://127.0.0.1:9000\n"
        f"SONAR_TOKEN={token}\n"
        f"SONAR_ADMIN_PASSWORD={password}\n"
        "SONAR_PROJECT_KEY=ADS_BE\n",
        encoding="utf-8",
    )
    os.chmod(ENV_PATH, 0o600)


def token_works(token: str) -> bool:
    status, body = http(token, "", "/api/authentication/validate")
    return status == 200 and b'"valid":true' in body


def plugin_keys(user: str, password: str) -> set[str]:
    status, body = http(user, password, "/api/plugins/installed")
    if status != 200:
        return set()
    payload = json.loads(body.decode() or "{}")
    return {item.get("key", "") for item in payload.get("plugins", [])}


def profile_ready(user: str, password: str) -> bool:
    status, body = http(user, password, "/api/qualityprofiles/search?language=java")
    if status != 200:
        return False
    profiles = json.loads(body.decode()).get("profiles", [])
    for profile in profiles:
        if profile.get("name") == "P3 Java" and profile.get("isDefault") and profile.get("activeRuleCount", 0) >= 1866:
            return True
    return False


def sonar_ready() -> bool:
    if public_status() != "UP":
        return False
    env = read_env()
    token = env.get("SONAR_TOKEN", "")
    if not token or not token_works(token):
        return False
    keys = plugin_keys(token, "")
    if not set(REQUIRED_PLUGIN_KEYS).issubset(keys):
        return False
    return profile_ready(token, "")


def download_public_plugins() -> None:
    PLUGIN_DIR.mkdir(parents=True, exist_ok=True)
    for name, url in PUBLIC_PLUGINS.items():
        dest = PLUGIN_DIR / name
        if dest.is_file() and dest.stat().st_size > 0:
            print(f"Plugin already downloaded: {name}")
            continue
        print(f"Downloading {name} ...")
        partial = dest.with_suffix(dest.suffix + ".partial")
        urllib.request.urlretrieve(url, partial)
        partial.replace(dest)


def require_custom_plugin() -> None:
    jar = PLUGIN_DIR / "p3JavaRules.jar"
    if jar.is_file() and jar.stat().st_size > 0:
        return
    raise SystemExit(
        "The custom plugin sonar/plugins/p3JavaRules.jar is missing.\n"
        "It is part of this repository. Run git pull, then run prerequisites.sh again."
    )


def plugins_on_disk_are_loaded() -> bool:
    env = read_env()
    token = env.get("SONAR_TOKEN", "")
    password = env.get("SONAR_ADMIN_PASSWORD", "")
    if token and token_works(token):
        return set(REQUIRED_PLUGIN_KEYS).issubset(plugin_keys(token, ""))
    if password:
        status, _ = http("admin", password, "/api/authentication/validate")
        if status == 200:
            return set(REQUIRED_PLUGIN_KEYS).issubset(plugin_keys("admin", password))
    return False


def install_plugins_into_container() -> None:
    if public_status() == "UP" and plugins_on_disk_are_loaded():
        print("Analyzers are already loaded.")
        return
    print("Copying analyzers into SonarQube ...")
    base = docker_base()
    for jar in sorted(PLUGIN_DIR.glob("*.jar")):
        run(base + ["cp", str(jar), f"ads-local-sonarqube:/opt/sonarqube/extensions/plugins/{jar.name}"])
    print("Restarting SonarQube so the analyzers load ...")
    run(base + ["restart", "ads-local-sonarqube"], stdout=subprocess.DEVNULL)
    # Wait until the restart has actually taken the port down, then back up.
    deadline = time.time() + 60
    while time.time() < deadline and public_status() == "UP":
        time.sleep(2)
    wait_until_up()


def ensure_admin(env: dict[str, str]) -> tuple[str, str]:
    password = env.get("SONAR_ADMIN_PASSWORD") or secrets.token_urlsafe(18)
    status, _ = http(
        "admin",
        "admin",
        "/api/users/change_password",
        {"login": "admin", "previousPassword": "admin", "password": password},
    )
    if status in (200, 204):
        print("Admin password created.")
    else:
        check, body = http("admin", password, "/api/authentication/validate")
        if check != 200 or b'"valid":true' not in body:
            raise SystemExit("Could not log in as admin. Remove ~/.config/ads/sonar.env only if this is a fresh server, then run prerequisites.sh again.")
        print("Admin password already set.")
    token = env.get("SONAR_TOKEN", "")
    if token and token_works(token):
        print("Scan token already works.")
        return token, password
    http("admin", password, "/api/user_tokens/revoke", {"name": "ads-local"})
    status, body = http("admin", password, "/api/user_tokens/generate", {"name": "ads-local"})
    if status != 200:
        raise SystemExit(f"Could not create the scan token ({status}).")
    token = json.loads(body.decode())["token"]
    print("Scan token created.")
    return token, password


def restore_profiles(password: str) -> None:
    if profile_ready("admin", password):
        print("P3 Java profile is already active.")
        return
    for name in ("P3-Java.xml", "P3-Scala.xml"):
        xml = PROFILE_DIR / name
        print(f"Restoring {name} ...")
        status, body = http(
            "admin",
            password,
            "/api/qualityprofiles/restore",
            files=[("backup", xml.name, xml.read_bytes(), "application/xml")],
        )
        summary = body.decode(errors="replace")[:240]
        print(f"restore {name}: {status} {summary}")
        if status != 200:
            raise SystemExit(f"Could not restore {name}")
    for language, profile in (("java", "P3 Java"), ("scala", "P3 Scala"), ("jsp", "FindBugs Security JSP")):
        status, body = http(
            "admin",
            password,
            "/api/qualityprofiles/set_default",
            {"language": language, "qualityProfile": profile},
        )
        print(f"default {language}: {status} {body.decode(errors='replace')[:160]}")


def ensure_gate(password: str) -> None:
    status, body = http("admin", password, "/api/qualitygates/show?name=" + urllib.parse.quote("P3-New-Code-Gate"))
    if status == 404:
        status, body = http("admin", password, "/api/qualitygates/create", {"name": "P3-New-Code-Gate"})
        print(f"quality gate create: {status}")
        if status not in (200, 400):
            raise SystemExit("Could not create P3-New-Code-Gate")
        status, body = http("admin", password, "/api/qualitygates/show?name=" + urllib.parse.quote("P3-New-Code-Gate"))
    if status != 200:
        raise SystemExit(f"Could not read P3-New-Code-Gate ({status})")
    current = {item.get("metric"): item for item in json.loads(body.decode()).get("conditions", [])}
    for metric, op, error in GATE_CONDITIONS:
        existing = current.get(metric)
        if existing and existing.get("op") == op and str(existing.get("error")) == error:
            continue
        if existing:
            result, _ = http(
                "admin",
                password,
                "/api/qualitygates/update_condition",
                {"id": existing["id"], "metric": metric, "op": op, "error": error},
            )
            print(f"condition {metric}: updated {result}")
        else:
            result, _ = http(
                "admin",
                password,
                "/api/qualitygates/create_condition",
                {"gateName": "P3-New-Code-Gate", "metric": metric, "op": op, "error": error},
            )
            print(f"condition {metric}: created {result}")
    status, _ = http("admin", password, "/api/qualitygates/set_as_default", {"name": "P3-New-Code-Gate"})
    print(f"quality gate default: {status}")


def install() -> int:
    download_public_plugins()
    require_custom_plugin()
    if public_status() != "UP":
        print("Starting Postgres and SonarQube ...")
        compose(["up", "-d"])
        print("Waiting for SonarQube ...")
        wait_until_up()
    install_plugins_into_container()
    env = read_env()
    token, password = ensure_admin(env)
    write_env(token, password)
    restore_profiles(password)
    ensure_gate(password)
    if not sonar_ready():
        raise SystemExit("SonarQube is up, but the P3 Java profile is not ready.")
    print("SonarQube is up at http://127.0.0.1:9000")
    print("Username: admin")
    print(f"Password: SONAR_ADMIN_PASSWORD in {ENV_PATH}")
    return 0


def main() -> int:
    if len(sys.argv) != 2 or sys.argv[1] not in {"check", "install"}:
        print("usage: bootstrap.py check|install", file=sys.stderr)
        return 2
    if sys.argv[1] == "check":
        ready = sonar_ready()
        print("STATUS ready" if ready else "STATUS missing")
        return 0
    return install()


if __name__ == "__main__":
    raise SystemExit(main())
