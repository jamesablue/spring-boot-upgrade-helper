# spring-boot-upgrade-helper

A bash script that automates the tedious parts of a Spring Boot version upgrade. It fetches the dependency BOM (Bill of Materials) for both your current and target Spring Boot versions, diffs them to find every library version change, and then scans your Gradle project to show exactly which of those changes affect you.

## What it does

1. **Fetches dependency BOMs** from Maven Central for both the source and target Spring Boot versions
2. **Scrapes GitHub release notes** (via the GitHub API) for every patch version in between, adding human-readable context to each change
3. **Writes a YAML file** listing every changed dependency with its old version, new version, and BOM property name
4. **Scans your Gradle project** (`build.gradle`, `build.gradle.kts`, `gradle.properties`, `libs.versions.toml`, `settings.gradle*`) for references to affected libraries
5. **Writes a text report** (and prints to console) showing exactly where each affected dependency appears in your project

## Requirements

- **bash** 4+
- **curl**
- **jq**
- (Optional) **gh** — GitHub CLI for authenticated API calls. Without it, release note fetching may be rate-limited.

## Installation

```bash
git clone https://github.com/jamesablue/spring-boot-upgrade-helper.git
cd spring-boot-upgrade-helper
chmod +x spring-boot-upgrade-helper.sh
```

## Usage

```bash
# Basic usage — scans the current directory
./spring-boot-upgrade-helper.sh --from 3.5.7 --to 3.5.13

# Specify a project directory
./spring-boot-upgrade-helper.sh --from 3.5.7 --to 3.5.13 --project-dir /path/to/my-app

# Specify where to write output files
./spring-boot-upgrade-helper.sh --from 3.5.7 --to 3.5.13 --project-dir ./my-app --output-dir ./reports
```

### Options

| Flag | Description | Default |
|------|-------------|---------|
| `--from <version>` | Current Spring Boot version (required) | — |
| `--to <version>` | Target Spring Boot version (required) | — |
| `--project-dir <path>` | Gradle project root to scan | Current directory |
| `--output-dir <path>` | Where to write output files | Current directory |
| `-h`, `--help` | Show help | — |

### GitHub API authentication

The script uses the GitHub API to fetch release notes. To avoid rate limits, either:

- Install and authenticate the [GitHub CLI](https://cli.github.com/): `gh auth login`
- Or set a `GITHUB_TOKEN` environment variable: `export GITHUB_TOKEN=ghp_your_token_here`

The script works without authentication, but release note fetching may fail if you hit the API rate limit. The BOM diff (the primary data source) does not require GitHub access.

## Output files

### YAML (`dependency-changes-<from>-to-<to>.yml`)

```yaml
spring_boot:
  from_version: "3.5.7"
  to_version: "3.5.13"

dependency_changes:
  - property: "jackson-bom.version"
    library: "jackson-bom"
    old_version: "2.15.3"
    new_version: "2.15.4"
    release_note: "Upgrade to Jackson 2.15.4"
```

### Text report (`scan-results-<from>-to-<to>.txt`)

Shows which changed dependencies were found in your Gradle files, with file paths and line numbers.

## How it works

The script compares the `<properties>` section of the `spring-boot-dependencies` POM from Maven Central for both versions. This is the same BOM that Spring Boot's dependency management plugin uses, so the diff is authoritative. GitHub release notes are fetched as supplementary context.

## License

MIT — see [LICENSE](LICENSE).
