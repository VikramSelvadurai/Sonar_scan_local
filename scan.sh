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

  --repo     Git URL to clone, for example https://github.com/org/ADS_BE.git
  --branch   Branch to scan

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
  local url="$1" branch="$2" dest="$3"
  mkdir -p "$(dirname "${dest}")"
  if [[ -d "${dest}/.git" ]]; then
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
  say "Running ${runner} build, then sonar --info"
  say "The scan copy is ${dest}"
  (
    set -e
    cd "${dest}"
    # SONAR_TOKEN and SONAR_HOST_URL are already exported. They are not put
    # on the Gradle command line.
    # Allure HTML is not an input to Sonar. Its CLI fails on Java 25, and the
    # root build task depends on it, so exclude it or the scan never starts.
    "${runner}" build --console=plain --stacktrace \
      -x sonar -x generateAllureReport -x allureSingleFile
    # --info is only on the scan. Gradle otherwise hides the scanner reason
    # and the task ends with "The analysis has failed" and no cause.
    "${runner}" sonar --info --console=plain \
      -Dsonar.projectKey="${project_key}" \
      -Dsonar.projectName="${project_name}" \
      -Dsonar.qualitygate.wait=true \
      -Dsonar.qualitygate.timeout=7200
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
  say "Running ${runner} package sonar:sonar"
  (
    cd "${dest}"
    ${runner} -B -DskipTests package \
      org.sonarsource.scanner.maven:sonar-maven-plugin:5.1.0.4751:sonar \
      -Dsonar.projectKey="${project_key}" \
      -Dsonar.projectName="${project_name}" \
      -Dsonar.qualitygate.wait=true \
      -Dsonar.qualitygate.timeout=7200
  ) 2>&1 | tee "${log}"
}

REPO=""
BRANCH=""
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
if [[ -z "${BRANCH}" ]]; then
  read -r -p "Branch name: " BRANCH
fi
if [[ -z "${REPO}" || -z "${BRANCH}" ]]; then
  say "A repository URL and a branch name are required."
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
PROJECT_KEY="$(sanitize "${OWNER}__${NAME}__${SAFE_BRANCH}")"
PROJECT_NAME="${NAME} (${BRANCH})"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
REPORT="${ROOT}/reports/${PROJECT_KEY}-${STAMP}.md"
LOG="${ROOT}/reports/${PROJECT_KEY}-${STAMP}.log"
mkdir -p "${ROOT}/reports" "${ROOT}/work"

say "Sonar host : ${HOST}"
say "Repository : ${REPO}"
say "Branch     : ${BRANCH}"
say "Project key: ${PROJECT_KEY}"

COMMIT="$(checkout_branch "${REPO}" "${BRANCH}" "${DEST}")"
say "Commit     : ${COMMIT}"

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
