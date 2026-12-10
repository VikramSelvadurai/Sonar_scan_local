#!/usr/bin/env bash
# Clone a Git repository and branch, scan that copy with the local SonarQube,
# and write a report. A new scan resets the copy under Sonar_scan_local/work
# so a previous scan cannot block checkout. It does not modify a checkout
# outside that work directory, and it does not upload to the company server.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SONAR_ENV_FILE:-${HOME}/.config/ads/sonar.env}"
GITHUB_ENV_FILE="${HOME}/.config/ads/github.env"
JAVA_HOME_FILE="${HOME}/.config/ads/java-home"
HOST="http://127.0.0.1:9000"

usage() {
  cat <<EOF
Usage: ./scan.sh --repo GIT_URL --branch BRANCH
       ./scan.sh --repo GIT_URL --pr NUMBER_OR_URL
       ./scan.sh --pr https://github.com/org/ADS_BE/pull/7610
       ./scan.sh --repo GIT_URL --branch BRANCH --base BASE

  --repo     Git URL to clone, for example https://github.com/org/ADS_BE.git
  --branch   Branch to scan. For a pull request this is the head branch.
  --base     Base branch. With --branch, only committed changes are scanned.
  --pr       GitHub pull request number or full pull request URL.
             The script reads its base and head.

For a private repository the script stops and asks for a GitHub token.
The same token is used to read the pull request and to clone the repository.
Typing is hidden. A saved token in ${HOME}/.config/ads/github.env is used
instead of asking. GITHUB_TOKEN or GH_TOKEN in the shell is used the same way.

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

# Uses GITHUB_TOKEN for this command only. The token is not written into the
# remote URL, the scan log, or the shell history.
git_cmd() {
  if [[ -z "${GITHUB_TOKEN:-}" ]]; then
    git "$@"
    return
  fi
  local token_file askpass rc
  token_file="$(mktemp)"
  askpass="$(mktemp)"
  chmod 600 "${token_file}" "${askpass}"
  printf '%s\n' "${GITHUB_TOKEN}" > "${token_file}"
  cat > "${askpass}" <<EOF
#!/bin/sh
case "\$1" in
  *Username*) printf '%s\n' 'x-access-token' ;;
  *) cat "${token_file}" ;;
esac
EOF
  chmod 700 "${askpass}"
  set +e
  GIT_ASKPASS="${askpass}" GIT_TERMINAL_PROMPT=0 \
    git -c credential.helper= \
    -c "credential.helper=!f() { printf '%s\n' 'username=x-access-token'; printf '%s\n' \"password=\$(cat '${token_file}')\"; }; f" \
    "$@"
  rc=$?
  set -e
  rm -f "${token_file}" "${askpass}"
  return "${rc}"
}

# The scan copy is disposable. Drop edits left in it so checkout can move
# to the requested branch. This never runs outside Sonar_scan_local/work.
discard_scan_checkout() {
  local dest="$1"
  if [[ ! -d "${dest}/.git" ]]; then
    return 0
  fi
  if [[ -n "$(git -C "${dest}" status --porcelain)" ]]; then
    say "Discarding local edits in the scan copy ${dest} ..."
  fi
  git -C "${dest}" reset --hard >&2
  git -C "${dest}" clean -fd >&2
}

checkout_branch() {
  local url="$1" branch="$2" dest="$3" base="${4:-}"
  mkdir -p "$(dirname "${dest}")"
  if [[ -n "${base}" ]]; then
    if [[ ! -d "${dest}/.git" ]]; then
      rm -rf "${dest}"
      say "Cloning ${url} ..."
      git_cmd clone --no-tags "${url}" "${dest}"
    else
      say "Updating ${dest} ..."
      git -C "${dest}" remote set-url origin "${url}"
      if git -C "${dest}" rev-parse --is-shallow-repository | grep -qx true; then
        say "Fetching full history so the committed diff can be calculated ..."
        git_cmd -C "${dest}" fetch --unshallow origin
      fi
    fi
    git_cmd -C "${dest}" fetch --no-tags origin \
      "+refs/heads/${branch}:refs/remotes/origin/${branch}" \
      "+refs/heads/${base}:refs/remotes/origin/${base}"
    discard_scan_checkout "${dest}"
    git -C "${dest}" checkout -B "${branch}" "refs/remotes/origin/${branch}" >&2
    # The base name is the one given on the command line. Sonar and git both
    # need that local branch, and its creation message must not become the commit id.
    git -C "${dest}" branch -f "${base}" "refs/remotes/origin/${base}" >&2
  elif [[ -d "${dest}/.git" ]]; then
    say "Updating ${dest} to origin/${branch} ..."
    git -C "${dest}" remote set-url origin "${url}"
    git_cmd -C "${dest}" fetch --depth 1 origin "${branch}"
    discard_scan_checkout "${dest}"
    git -C "${dest}" checkout -B "${branch}" FETCH_HEAD >&2
  else
    rm -rf "${dest}"
    say "Cloning ${url} branch ${branch} ..."
    git_cmd clone --depth 1 --branch "${branch}" --single-branch "${url}" "${dest}"
  fi
  git -C "${dest}" rev-parse HEAD
}

prompt_github_token() {
  if [[ -n "${GITHUB_TOKEN:-}" || -n "${GH_TOKEN:-}" ]]; then
    if [[ -z "${GITHUB_TOKEN:-}" ]]; then
      GITHUB_TOKEN="${GH_TOKEN}"
      export GITHUB_TOKEN
    fi
    return
  fi
  if [[ ! -t 0 || ! -t 1 ]]; then
    say "A GitHub token is required to read this private pull request."
    say "This terminal cannot ask for it. Export GITHUB_TOKEN, or put it in ${GITHUB_ENV_FILE}."
    exit 1
  fi
  local token
  say "GitHub needs a token to read pull request ${PR} and to clone the private repository."
  say "Create one at https://github.com/settings/tokens with the repo scope."
  say "If the organization uses single sign-on, authorize the token for that organization."
  say "The token is used for this run only. Input is hidden."
  if ! read -r -s -p "GitHub token: " token; then
    printf '\n' >&2
    say "GitHub token was not entered."
    exit 1
  fi
  printf '\n' >&2
  token="${token#GITHUB_TOKEN=}"
  token="${token#GH_TOKEN=}"
  token="${token%\"}"
  token="${token#\"}"
  token="${token%\'}"
  token="${token#\'}"
  if [[ -z "${token}" ]]; then
    say "GitHub token is empty."
    exit 1
  fi
  GITHUB_TOKEN="${token}"
  export GITHUB_TOKEN
}

load_github_token() {
  if [[ -n "${GITHUB_TOKEN:-}${GH_TOKEN:-}" ]]; then
    if [[ -z "${GITHUB_TOKEN:-}" ]]; then
      GITHUB_TOKEN="${GH_TOKEN}"
      export GITHUB_TOKEN
    fi
    return
  fi
  if [[ ! -f "${GITHUB_ENV_FILE}" ]]; then
    return
  fi
  local line key value
  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ -z "${line}" || "${line}" == \#* || "${line}" != *=* ]] && continue
    key="${line%%=*}"
    value="${line#*=}"
    value="${value%\"}"
    value="${value#\"}"
    value="${value%\'}"
    value="${value#\'}"
    case "${key}" in
      GITHUB_TOKEN|GH_TOKEN)
        printf -v "${key}" '%s' "${value}"
        export "${key?}"
        ;;
    esac
  done < "${GITHUB_ENV_FILE}"
}

repo_identity() {
  local url="$1"
  url="${url%.git}"
  url="${url%/}"
  url="${url#https://}"
  url="${url#http://}"
  url="${url#git@}"
  url="${url/:/\/}"
  printf '%s' "${url,,}"
}

# Sets PR to the number. Sets PR_REPO when the argument is a pull request URL.
parse_pr_argument() {
  local raw="$1"
  PR_REPO=""
  raw="${raw%%\?*}"
  if [[ "${raw}" =~ ^#?([0-9]+)$ ]]; then
    PR="${BASH_REMATCH[1]}"
    return 0
  fi
  if [[ "${raw}" =~ ^(https?://)?github\.com/([^/]+)/([^/]+)/pull/([0-9]+)(/.*)?$ ]]; then
    local name="${BASH_REMATCH[3]%.git}"
    PR="${BASH_REMATCH[4]}"
    PR_REPO="https://github.com/${BASH_REMATCH[2]}/${name}.git"
    return 0
  fi
  return 1
}

resolve_pull_request() {
  local repo_url="$1" pr_number="$2"
  python3 - "${repo_url}" "${pr_number}" <<'PY'
import json, os, sys, urllib.error, urllib.request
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
token_file = os.path.expanduser("~/.config/ads/github.env")
try:
    with urllib.request.urlopen(request, timeout=30) as response:
        payload = json.loads(response.read().decode())
except urllib.error.HTTPError as error:
    if error.code == 404 and not token:
        raise SystemExit(
            f"Could not read pull request {pr_number}: HTTP 404.\n"
            "A private repository returns 404 when no token is set.\n"
            "Run ./scan.sh again and enter the token when the script asks.\n"
            f"To skip the question next time, put GITHUB_TOKEN=... in {token_file}."
        )
    if error.code == 404:
        raise SystemExit(
            f"Could not read pull request {pr_number}: HTTP 404.\n"
            "The token is set, but GitHub still hid this pull request.\n"
            "Check the number, the repository, and that the token is authorized for the organization."
        )
    raise SystemExit(f"Could not read pull request {pr_number}: HTTP {error.code}")
except Exception as error:
    raise SystemExit(f"Could not read pull request {pr_number}: {error}")
print(payload["base"]["ref"])
print(payload["head"]["ref"])
PY
}

sonar_curl() {
  local method="$1" path="$2"
  shift 2
  local body code
  body="$(mktemp)"
  code="$(curl -sS -o "${body}" -w '%{http_code}' \
    -H "Authorization: Basic $(printf '%s' "${SONAR_TOKEN}:" | base64 -w 0)" \
    -X "${method}" \
    "$@" \
    "${HOST}${path}" || true)"
  SONAR_HTTP_CODE="${code}"
  SONAR_HTTP_BODY="${body}"
}

# The base branch is the one from --base or from the pull request. The server
# branch key is discovered. Community Build still does not decorate a pull
# request, so the diff is applied again after the upload.
prepare_reference_project() {
  local project="$1" name="$2" base="$3"
  sonar_curl POST "/api/projects/create" \
    --data-urlencode "project=${project}" \
    --data-urlencode "name=${name}"
  if [[ "${SONAR_HTTP_CODE}" == "200" || "${SONAR_HTTP_CODE}" == "204" ]]; then
    say "Created Sonar project ${project}"
  elif grep -qi 'already exists' "${SONAR_HTTP_BODY}"; then
    say "Sonar project ${project} already exists"
  else
    say "Could not create Sonar project ${project} (HTTP ${SONAR_HTTP_CODE})."
    head -c 400 "${SONAR_HTTP_BODY}" >&2 || true
    printf '\n' >&2
    rm -f "${SONAR_HTTP_BODY}"
    exit 1
  fi
  rm -f "${SONAR_HTTP_BODY}"

  local period_log
  period_log="$(mktemp)"
  if ! python3 "${ROOT}/sonar/new_code_period.py" "${ENV_FILE}" "${HOST}" "${project}" "${base}" >"${period_log}"; then
    cat "${period_log}" >&2
    rm -f "${period_log}"
    exit 1
  fi
  cat "${period_log}" >&2
  rm -f "${period_log}"
  say "New code reference saved from the command line: ${base}"
}

# Tests and formatters edit the scan copy. Put tracked files back before the
# analysis so blame matches the commit that was requested.
restore_tracked_files() {
  local dest="$1"
  git -C "${dest}" reset --hard HEAD >&2
  python3 "${ROOT}/sonar/patch_gradle.py" "${dest}"
}

# jacocoTestReport depends on test. When a test worker aborts, Gradle skips the
# report and the next analysis imports the previous XML. Rebuild only the
# modules whose execution data is newer than that XML.
refresh_stale_jacoco() {
  local runner="$1"
  local -a tasks=()
  local exec_file rel module xml task
  declare -A seen=()
  while IFS= read -r -d '' exec_file; do
    rel="${exec_file#./}"
    case "${rel}" in
      */build/jacoco/test.exec)
        module="${rel%/build/jacoco/test.exec}"
        ;;
      */build/jacoco/test/*.exec)
        module="${rel%%/build/jacoco/test/*}"
        ;;
      *)
        continue
        ;;
    esac
    xml="${module}/build/reports/jacoco/test/jacocoTestReport.xml"
    task=":${module//\//:}:jacocoTestReport"
    if [[ -n "${seen[${task}]:-}" ]]; then
      continue
    fi
    if [[ -f "${xml}" && ! "${exec_file}" -nt "${xml}" ]]; then
      continue
    fi
    seen["${task}"]=1
    tasks+=("${task}")
  done < <(find . -type f \( -path '*/build/jacoco/test.exec' -o -path '*/build/jacoco/test/*.exec' \) -print0)
  if [[ "${#tasks[@]}" -eq 0 ]]; then
    return 0
  fi
  say "Regenerating JaCoCo XML from execution data without rerunning tests."
  "${runner}" "${tasks[@]}" -x test -x compileJava -x compileTestJava \
    --init-script "${ROOT}/sonar/jacoco_live_classes.gradle" \
    --continue --console=plain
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
    # A crashed test worker does not run that module's report. The refresh below
    # writes the XML from the execution data without running the tests again.
    # The init script keeps newly compiled classes in that XML.
    set +e
    "${runner}" test jacocoTestReport build --continue --console=plain --stacktrace \
      --init-script "${ROOT}/sonar/jacoco_live_classes.gradle" \
      -x sonar -x generateAllureReport -x allureSingleFile
    test_rc=$?
    set -e
    refresh_stale_jacoco "${runner}"
    jacoco_count="$(find . -path '*/reports/jacoco/test/jacocoTestReport.xml' | wc -l)"
    jacoco_count="${jacoco_count// /}"
    say "JaCoCo XML reports: ${jacoco_count}"
    if [[ -n "${JACOCO_COUNT_FILE:-}" ]]; then
      printf '%s\n' "${jacoco_count}" > "${JACOCO_COUNT_FILE}"
    fi
    if [[ "${jacoco_count}" == "0" ]]; then
      say "No JaCoCo XML was written. Coverage on the pull request lines cannot be calculated."
    fi
    # The test run can reformat sources. Restore the commit before analysis.
    # JaCoCo XML stays under build/, which reset does not remove.
    if [[ -n "${BASE:-}" ]]; then
      restore_tracked_files "${dest}"
    fi
    # --info is only on the scan. Gradle otherwise hides the scanner reason
    # and the task ends with "The analysis has failed" and no cause.
    scope=()
    if [[ -n "${SONAR_INCLUSIONS:-}" ]]; then
      scope+=("-Dsonar.inclusions=${SONAR_INCLUSIONS}")
    fi
    if [[ -n "${SONAR_TEST_INCLUSIONS:-}" ]]; then
      scope+=("-Dsonar.test.inclusions=${SONAR_TEST_INCLUSIONS}")
    fi
    if [[ -n "${BASE:-}" ]]; then
      scope+=(
        "-Dsonar.newCode.referenceBranch=${BASE}"
        "-Dsonar.scm.provider=git"
        "-Dsonar.scm.disabled=false"
        "-Dsonar.scm.forceReloadAll=true"
      )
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
    jacoco_count="$(find . -name 'jacoco.xml' -o -name 'jacocoTestReport.xml' | wc -l)"
    jacoco_count="${jacoco_count// /}"
    say "JaCoCo XML reports: ${jacoco_count}"
    if [[ -n "${JACOCO_COUNT_FILE:-}" ]]; then
      printf '%s\n' "${jacoco_count}" > "${JACOCO_COUNT_FILE}"
    fi
    if [[ -n "${BASE:-}" ]]; then
      git reset --hard HEAD >&2
    fi
    scope=()
    if [[ -n "${SONAR_INCLUSIONS:-}" ]]; then
      scope+=("-Dsonar.inclusions=${SONAR_INCLUSIONS}")
    fi
    if [[ -n "${SONAR_TEST_INCLUSIONS:-}" ]]; then
      scope+=("-Dsonar.test.inclusions=${SONAR_TEST_INCLUSIONS}")
    fi
    if [[ -n "${BASE:-}" ]]; then
      scope+=(
        "-Dsonar.newCode.referenceBranch=${BASE}"
        "-Dsonar.scm.provider=git"
        "-Dsonar.scm.disabled=false"
        "-Dsonar.scm.forceReloadAll=true"
      )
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
SCOPE=""
SONAR_INCLUSIONS=""
SONAR_TEST_INCLUSIONS=""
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
      PR="${2:?--pr needs a pull request number or a GitHub pull request URL}"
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
  if ! parse_pr_argument "${PR}"; then
    say "--pr must be a pull request number or a GitHub pull request URL."
    say "Example: --pr 7610"
    say "Example: --pr https://github.com/ORG/ADS_BE/pull/7610"
    exit 2
  fi
  if [[ -n "${PR_REPO}" && -z "${REPO}" ]]; then
    REPO="${PR_REPO}"
  elif [[ -n "${PR_REPO}" && "$(repo_identity "${REPO}")" != "$(repo_identity "${PR_REPO}")" ]]; then
    say "Using the repository from the pull request URL: ${PR_REPO}"
    REPO="${PR_REPO}"
  fi
  load_github_token
  prompt_github_token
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

JACOCO_COUNT_FILE="$(mktemp)"
COMMIT="$(checkout_branch "${REPO}" "${BRANCH}" "${DEST}" "${BASE}")"
say "Commit     : ${COMMIT}"

if [[ -n "${BASE}" ]]; then
  SCOPE="${ROOT}/reports/${PROJECT_KEY}-${STAMP}.scope.json"
  python3 "${ROOT}/sonar/pr_scope.py" "${DEST}" "${BASE}" "${SCOPE}"
  SONAR_INCLUSIONS="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["mainInclusions"])' "${SCOPE}")"
  SONAR_TEST_INCLUSIONS="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["testInclusions"])' "${SCOPE}")"
  file_count="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["fileCount"])' "${SCOPE}")"
  if [[ "${file_count}" == "0" ]]; then
    say "No committed source changes between ${BASE} and ${BRANCH}. Nothing to scan."
    exit 0
  fi
  say "Scanning the committed diff against ${BASE}."
  say "Test files in that diff are tagged testclass and are not part of the p3-standards count."
  prepare_reference_project "${PROJECT_KEY}" "${PROJECT_NAME}" "${BASE}"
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
  # Community's scanner does not send changed lines. Apply the committed diff
  # from the base branch on the command line so the open issues match the server.
  if [[ -n "${SCOPE}" ]]; then
    python3 "${ROOT}/sonar/align_pull_request.py" \
      "${ENV_FILE}" "${HOST}" "${PROJECT_KEY}" "${SCOPE}" "${DEST}"
  fi
  report_args=("${ENV_FILE}" "${HOST}" "${PROJECT_KEY}" "${PROJECT_NAME}" "${BRANCH}" "${COMMIT}" "${REPORT}")
  if [[ -n "${SCOPE}" ]]; then
    report_args+=("${SCOPE}")
  fi
  report_log="$(mktemp)"
  python3 "${ROOT}/sonar/report.py" "${report_args[@]}" | tee "${report_log}"
  say "Dashboard  : ${HOST}/dashboard?id=${PROJECT_KEY}"
  if [[ -n "${BASE}" ]]; then
    p3_url="${HOST}/project/issues?id=${PROJECT_KEY}&issueStatuses=OPEN,CONFIRMED,REOPENED&tags=p3-standards"
    test_url="${HOST}/project/issues?id=${PROJECT_KEY}&issueStatuses=OPEN,CONFIRMED,REOPENED&tags=testclass"
    say "P3 standards: ${p3_url}"
    say "testclass   : ${test_url}"
    p3_count="$(awk '/^P3_DIFF / { print $2 }' "${report_log}")"
    testclass="$(awk '/^TESTCLASS / { print $2 }' "${report_log}")"
    diff_coverage="$(awk '/^DIFF_COVERAGE / { print $2 }' "${report_log}")"
    say "P3 standards on the pull request: ${p3_count:-missing}"
    say "testclass issues on the pull request: ${testclass:-missing}"
    say "Coverage on pull request lines: ${diff_coverage:-missing}"
    rm -f "${report_log}"
    jacoco_count="0"
    if [[ -f "${JACOCO_COUNT_FILE}" ]]; then
      jacoco_count="$(cat "${JACOCO_COUNT_FILE}")"
    fi
    rm -f "${JACOCO_COUNT_FILE}"
    if [[ -z "${p3_count}" ]]; then
      say "The pull request diff was not applied to the issue list."
      exit 2
    fi
    if [[ "${jacoco_count}" == "0" ]]; then
      say "No JaCoCo XML was written, so coverage on the pull request lines was not calculated."
      exit 2
    fi
    say "Compare ${p3_count} with the company pull request filtered by tag p3-standards."
    say "Compare coverage ${diff_coverage}% with the company pull request coverage on new code."
    say "The overview New code card stays empty on Community Build. Overall coverage is the uploaded files. The coverage number above is the pull-request lines."
  else
    rm -f "${report_log}" "${JACOCO_COUNT_FILE}"
  fi
  if [[ "${SCAN_STATUS}" -ne 0 ]]; then
    say "The scan finished and the report was written. The quality gate is not green, or the build returned ${SCAN_STATUS}."
    exit "${SCAN_STATUS}"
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
