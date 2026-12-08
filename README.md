# Sonar_scan_local

Local SonarQube for ADS repositories. Clone this repo, run one script to install what the machine is missing, then run the second script with a Git URL and a branch. The scan stays on `http://127.0.0.1:9000`. It does not upload to the company SonarQube server, and it does not change the ADS_BE checkout you use for development.

The scan copy is created under `work/`. On a Gradle 9 build, the Sonar plugin in that copy is set to `7.6.0.18749`. The repository you cloned from GitHub is not pushed back to.

## One-time setup

```bash
git clone https://github.com/VikramSelvadurai/Sonar_scan_local.git
cd Sonar_scan_local
```

Copy `p3JavaRules.jar` into `sonar/plugins/` before the first install. That jar is the company `p3-java` analyzer. It is not in this Git repository because the repository is public. Get the file from a teammate who already has it. The script downloads Checkstyle, PMD, and FindBugs by itself.

```bash
chmod +x prerequisites.sh scan.sh
./prerequisites.sh
```

If Docker, Java 25, and SonarQube are already installed, the script prints that each one is present and stops. If something is missing, it installs that item and says what it installed. Examples:

```text
Docker: already present (Docker version 29.1.3)
Java: already present (25.0.5)
SonarQube: already present at http://127.0.0.1:9000
Prerequisites are present.
```

```text
Docker: not installed. Installing Docker now ...
Docker: installed
SonarQube: not ready. Installing SonarQube, the P3 Java profile, and the analyzers now ...
SonarQube: installed at http://127.0.0.1:9000
```

The first Sonar install pulls Postgres 16 and SonarQube Community Build 26.3, loads the P3 Java and P3 Scala profiles, and makes **P3-New-Code-Gate** the default gate. Community Build does not include the licensed `javasecurity`, `javabugs`, and `javaarchitecture` analyzers, and it does not run PowerShell rules.

### Log in

Open http://127.0.0.1:9000

| Field | Value |
|---|---|
| Username | `admin` |
| Password | `SONAR_ADMIN_PASSWORD` in `~/.config/ads/sonar.env` |

The password is created on that machine. It is not shared between teammates. Read it with:

```bash
grep '^SONAR_ADMIN_PASSWORD=' ~/.config/ads/sonar.env
```

Do not commit that file. The UI is bound to `127.0.0.1` only.

Java 25 is installed for the current user under `~/.local/jdks/temurin-25` when the system JDK is older. Docker and a low `vm.max_map_count` need sudo. After Docker is installed, log out and back in if the script says the docker group is not active yet.

## Scan a branch

```bash
./scan.sh --repo https://github.com/ORG/ADS_BE.git --branch develop
```

The same values can be positional, or the script will ask:

```bash
./scan.sh
Repository URL: https://github.com/ORG/ADS_BE.git
Branch name: develop
```

The script clones that branch into `work/`, compiles it, and runs the local P3 Java rules. A Gradle build uses `./gradlew build sonar`. Tests stay under the build's own rules. ADS_BE does not run tests unless the `test` task is on the command line. A Maven build uses `package -DskipTests` and then the Sonar Maven scanner.

When the analysis has uploaded, the script writes:

- `reports/<project>-<time>.md`
- `reports/<project>-<time>.json`
- `reports/<project>-<time>.log`

The Markdown file has the quality gate, measures, and a sample of open issues. The dashboard URL is printed at the end. Each repository and branch gets its own local project key, because Community Build has no branch analysis.

A full ADS_BE build and analysis takes a long time. The script waits for the quality gate, up to two hours after the upload.

## What is already running on a machine

`./prerequisites.sh` does not reinstall SonarQube when `http://127.0.0.1:9000` is up, the scan token works, and the P3 Java profile is the default. To start the same containers later:

```bash
cd sonar
docker compose start
```

To remove the local server and its data:

```bash
cd sonar
docker compose down -v
rm -f ~/.config/ads/sonar.env
```

The next `./prerequisites.sh` creates a new admin password.
