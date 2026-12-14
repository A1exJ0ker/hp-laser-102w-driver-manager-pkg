#!/bin/bash
# Read-only checks for files that would become public in a Git repository or
# source archive. No local identifier or secret is embedded in this script.
set -euo pipefail

cd "$(dirname "$0")/.."

public_paths=(
    .github
    App
    CLI
    Drivers
    Helper
    Shared
    Scripts
    Tests
    ThirdParty
    .gitignore
    CONTRIBUTING.md
    COPYRIGHT
    INSTALL.md
    LICENSE
    NOTICE
    README.md
    SECURITY.md
    checksums.sha256
    project.yml
    HPLaser102wDriverManager.xcodeproj
)

# Config is public, but Signing.local.xcconfig is local-only and must never be
# included in the scan set or copied into a release tree.
public_paths+=(Config/Signing.xcconfig Config/Signing.local.xcconfig.example)

fail=0
report() {
    printf 'FAIL: %s\n' "$1" >&2
    fail=1
}

scan_paths=()
while IFS= read -r -d '' path; do
    case "$path" in
        */xcuserdata/*|*/DerivedData/*|*/build/*|Scripts/check-public-tree.sh) continue ;;
    esac
    scan_paths+=("$path")
done < <(/usr/bin/find "${public_paths[@]}" -type f -print0)

if [[ -f Config/Signing.local.xcconfig ]]; then
    printf 'INFO: Config/Signing.local.xcconfig exists locally; it must remain ignored.\n'
fi

if /usr/bin/grep -REn '/Users/[A-Za-z0-9._-]+' "${scan_paths[@]}" >/dev/null 2>&1; then
    report 'public paths contain an absolute local user path'
    /usr/bin/grep -REn '/Users/[A-Za-z0-9._-]+' "${scan_paths[@]}" >&2 || true
fi

if /usr/bin/grep -REn 'BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY|BEGIN CERTIFICATE' \
    "${scan_paths[@]}" >/dev/null 2>&1; then
    report 'public paths contain private-key or certificate material'
    /usr/bin/grep -REn 'BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY|BEGIN CERTIFICATE' \
        "${scan_paths[@]}" >&2 || true
fi

if /usr/bin/grep -nE '^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*[^[:space:]]+' \
    HPLaser102wDriverManager.xcodeproj/project.pbxproj >/dev/null 2>&1; then
    report 'generated project contains a literal Development Team value'
    /usr/bin/grep -nE '^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=' \
        HPLaser102wDriverManager.xcodeproj/project.pbxproj >&2 || true
fi

if [[ -f Config/Signing.local.xcconfig ]]; then
    local_team="$(/usr/bin/sed -nE \
        's/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*([^[:space:]]+).*/\1/p' \
        Config/Signing.local.xcconfig | /usr/bin/head -n 1)"
    if [[ -n "$local_team" ]] && /usr/bin/grep -RFn "$local_team" "${scan_paths[@]}" >/dev/null 2>&1; then
        report 'the local Development Team value appears in public paths'
        /usr/bin/grep -RFn "$local_team" "${scan_paths[@]}" >&2 || true
    fi
fi

if [[ "$fail" -ne 0 ]]; then
    exit 1
fi

printf 'Public tree checks passed.\n'
