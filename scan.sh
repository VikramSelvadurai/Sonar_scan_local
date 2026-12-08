#!/usr/bin/env bash
# Clone a Git repository and branch, scan that copy with the local SonarQube,
# and write a report. This does not modify the clone's original checkout
# outside Sonar_scan_local/work, and it does not upload to the company server.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SONAR_ENV_FILE:-${HOME}/.config/ads/sonar.env}"
JAVA_HOME_FILE="${HOME}/.config/ads/java-home"
HOST="http://127.0.0.1:9000"

usage() {
  cat <<EOF
Usage: ./scan.sh --repo GIT_URL --branch BRANCH
       ./scan.sh --repo GIT_URL --pr NUMBER
       ./scan.sh --repo GIT_URL --branch BRANCH --base BASE

  --repo     Git URL to clone, for example https://github.com/org/ADS_BE.git
  --branch   Branch to scan. For a pull request this is the head branch.
  --base     Base branch. With --branch, only committed changes are scanned.
  --pr       GitHub pull request number. The script reads its base and head.

A branch alone scans the whole branch. --pr or --base scans only files
committed on the head since it diverged from the base. Tests still run so
those files have coverage.

You can also pass the URL and the branch as the first two arguments.
If either value is missing, the script asks for it.

The scan copy is stored under ${ROOT}/work.
The report is written under ${ROOT}/reports.
EOF
}

say() {
  printf '%s\n' "$*" >&2
}

java_major() {
  local version major
  version="$(java -version 2>&1 | awk -F\" '/version/ { print $2; exit }')"
  major="${version%%.*}"
  if [[ "${major}" == "1" ]]; then
    major="$(printf '%s' "${version}" | cut -d. -f2)"
  fi
  printf '%s' "${major:-0}"
}

use_java_25() {
  if command -v java >/dev/null 2>&1 && [[ "$(java_major)" -ge 25 ]]; then
    return 0
  fi
  local home=""
  if [[ -f "${JAVA_HOME_FILE}" ]]; then
    home="$(head -1 "${JAVA_HOME_FILE}")"
  fi
  if [[ -x "${home}/bin/java" ]]; then
    export JAVA_HOME="${home}"
    export PATH="${JAVA_HOME}/bin:${PATH}"
    return 0
  fi
  say "Java 25 is required. Run ./prerequisites.sh first."
  exit 1
}

load_env() {
  if [[ ! -f "${ENV_FILE}" ]]; then
    say "Local SonarQube is not configured. Run ./prerequisites.sh first."
    exit 1
  fi
  set -a
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
  set +a
  case "${SONAR_HOST_URL:-}" in
    http://127.0.0.1:9000|http://localhost:9000) ;;
    *)
      say "Refusing SONAR_HOST_URL=${SONAR_HOST_URL}."
      say "This script only scans the local SonarQube at http://127.0.0.1:9000."
      exit 1
      ;;
  esac
  if [[ -z "${SONAR_TOKEN:-}" ]]; then
    say "SONAR_TOKEN is missing from ${ENV_FILE}. Run ./prerequisites.sh first."
    exit 1
  fi
}

require_sonar() {
  if ! curl -fsS -m 5 "${HOST}/api/system/status" | grep -q '"status":"UP"'; then
    say "Local SonarQube is not up. Run ./prerequisites.sh first."
    exit 1
  fi
}

sanitize() {
  printf '%s' "$1" | tr '/:@ ' '----' | tr -cd 'A-Za-z0-9._-'
}

repo_parts() {
  python3 - "$1" <<'PY'
import sys
url = sys.argv[1].rstrip("/")
if url.endswith(".git"):
    url = url[:-4]
if ":" in url and "://" not in url and "@" in url.split(":", 1)[0]:
    path = url.split(":", 1)[1]
else:
    path = url.split("://", 1)[-1]
    path = path.split("/", 1)[-1]
parts = [part for part in path.split("/") if part]
if len(parts) < 2:
    raise SystemExit(f"Could not read owner and repository from {sys.argv[1]}")
print(parts[-2])
print(parts[-1])
PY
}

checkout_branch() {
  local url="$1" branch="$2" dest="$3" base="${4:-}"
  mkdir -p "$(dirname "${dest}")"
  if [[ -n "${base}" ]]; then
    if [[ ! -d "${dest}/.git" ]]; then
      rm -rf "${dest}"
      say "Cloning ${url} ..."
      git clone --no-tags "${url}" "${dest}"
    else
      say "Updating ${dest} ..."
      git -C "${dest}" remote set-url origin "${url}"
      if git -C "${dest}" rev-parse --is-shallow-repository | grep -qx true; then
        say "Fetching full history so the committed diff can be calculated ..."
        git -C "${dest}" fetch --unshallow origin
      fi
    fi
    git -C "${dest}" fetch --no-tags origin \
      "+refs/heads/${branch}:refs/remotes/origin/${branch}" \
      "+refs/heads/${base}:refs/remotes/origin/${base}"
    git -C "${dest}" checkout -B "${branch}" "refs/remotes/origin/${branch}" >&2
  elif [[ -d "${dest}/.git" ]]; then
    say "Updating ${dest} to origin/${branch} ..."
    git -C "${dest}" remote set-url origin "${url}"
    git -C "${dest}" fetch --depth 1 origin "${branch}"
    git -C "${dest}" checkout -B "${branch}" FETCH_HEAD >&2
  else
    rm -rf "${dest}"
    say "Cloning ${url} branch ${branch} ..."
    git clone --depth 1 --branch "${branch}" --single-branch "${url}" "${dest}"
  fi
  git -C "${dest}" rev-parse HEAD
}

resolve_pull_request() {
  local repo_url="$1" pr_number="$2"
  python3 - "${repo_url}" "${pr_number}" <<'PY'
import json, os, sys, urllib.request
repo_url, pr_number = sys.argv[1], sys.argv[2]
url = repo_url.rstrip("/")
if url.endswith(".git"):
    url = url[:-4]
host_and_path = url.split("://", 1)[-1]
host, _, path = host_and_path.partition("/")
if host != "github.com":
    raise SystemExit("Pull request lookup supports github.com. Pass --branch and --base instead.")
parts = [part for part in path.split("/") if part]
if len(parts) < 2:
    raise SystemExit(f"Could not read owner and repository from {repo_url}")
api = f"https://api.github.com/repos/{parts[-2]}/{parts[-1]}/pulls/{pr_number}"
request = urllib.request.Request(api, headers={
    "Accept": "application/vnd.github+json",
    "User-Agent": "sonar-scan-local",
})
token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
if token:
    request.add_header("Authorization", "Bearer " + token)
try:
    with urllib.request.urlopen(request, timeout=30) as response:
        payload = json.loads(response.read().decode())
except Exception as error:
    raise SystemExit(
        f"Could not read pull request {pr_number}: {error}\n"
        "For a private repository, set GITHUB_TOKEN, or pass --branch and --base."
    )
print(payload["base"]["ref"])
print(payload["head"]["ref"])
PY
}

committed_inclusions() {
  local dest="$1" base="$2"
  local files
  if ! git -C "${dest}" rev-parse --verify --quiet "refs/remotes/origin/${base}" >/dev/null; then
    say "Base branch origin/${base} is not in the clone."
    exit 1
  fi
  files="$(git -C "${dest}" diff --name-only --diff-filter=ACMR "refs/remotes/origin/${base}...HEAD")"
  python3 "${ROOT}/sonar/diff_inclusions.py" "${dest}" <<<"${files}"
}

run_gradle() {
  local dest="$1" project_key="$2" project_name="$3" log="$4"
  python3 "${ROOT}/sonar/patch_gradle.py" "${dest}" || return 1
  local runner=""
  if [[ -x "${dest}/gradlew" ]]; then
    runner="./gradlew"
  elif [[ -f "${dest}/gradlew" ]]; then
    chmod +x "${dest}/gradlew"
    runner="./gradlew"
  else
    say "This repository has no gradlew wrapper, so it cannot be scanned as a Gradle build."
    return 1
  fi
  say "Running ${runner} test build, then sonar --info"
  say "The scan copy is ${dest}"
  (
    cd "${dest}"
    # SONAR_TOKEN and SONAR_HOST_URL are already exported. They are not put
    # on the Gradle command line.
    # `test` must be on the command line. ADS_BE ignores tests during a plain
    # build, and JaCoCo then writes build/reports/jacoco/test/jacocoTestReport.xml
    # for Sonar. Allure HTML is excluded because its CLI fails on Java 25.
    # --continue still writes coverage when one module's tests fail.
    set +e
    "${runner}" test build --continue --console=plain --stacktrace \
      -x sonar -x generateAllureReport -x allureSingleFile
    test_rc=$?
    set -e
    # --info is only on the scan. Gradle otherwise hides the scanner reason
    # and the task ends with "The analysis has failed" and no cause.
    scope=()
    if [[ -n "${SONAR_INCLUSIONS:-}" ]]; then
      scope+=("-Dsonar.inclusions=${SONAR_INCLUSIONS}")
    fi
    "${runner}" sonar --info --console=plain \
      -Dsonar.projectKey="${project_key}" \
      -Dsonar.projectName="${project_name}" \
      -Dsonar.qualitygate.wait=true \
      -Dsonar.qualitygate.timeout=7200 \
      "${scope[@]}"
    sonar_rc=$?
    if [[ "${sonar_rc}" -ne 0 ]]; then
      exit "${sonar_rc}"
    fi
    exit "${test_rc}"
  ) 2>&1 | tee "${log}"
}

run_maven() {
  local dest="$1" project_key="$2" project_name="$3" log="$4"
  local runner=""
  if [[ -x "${dest}/mvnw" || -f "${dest}/mvnw" ]]; then
    chmod +x "${dest}/mvnw"
    runner="./mvnw"
  elif command -v mvn >/dev/null 2>&1; then
    runner="mvn"
  else
    say "This repository has no Maven wrapper and mvn is not installed."
    return 1
  fi
  say "Running ${runner} verify, then sonar"
  (
    cd "${dest}"
    set +e
    ${runner} -B verify
    test_rc=$?
    set -e
    scope=()
    if [[ -n "${SONAR_INCLUSIONS:-}" ]]; then
      scope+=("-Dsonar.inclusions=${SONAR_INCLUSIONS}")
    fi
    ${runner} -B org.sonarsource.scanner.maven:sonar-maven-plugin:5.1.0.4751:sonar \
      -Dsonar.projectKey="${project_key}" \
      -Dsonar.projectName="${project_name}" \
      -Dsonar.qualitygate.wait=true \
      -Dsonar.qualitygate.timeout=7200 \
      "${scope[@]}"
    sonar_rc=$?
    if [[ "${sonar_rc}" -ne 0 ]]; then
      exit "${sonar_rc}"
    fi
    exit "${test_rc}"
  ) 2>&1 | tee "${log}"
}

REPO=""
BRANCH=""
BASE=""
PR=""
SONAR_INCLUSIONS=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo)
      REPO="${2:?--repo needs a Git URL}"
      shift 2
      ;;
    --branch)
      BRANCH="${2:?--branch needs a branch name}"
      shift 2
      ;;
    --base)
      BASE="${2:?--base needs a branch name}"
      shift 2
      ;;
    --pr)
      PR="${2:?--pr needs a pull request number}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    -*)
      say "Unknown argument: $1"
      usage >&2
      exit 2
      ;;
    *)
      if [[ -z "${REPO}" ]]; then
        REPO="$1"
      elif [[ -z "${BRANCH}" ]]; then
        BRANCH="$1"
      else
        say "Unexpected argument: $1"
        usage >&2
        exit 2
      fi
      shift
      ;;
  esac
done

if [[ -z "${REPO}" ]]; then
  read -r -p "Repository URL: " REPO
fi
if [[ -n "${PR}" ]]; then
  if [[ ! "${PR}" =~ ^[0-9]+$ ]]; then
    say "--pr must be a pull request number."
    exit 2
  fi
  mapfile -t PR_REFS < <(resolve_pull_request "${REPO}" "${PR}")
  if [[ "${#PR_REFS[@]}" -lt 2 || -z "${PR_REFS[0]}" || -z "${PR_REFS[1]}" ]]; then
    say "Could not resolve pull request ${PR}."
    exit 1
  fi
  BASE="${PR_REFS[0]}"
  BRANCH="${PR_REFS[1]}"
  say "Pull request ${PR}: ${BRANCH} against ${BASE}"
fi
if [[ -z "${BRANCH}" ]]; then
  read -r -p "Branch name: " BRANCH
fi
if [[ -z "${REPO}" || -z "${BRANCH}" ]]; then
  say "A repository URL and a branch name are required."
  exit 2
fi
if [[ -n "${BASE}" && "${BASE}" == "${BRANCH}" ]]; then
  say "The base branch and the head branch are the same."
  exit 2
fi

use_java_25
load_env
require_sonar

mapfile -t PARTS < <(repo_parts "${REPO}")
OWNER="${PARTS[0]}"
NAME="${PARTS[1]}"
SAFE_BRANCH="$(sanitize "${BRANCH}")"
DEST="${ROOT}/work/${OWNER}/${NAME}"
if [[ -n "${PR}" ]]; then
  PROJECT_KEY="$(sanitize "${OWNER}__${NAME}__pr-${PR}")"
  PROJECT_NAME="${NAME} PR ${PR} (${BRANCH} against ${BASE})"
elif [[ -n "${BASE}" ]]; then
  PROJECT_KEY="$(sanitize "${OWNER}__${NAME}__${SAFE_BRANCH}__vs__$(sanitize "${BASE}")")"
  PROJECT_NAME="${NAME} (${BRANCH} against ${BASE})"
else
  PROJECT_KEY="$(sanitize "${OWNER}__${NAME}__${SAFE_BRANCH}")"
  PROJECT_NAME="${NAME} (${BRANCH})"
fi
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
REPORT="${ROOT}/reports/${PROJECT_KEY}-${STAMP}.md"
LOG="${ROOT}/reports/${PROJECT_KEY}-${STAMP}.log"
mkdir -p "${ROOT}/reports" "${ROOT}/work"

say "Sonar host : ${HOST}"
say "Repository : ${REPO}"
say "Branch     : ${BRANCH}"
if [[ -n "${BASE}" ]]; then
  say "Base       : ${BASE}"
fi
say "Project key: ${PROJECT_KEY}"

COMMIT="$(checkout_branch "${REPO}" "${BRANCH}" "${DEST}" "${BASE}")"
say "Commit     : ${COMMIT}"

if [[ -n "${BASE}" ]]; then
  INCLUSION_LOG="$(mktemp)"
  SONAR_INCLUSIONS="$(committed_inclusions "${DEST}" "${BASE}" 2>"${INCLUSION_LOG}")"
  cat "${INCLUSION_LOG}" >&2
  rm -f "${INCLUSION_LOG}"
  if [[ -z "${SONAR_INCLUSIONS}" ]]; then
    say "No committed source changes between ${BASE} and ${BRANCH}. Nothing to scan."
    exit 0
  fi
  say "Scanning committed changes only."
fi

set +e
if [[ -f "${DEST}/gradlew" || -f "${DEST}/build.gradle" || -f "${DEST}/build.gradle.kts" ]]; then
  run_gradle "${DEST}" "${PROJECT_KEY}" "${PROJECT_NAME}" "${LOG}"
  SCAN_STATUS=$?
elif [[ -f "${DEST}/pom.xml" ]]; then
  run_maven "${DEST}" "${PROJECT_KEY}" "${PROJECT_NAME}" "${LOG}"
  SCAN_STATUS=$?
else
  say "No Gradle or Maven build was found in ${DEST}."
  SCAN_STATUS=1
fi
set -e

if [[ -f "${LOG}" ]] && grep -Eq "ANALYSIS SUCCESSFUL|EXECUTION SUCCESS|QUALITY GATE STATUS" "${LOG}"; then
  say "Analysis uploaded. Writing the report ..."
  python3 "${ROOT}/sonar/report.py" \
    "${ENV_FILE}" "${HOST}" "${PROJECT_KEY}" "${PROJECT_NAME}" "${BRANCH}" "${COMMIT}" "${REPORT}"
  say "Dashboard  : ${HOST}/dashboard?id=${PROJECT_KEY}"
  if [[ "${SCAN_STATUS}" -ne 0 ]]; then
    say "The scan finished and the report was written. The quality gate is not green, or Gradle returned ${SCAN_STATUS}."
  fi
  exit 0
fi

say "The scan did not upload an analysis. See ${LOG:-the output above}."
if [[ -f "${LOG}" ]]; then
  say "Cause lines from the log:"
  grep -E 'ERROR|OutOfMemory|Please contact your administrator|Unsupported class file|The analysis has failed' "${LOG}" \
    | grep -v 'warning:' | tail -40 >&2 || true
fi
exit "${SCAN_STATUS:-1}"
