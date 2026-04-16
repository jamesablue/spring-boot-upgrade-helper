#!/usr/bin/env bash
#
# spring-boot-upgrade-helper.sh
#
# Looks up dependency changes between two Spring Boot versions by scraping
# the GitHub release page (via GitHub API), writes them to a YAML file,
# then scans a Gradle project for usages of those libraries.
#
# Usage:
#   ./spring-boot-upgrade-helper.sh --from <old-version> --to <new-version> [--project-dir <path>]
#
# Examples:
#   ./spring-boot-upgrade-helper.sh --from 3.5.7 --to 3.5.13
#   ./spring-boot-upgrade-helper.sh --from 3.5.7 --to 3.5.13 --project-dir /home/user/my-app
#
# Outputs:
#   dependency-changes-<from>-to-<to>.yml   — YAML listing every changed dependency
#   scan-results-<from>-to-<to>.txt         — libraries found in the Gradle project
#
# Requirements: bash 4+, curl, jq
# Optional:     gh (GitHub CLI, used for authenticated API calls if available)

set -euo pipefail

# ─── Colour helpers ───────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m' # No Colour

info()  { echo -e "${CYAN}[INFO]${NC}  $*"; }
ok()    { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# ─── Defaults ─────────────────────────────────────────────────────────────────
FROM_VERSION=""
TO_VERSION=""
PROJECT_DIR="."
OUTPUT_DIR="."

# ─── Argument parsing ─────────────────────────────────────────────────────────
usage() {
  cat <<EOF
Usage: $(basename "$0") --from <version> --to <version> [OPTIONS]

Required:
  --from <version>        Current Spring Boot version  (e.g. 3.5.7)
  --to   <version>        Target  Spring Boot version  (e.g. 3.5.13)

Options:
  --project-dir <path>    Gradle project root to scan  (default: current directory)
  --output-dir  <path>    Where to write output files  (default: current directory)
  -h, --help              Show this help message
EOF
  exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --from)        FROM_VERSION="$2"; shift 2 ;;
    --to)          TO_VERSION="$2";   shift 2 ;;
    --project-dir) PROJECT_DIR="$2";  shift 2 ;;
    --output-dir)  OUTPUT_DIR="$2";   shift 2 ;;
    -h|--help)     usage 0 ;;
    *)             err "Unknown option: $1"; usage 1 ;;
  esac
done

[[ -z "$FROM_VERSION" ]] && { err "--from is required"; usage 1; }
[[ -z "$TO_VERSION"   ]] && { err "--to is required";   usage 1; }

# ─── Validate prerequisites ──────────────────────────────────────────────────
for cmd in curl jq; do
  command -v "$cmd" >/dev/null 2>&1 || { err "'$cmd' is required but not found."; exit 1; }
done

# ─── Derived file names ──────────────────────────────────────────────────────
YML_FILE="${OUTPUT_DIR}/dependency-changes-${FROM_VERSION}-to-${TO_VERSION}.yml"
TXT_FILE="${OUTPUT_DIR}/scan-results-${FROM_VERSION}-to-${TO_VERSION}.txt"

mkdir -p "$OUTPUT_DIR"

# ─── GitHub API helper ────────────────────────────────────────────────────────
# Prefers `gh` (auto-authenticated) if available; falls back to plain curl.
github_api() {
  local endpoint="$1"
  if command -v gh >/dev/null 2>&1; then
    gh api "$endpoint" 2>/dev/null
  else
    curl -fsSL \
      -H "Accept: application/vnd.github+json" \
      ${GITHUB_TOKEN:+-H "Authorization: Bearer $GITHUB_TOKEN"} \
      "https://api.github.com${endpoint}" 2>/dev/null
  fi
}

# ─── Maven Central BOM fetcher ────────────────────────────────────────────────
# Fetches the spring-boot-dependencies POM and extracts <properties> versions.
# Returns lines of the form:  property.name=version
fetch_bom_versions() {
  local version="$1"
  local pom_url="https://repo1.maven.org/maven2/org/springframework/boot/spring-boot-dependencies/${version}/spring-boot-dependencies-${version}.pom"

  info "Fetching BOM for Spring Boot ${version} from Maven Central …"
  local pom
  pom=$(curl -fsSL "$pom_url" 2>/dev/null) || {
    err "Could not fetch BOM for version ${version}."
    err "URL: ${pom_url}"
    err "Make sure the version exists on Maven Central."
    exit 1
  }

  # Extract <properties> block and pull out key=value pairs.
  # Lines in the POM look like: <some-lib.version>1.2.3</some-lib.version>
  echo "$pom" \
    | sed -n '/<properties>/,/<\/properties>/p' \
    | grep -oP '<([a-zA-Z0-9._-]+\.version)>[^<]+</\1>' \
    | sed -E 's/<([^>]+)>([^<]+)<\/\1>/\1=\2/' \
    | sort
}

# ─── Step 1: Fetch BOMs and compute diff ─────────────────────────────────────
echo ""
echo -e "${BOLD}═══════════════════════════════════════════════════════════════${NC}"
echo -e "${BOLD}  Spring Boot Upgrade Helper${NC}"
echo -e "${BOLD}  ${FROM_VERSION}  →  ${TO_VERSION}${NC}"
echo -e "${BOLD}═══════════════════════════════════════════════════════════════${NC}"
echo ""

TMPDIR_WORK=$(mktemp -d)
trap 'rm -rf "$TMPDIR_WORK"' EXIT

FROM_PROPS="${TMPDIR_WORK}/from.props"
TO_PROPS="${TMPDIR_WORK}/to.props"

fetch_bom_versions "$FROM_VERSION" > "$FROM_PROPS"
fetch_bom_versions "$TO_VERSION"   > "$TO_PROPS"

if [[ ! -s "$FROM_PROPS" ]] || [[ ! -s "$TO_PROPS" ]]; then
  err "Failed to parse version properties from one or both BOMs."
  exit 1
fi

ok "Fetched BOMs for both versions."

# ─── Step 2: Scrape GitHub release pages for upgrade context ──────────────────
info "Fetching GitHub release notes for context …"

# Build list of patch versions between FROM and TO
# Assumes versions are MAJOR.MINOR.PATCH
IFS='.' read -r major minor from_patch <<< "$FROM_VERSION"
IFS='.' read -r _     _     to_patch   <<< "$TO_VERSION"

RELEASE_NOTES_FILE="${TMPDIR_WORK}/release-notes.md"
> "$RELEASE_NOTES_FILE"

# Fetch release notes for each intermediate version (exclusive of FROM, inclusive of TO)
for (( p = from_patch + 1; p <= to_patch; p++ )); do
  tag_version="${major}.${minor}.${p}"
  info "  Fetching release notes for v${tag_version} …"

  notes=$(github_api "/repos/spring-projects/spring-boot/releases/tags/v${tag_version}" 2>/dev/null | jq -r '.body // empty' 2>/dev/null) || true

  if [[ -n "$notes" ]]; then
    echo "## v${tag_version}" >> "$RELEASE_NOTES_FILE"
    echo "$notes" >> "$RELEASE_NOTES_FILE"
    echo "" >> "$RELEASE_NOTES_FILE"
  else
    warn "  Could not fetch release notes for v${tag_version} (may require GITHUB_TOKEN or gh auth)"
  fi
done

# Parse "Upgrade to ..." lines from release notes for additional context
UPGRADE_LINES="${TMPDIR_WORK}/upgrade-lines.txt"
grep -iE 'Upgrade to ' "$RELEASE_NOTES_FILE" 2>/dev/null \
  | sed -E 's/^[[:space:]]*[-*]+[[:space:]]*//' \
  | sed -E 's/\[#[0-9]+\]\([^)]+\)//g' \
  | sed -E 's/[[:space:]]+$//' \
  | sort -u > "$UPGRADE_LINES" || true

if [[ -s "$UPGRADE_LINES" ]]; then
  ok "Parsed $(wc -l < "$UPGRADE_LINES" | tr -d ' ') dependency upgrade notes from GitHub releases."
else
  warn "No release notes parsed (this is OK — BOM diff is the primary source)."
fi

# ─── Step 3: Diff the version properties ─────────────────────────────────────
info "Comparing dependency versions …"

CHANGES_FILE="${TMPDIR_WORK}/changes.txt"
> "$CHANGES_FILE"
change_count=0

while IFS='=' read -r prop new_ver; do
  old_ver=$(grep "^${prop}=" "$FROM_PROPS" 2>/dev/null | cut -d= -f2) || true
  if [[ -n "$old_ver" ]] && [[ "$old_ver" != "$new_ver" ]]; then
    echo "${prop}|${old_ver}|${new_ver}" >> "$CHANGES_FILE"
    (( change_count++ )) || true
  fi
done < "$TO_PROPS"

# Also catch properties that were removed (in FROM but not in TO)
while IFS='=' read -r prop old_ver; do
  if ! grep -q "^${prop}=" "$TO_PROPS" 2>/dev/null; then
    echo "${prop}|${old_ver}|REMOVED" >> "$CHANGES_FILE"
    (( change_count++ )) || true
  fi
done < "$FROM_PROPS"

# Also catch properties that were added (in TO but not in FROM)
while IFS='=' read -r prop new_ver; do
  if ! grep -q "^${prop}=" "$FROM_PROPS" 2>/dev/null; then
    # Only add if not already recorded
    if ! grep -q "^${prop}|" "$CHANGES_FILE" 2>/dev/null; then
      echo "${prop}|NEW|${new_ver}" >> "$CHANGES_FILE"
      (( change_count++ )) || true
    fi
  fi
done < "$TO_PROPS"

sort -o "$CHANGES_FILE" "$CHANGES_FILE"

ok "Found ${change_count} dependency version changes."
echo ""

# ─── Step 4: Write YAML output ───────────────────────────────────────────────
info "Writing YAML to ${YML_FILE} …"

{
  echo "# Spring Boot Dependency Changes"
  echo "# Upgrade path: ${FROM_VERSION} → ${TO_VERSION}"
  echo "# Generated: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  echo "#"
  echo "# Each entry shows the BOM property name, old version, and new version."
  echo "# 'NEW' means the dependency was added in the target version."
  echo "# 'REMOVED' means the dependency was removed in the target version."
  echo ""
  echo "spring_boot:"
  echo "  from_version: \"${FROM_VERSION}\""
  echo "  to_version: \"${TO_VERSION}\""
  echo ""
  echo "dependency_changes:"
} > "$YML_FILE"

while IFS='|' read -r prop old_ver new_ver; do
  # Derive a human-friendly name from the property (e.g. jackson-bom.version → jackson-bom)
  lib_name="${prop%.version}"

  # Try to find a matching release note line for context
  note=""
  # Normalize library name for matching (replace dots/hyphens with spaces)
  search_name=$(echo "$lib_name" | tr '.-' ' ')
  if [[ -s "$UPGRADE_LINES" ]]; then
    note=$(grep -i "$search_name" "$UPGRADE_LINES" 2>/dev/null | head -1) || true
  fi

  {
    echo "  - property: \"${prop}\""
    echo "    library: \"${lib_name}\""
    echo "    old_version: \"${old_ver}\""
    echo "    new_version: \"${new_ver}\""
    if [[ -n "$note" ]]; then
      echo "    release_note: \"${note}\""
    fi
  } >> "$YML_FILE"
done < "$CHANGES_FILE"

ok "Wrote ${YML_FILE}"
echo ""

# ─── Step 5: Scan Gradle project ─────────────────────────────────────────────
PROJECT_DIR=$(cd "$PROJECT_DIR" && pwd)

if [[ ! -d "$PROJECT_DIR" ]]; then
  err "Project directory not found: ${PROJECT_DIR}"
  exit 1
fi

info "Scanning Gradle project at: ${PROJECT_DIR}"
echo ""

# Collect all relevant Gradle files
GRADLE_FILES="${TMPDIR_WORK}/gradle-files.txt"
find "$PROJECT_DIR" \
  \( -name "build.gradle" \
     -o -name "build.gradle.kts" \
     -o -name "gradle.properties" \
     -o -name "libs.versions.toml" \
     -o -name "settings.gradle" \
     -o -name "settings.gradle.kts" \
  \) \
  -not -path "*/.gradle/*" \
  -not -path "*/build/*" \
  2>/dev/null | sort > "$GRADLE_FILES"

gradle_file_count=$(wc -l < "$GRADLE_FILES" | tr -d ' ')
info "Found ${gradle_file_count} Gradle file(s) to scan."
echo ""

# Write results header
{
  echo "============================================================"
  echo "  Spring Boot Upgrade Scan Results"
  echo "  Upgrade path: ${FROM_VERSION} → ${TO_VERSION}"
  echo "  Project: ${PROJECT_DIR}"
  echo "  Generated: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  echo "============================================================"
  echo ""
  echo "Scanned files:"
  while read -r f; do
    echo "  - ${f#${PROJECT_DIR}/}"
  done < "$GRADLE_FILES"
  echo ""
  echo "------------------------------------------------------------"
  echo "  DEPENDENCY MATCHES"
  echo "------------------------------------------------------------"
  echo ""
} > "$TXT_FILE"

# For each changed dependency, search the Gradle files
match_count=0

while IFS='|' read -r prop old_ver new_ver; do
  lib_name="${prop%.version}"

  # Build search patterns:
  #   1. The property name itself (e.g. jackson-bom.version in gradle.properties or TOML)
  #   2. The library name (e.g. jackson-bom)
  #   3. The old version literal (e.g. 2.15.3)
  #   4. Common group ID patterns derived from the lib name
  patterns=()
  patterns+=("$prop")           # e.g. jackson-bom.version
  patterns+=("$lib_name")       # e.g. jackson-bom
  if [[ "$old_ver" != "NEW" ]]; then
    patterns+=("$old_ver")      # e.g. 2.15.3
  fi

  found_in_project=false
  match_details=""

  for pattern in "${patterns[@]}"; do
    while read -r gradle_file; do
      # Search for the pattern in each file
      matches=$(grep -n "$pattern" "$gradle_file" 2>/dev/null) || true
      if [[ -n "$matches" ]]; then
        found_in_project=true
        relative_file="${gradle_file#${PROJECT_DIR}/}"
        while IFS= read -r match_line; do
          match_details+="    ${relative_file}:${match_line}"$'\n'
        done <<< "$matches"
      fi
    done < "$GRADLE_FILES"
  done

  if [[ "$found_in_project" == true ]]; then
    (( match_count++ )) || true

    # De-duplicate match lines
    match_details=$(echo "$match_details" | sort -u)

    # Console output
    echo -e "${BOLD}${lib_name}${NC}"
    echo -e "  ${RED}${old_ver}${NC} → ${GREEN}${new_ver}${NC}  (property: ${prop})"
    echo "$match_details" | while IFS= read -r line; do
      [[ -n "$line" ]] && echo -e "  ${CYAN}${line}${NC}"
    done
    echo ""

    # File output
    {
      echo "${lib_name}"
      echo "  ${old_ver} → ${new_ver}  (property: ${prop})"
      echo "$match_details"
      echo ""
    } >> "$TXT_FILE"
  fi
done < "$CHANGES_FILE"

# ─── Summary ──────────────────────────────────────────────────────────────────
{
  echo "------------------------------------------------------------"
  echo "  SUMMARY"
  echo "------------------------------------------------------------"
  echo ""
  echo "Total dependency changes (BOM diff): ${change_count}"
  echo "Dependencies found in project:       ${match_count}"
  echo ""
  echo "YAML output:  ${YML_FILE}"
  echo "Scan results: ${TXT_FILE}"
} | tee -a "$TXT_FILE"

echo ""
echo -e "${BOLD}═══════════════════════════════════════════════════════════════${NC}"
if [[ $match_count -gt 0 ]]; then
  echo -e "${YELLOW}  ⚠  ${match_count} dependencies in your project need attention.${NC}"
else
  echo -e "${GREEN}  ✓  No affected dependencies found in your project.${NC}"
fi
echo -e "${BOLD}═══════════════════════════════════════════════════════════════${NC}"
echo ""
ok "Done. See ${YML_FILE} and ${TXT_FILE} for details."
