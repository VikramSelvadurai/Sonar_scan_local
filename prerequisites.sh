#!/usr/bin/env bash
# Install Docker, Java 25, and the local SonarQube when they are missing.
# When everything is already on the machine, this only prints that and exits.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JDK_LINK="${HOME}/.local/jdks/temurin-25"
JAVA_HOME_FILE="${HOME}/.config/ads/java-home"
COMPOSE_PLUGIN="${HOME}/.docker/cli-plugins/docker-compose"

say() {
  printf '%s\n' "$*"
}

java_version() {
  local bin="${1:-java}"
  "${bin}" -version 2>&1 | awk -F\" '/version/ { print $2; exit }'
}

java_major() {
  local version major
  version="$(java_version "$1")"
  major="${version%%.*}"
  if [[ "${major}" == "1" ]]; then
    major="$(printf '%s' "${version}" | cut -d. -f2)"
  fi
  printf '%s' "${major:-0}"
}

java_is_ready() {
  local bin="${1:-java}"
  command -v "${bin}" >/dev/null 2>&1 || [[ -x "${bin}" ]] || return 1
  [[ "$(java_major "${bin}")" -ge 25 ]]
}

need_sudo() {
  if sudo -n true 2>/dev/null; then
    return 0
  fi
  say "This step needs administrator permission. Enter your password if asked."
  sudo -v
}

update_apt() {
  # Update only the Ubuntu archive. A broken extra repository, such as
  # AnyDesk or PostgreSQL, must not stop Docker from installing.
  local empty
  empty="$(mktemp -d)"
  say "Updating Ubuntu package lists. Extra apt repositories are skipped."
  if ! sudo apt-get update \
      -o Dir::Etc::sourcelist=/etc/apt/sources.list \
      -o Dir::Etc::sourceparts="${empty}" \
      -o APT::Get::List-Cleanup=0; then
    say "The Ubuntu archive update failed. Continuing with the package lists already on this machine."
    sudo apt-get update || say "Some apt repositories failed. Installation will still be attempted."
  fi
  rm -rf "${empty}"
}

install_packages() {
  local packages=("$@")
  need_sudo
  if command -v apt-get >/dev/null 2>&1; then
    update_apt
    sudo apt-get install -y "${packages[@]}"
    return 0
  fi
  say "This system has no apt-get. Install these packages yourself: ${packages[*]}"
  exit 1
}

ensure_basic_tools() {
  local missing=()
  local tool
  for tool in curl git python3 ca-certificates; do
    if [[ "${tool}" == "ca-certificates" ]]; then
      if [[ -d /etc/ssl/certs ]]; then
        say "Certificates: already present"
      else
        missing+=("ca-certificates")
      fi
      continue
    fi
    if command -v "${tool}" >/dev/null 2>&1; then
      say "${tool}: already present ($(command -v "${tool}"))"
    else
      missing+=("${tool}")
    fi
  done
  if ((${#missing[@]} > 0)); then
    say "Missing tools: ${missing[*]}. Installing them now ..."
    install_packages "${missing[@]}"
    say "Installed: ${missing[*]}"
  fi
}

ensure_docker() {
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    say "Docker: already present ($(docker --version))"
    return 0
  fi
  if command -v docker >/dev/null 2>&1; then
    say "Docker: installed, but this user cannot run it yet."
    if id -nG "${USER}" | grep -qw docker; then
      say "Open a new login so the docker group applies, then run prerequisites.sh again."
      exit 1
    fi
    say "Adding ${USER} to the docker group ..."
    need_sudo
    sudo usermod -aG docker "${USER}"
    say "Docker group updated. Log out and back in, then run prerequisites.sh again."
    exit 1
  fi
  say "Docker: not installed. Installing Docker now ..."
  install_packages docker.io
  need_sudo
  sudo usermod -aG docker "${USER}" || true
  if docker info >/dev/null 2>&1 || sudo docker info >/dev/null 2>&1; then
    say "Docker: installed ($(docker --version 2>/dev/null || sudo docker --version))"
    say "If a later Docker command asks for permission, log out and back in once."
  else
    say "Docker was installed, but it is not running. Start it, then run prerequisites.sh again."
    exit 1
  fi
}

ensure_compose() {
  if docker compose version >/dev/null 2>&1; then
    say "Docker Compose: already present ($(docker compose version))"
    return 0
  fi
  if command -v apt-get >/dev/null 2>&1; then
    say "Docker Compose: not installed. Installing the Compose plugin now ..."
    if install_packages docker-compose-v2 && docker compose version >/dev/null 2>&1; then
      say "Docker Compose: installed ($(docker compose version))"
      return 0
    fi
  fi
  local arch
  arch="$(uname -m)"
  case "${arch}" in
    x86_64|aarch64) ;;
    *)
      say "Unsupported CPU architecture for Docker Compose: ${arch}"
      exit 1
      ;;
  esac
  say "Docker Compose: not installed. Installing Compose v2.32.4 for this user ..."
  mkdir -p "$(dirname "${COMPOSE_PLUGIN}")"
  curl -fL --retry 3 -o "${COMPOSE_PLUGIN}" \
    "https://github.com/docker/compose/releases/download/v2.32.4/docker-compose-linux-${arch}"
  chmod 755 "${COMPOSE_PLUGIN}"
  if ! docker compose version >/dev/null 2>&1; then
    say "Docker Compose still does not run. Install the docker compose plugin and run this script again."
    exit 1
  fi
  say "Docker Compose: installed ($(docker compose version))"
}

ensure_map_count() {
  local current
  current="$(sysctl -n vm.max_map_count 2>/dev/null || echo 0)"
  if [[ "${current}" -ge 262144 ]]; then
    say "vm.max_map_count: already present (${current})"
    return 0
  fi
  say "vm.max_map_count is ${current}. SonarQube needs at least 262144. Updating it now ..."
  need_sudo
  sudo sysctl -w vm.max_map_count=262144
  if [[ -d /etc/sysctl.d ]]; then
    echo "vm.max_map_count=262144" | sudo tee /etc/sysctl.d/99-sonarqube.conf >/dev/null
  fi
  say "vm.max_map_count: updated to 262144"
}

ensure_java() {
  if java_is_ready java; then
    say "Java: already present ($(java_version java))"
    return 0
  fi
  if [[ -x "${JDK_LINK}/bin/java" ]] && java_is_ready "${JDK_LINK}/bin/java"; then
    mkdir -p "$(dirname "${JAVA_HOME_FILE}")"
    printf '%s\n' "${JDK_LINK}" > "${JAVA_HOME_FILE}"
    say "Java: already present at ${JDK_LINK} ($(java_version "${JDK_LINK}/bin/java"))"
    say "The scan script will use that JDK."
    return 0
  fi
  say "Java 25: not installed. Installing Temurin 25 for this user ..."
  local arch api_arch tarball top
  arch="$(uname -m)"
  case "${arch}" in
    x86_64) api_arch="x64" ;;
    aarch64|arm64) api_arch="aarch64" ;;
    *)
      say "Unsupported CPU architecture: ${arch}"
      exit 1
      ;;
  esac
  mkdir -p "${HOME}/.local/jdks"
  tarball="$(mktemp --suffix=.tar.gz)"
  curl -fL --retry 3 -o "${tarball}" \
    "https://api.adoptium.net/v3/binary/latest/25/ga/linux/${api_arch}/jdk/hotspot/normal/eclipse?project=jdk"
  tar -xzf "${tarball}" -C "${HOME}/.local/jdks"
  top="$(tar -tzf "${tarball}" | head -1 | cut -d/ -f1)"
  rm -f "${tarball}"
  ln -sfn "${HOME}/.local/jdks/${top}" "${JDK_LINK}"
  mkdir -p "$(dirname "${JAVA_HOME_FILE}")"
  printf '%s\n' "${JDK_LINK}" > "${JAVA_HOME_FILE}"
  say "Java 25: installed at ${JDK_LINK} ($(java_version "${JDK_LINK}/bin/java"))"
}

ensure_sonar() {
  local status
  # "missing" is a normal result. check used to exit 10 for that, and
  # set -e stopped the script before SonarQube could be installed.
  set +e
  status="$(python3 "${ROOT}/sonar/bootstrap.py" check | awk '/^STATUS / { print $2 }')"
  set -e
  if [[ "${status}" == "ready" ]]; then
    say "SonarQube: already present at http://127.0.0.1:9000"
    return 0
  fi
  say "SonarQube: not ready. Installing SonarQube, the P3 Java profile, and the analyzers now ..."
  python3 "${ROOT}/sonar/bootstrap.py" install
  say "SonarQube: installed at http://127.0.0.1:9000"
}

main() {
  say "Checking prerequisites for a local Sonar scan ..."
  say ""
  ensure_basic_tools
  ensure_docker
  ensure_compose
  ensure_map_count
  ensure_java
  ensure_sonar
  say ""
  say "Prerequisites are present."
  say "Log in at http://127.0.0.1:9000 as admin."
  say "The password is SONAR_ADMIN_PASSWORD in ${HOME}/.config/ads/sonar.env"
  say "Next: ./scan.sh --repo <git-url> --branch <branch>"
}

main "$@"
