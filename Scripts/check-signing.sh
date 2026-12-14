#!/bin/bash
# Read-only signing diagnostics for local development and release audits.
# This script never prints a team identifier or certificate identity.
set -euo pipefail

cd "$(dirname "$0")/.."

redact() {
    /usr/bin/sed -E \
        -e 's/(DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*).*/\1<redacted>/' \
        -e 's/(DevelopmentTeam[[:space:]]*=[[:space:]]*).*/\1<redacted>/' \
        -e '/TeamIdentifier[[:space:]]*=[[:space:]]*not set/!s/(TeamIdentifier[[:space:]]*=[[:space:]]*).*/\1<redacted>/' \
        -e 's/"[^"]*Apple Development[^"]*"/"<redacted identity>"/g' \
        -e 's/SHA-1:[[:space:]]*[0-9A-Fa-f]+/SHA-1: <redacted>/g' \
        -e 's/SHA-256:[[:space:]]*[0-9A-Fa-f]+/SHA-256: <redacted>/g' \
        -e 's/[A-F0-9]{40}/<redacted sha>/g'
}

printf '%s\n' '== Local configuration =='
if [[ -f Config/Signing.local.xcconfig ]]; then
    if /usr/bin/grep -Eq '^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=' Config/Signing.local.xcconfig; then
        printf 'Config/Signing.local.xcconfig: present, DEVELOPMENT_TEAM configured\n'
    else
        printf 'Config/Signing.local.xcconfig: present, DEVELOPMENT_TEAM missing\n'
    fi
else
    printf 'Config/Signing.local.xcconfig: absent (development identity not configured)\n'
fi

printf '%s\n' '== Shared configuration guard =='
signing_config='Config/Signing.xcconfig'
release_guard_ok=1
if [[ ! -f "$signing_config" ]]; then
    printf 'Config/Signing.xcconfig: missing\n'
    release_guard_ok=0
else
    local_include_line="$(/usr/bin/grep -nE '^[[:space:]]*#include\?[[:space:]]*"Signing\.local\.xcconfig"' "$signing_config" | /usr/bin/head -n 1 | /usr/bin/cut -d: -f1 || true)"
    for setting in \
        'CODE_SIGNING_ALLOWED\[config=Release\][[:space:]]*=[[:space:]]*NO' \
        'CODE_SIGNING_REQUIRED\[config=Release\][[:space:]]*=[[:space:]]*NO' \
        'CODE_SIGN_IDENTITY\[config=Release\][[:space:]]*=' \
        'DEVELOPMENT_TEAM\[config=Release\][[:space:]]*='
    do
        line="$(/usr/bin/grep -nE "^[[:space:]]*$setting" "$signing_config" | /usr/bin/head -n 1 | /usr/bin/cut -d: -f1 || true)"
        if [[ -z "$line" ]]; then
            printf 'Missing Release override: %s\n' "$setting"
            release_guard_ok=0
        elif [[ -n "$local_include_line" && "$line" -le "$local_include_line" ]]; then
            printf 'Release override appears before local include: %s\n' "$setting"
            release_guard_ok=0
        fi
    done
    if [[ "$release_guard_ok" -eq 1 ]]; then
        printf 'Release signing overrides are present after the optional local include.\n'
    fi
fi

printf '%s\n' '== Available signing identities =='
if ! identities="$(/usr/bin/security find-identity -v -p codesigning 2>&1)"; then
    printf '%s\n' "$identities" | redact
else
    count="$(printf '%s\n' "$identities" | /usr/bin/grep -Ec '^[[:space:]]*[0-9]+\)' || true)"
    printf 'valid identities: %s\n' "${count:-0}"
    printf '%s\n' "$identities" | redact
fi

printf '%s\n' '== Release PKG signature =='
pkg_path="$(/usr/bin/find build/GitHubRelease/VerifiedArtifacts -maxdepth 1 -name '*.pkg' -type f 2>/dev/null | /usr/bin/sort | /usr/bin/tail -n 1 || true)"
if [[ -z "$pkg_path" ]]; then
    printf 'No release PKG found; run Scripts/build-release-pkg.sh first.\n'
else
    printf 'PKG: %s\n' "$pkg_path"
    pkg_signature="$(/usr/sbin/pkgutil --check-signature "$pkg_path" 2>&1 || true)"
    printf '%s\n' "$pkg_signature" | redact
fi

printf '%s\n' '== App/CLI verification inside the PKG =='
if [[ -z "$pkg_path" ]]; then
    exit 0
fi

work_dir="$(/usr/bin/mktemp -d /private/tmp/hp102w-signing-check.XXXXXXXX)"
cleanup() {
    /bin/rm -rf "$work_dir"
}
trap cleanup EXIT

/usr/sbin/pkgutil --expand "$pkg_path" "$work_dir/expanded"
payload_dir="$work_dir/payload"
/bin/mkdir -p "$payload_dir"
/usr/bin/ditto -x -z "$work_dir/expanded/Payload" "$payload_dir"

app_path="$payload_dir/Applications/HP Laser 102w Driver Manager.app"
cli_path="$payload_dir/Library/Printers/HP-Laser-102w/bin/hp102wctl"

check_app() {
    local path="$1"
    if [[ ! -d "$path" ]]; then
        printf 'App missing: %s\n' "$path"
        return 1
    fi
    printf 'App signature:\n'
    /usr/bin/codesign --verify --deep --strict --verbose=2 "$path" 2>&1 | redact
    /usr/bin/codesign -dv --verbose=4 "$path" 2>&1 | /usr/bin/grep -E '^(Signature|Format|TeamIdentifier|Sealed Resources)' | redact
}

check_cli() {
    local path="$1"
    if [[ ! -x "$path" ]]; then
        printf 'CLI missing or not executable: %s\n' "$path"
        return 1
    fi
    printf 'CLI signature:\n'
    /usr/bin/codesign --verify --strict --verbose=2 "$path" 2>&1 | redact
    /usr/bin/codesign -dv --verbose=4 "$path" 2>&1 | /usr/bin/grep -E '^(Signature|Format|TeamIdentifier)' | redact
}

check_app "$app_path"
check_cli "$cli_path"

if [[ "$release_guard_ok" -ne 1 ]]; then
    exit 1
fi
