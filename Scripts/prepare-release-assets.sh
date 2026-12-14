#!/bin/bash
# Build the local draft release directory from the already verified PKG.
# This script does not sign, install, or modify the live system. It only creates
# release assets and checksums for a later GitHub draft release.
set -euo pipefail

cd "$(dirname "$0")/.."
project_root="$PWD"

version='1.0.0'
pkg_name="HP-Laser-102w-Driver-Manager-$version-arm64.pkg"
pkg_path="$project_root/build/GitHubRelease/VerifiedArtifacts/$pkg_name"
output_dir="$project_root/build/GitHubRelease/DraftRelease"
source_name="HP-Laser-102w-Driver-Manager-$version-source.tar.gz"
source_path="$output_dir/$source_name"

if [[ ! -f "$pkg_path" || ! -f "$pkg_path.sha256" ]]; then
    printf 'Verified PKG or checksum is missing: %s\n' "$pkg_path" >&2
    printf 'Run Scripts/build-release-pkg.sh first.\n' >&2
    exit 1
fi

if ! /usr/bin/grep -Fq "  $pkg_name" "$pkg_path.sha256"; then
    printf 'PKG checksum file does not refer to %s\n' "$pkg_name" >&2
    exit 1
fi
(cd "$(dirname "$pkg_path")" && /usr/bin/shasum -a 256 -c "$pkg_name.sha256")

work_dir="$( /usr/bin/mktemp -d /private/tmp/hp102w-release-assets.XXXXXXXX )"
cleanup() {
    /bin/rm -rf "$work_dir"
}
trap cleanup EXIT

source_root="$work_dir/HP-Laser-102w-Driver-Manager-$version"
/bin/mkdir -p "$source_root" "$output_dir"

# Include all project source needed to inspect, build, and reproduce the shipped
# artifacts. Docs are local-only engineering records and are excluded entirely.
/usr/bin/rsync -a \
    --exclude '.git/' \
    --exclude '.DS_Store' \
    --exclude '._*' \
    --exclude 'build/' \
    --exclude 'DerivedData/' \
    --exclude 'xcuserdata/' \
    --exclude '*.xcuserstate' \
    --exclude '*.xcresult' \
    --exclude '.workbuddy/' \
    --exclude 'LocalDiagnostics/' \
    --exclude 'LocalRelease/' \
    --exclude 'Logs/' \
    --exclude '*.log' \
    --exclude '*.ips' \
    --exclude '*.crash' \
    --exclude '*.p12' \
    --exclude '*.pfx' \
    --exclude '*.pem' \
    --exclude '*.key' \
    --exclude '*.p8' \
    --exclude '*.cer' \
    --exclude '*.mobileprovision' \
    --exclude '*.provisionprofile' \
    --exclude 'Config/Signing.local.xcconfig' \
    .github App CLI Config Drivers Helper Shared Scripts Tests ThirdParty \
    HPLaser102wDriverManager.xcodeproj \
    README.md INSTALL.md CONTRIBUTING.md SECURITY.md LICENSE COPYRIGHT NOTICE \
    project.yml checksums.sha256 .gitignore \
    "$source_root/"

cat > "$source_root/SOURCE-OFFER.txt" <<'EOF'
HP Laser 102w Driver Manager 1.0.0

This archive contains the source used for the 1.0.0 arm64 release, including
the project's own source and the bundled SpliX 2.0.2 source tree. The release
PKG is built with Scripts/build-release-pkg.sh. The SpliX build notes are in
ThirdParty/SpliX-2.0.2/BUILD-NOTES.md, including the upstream tag, commit,
known build options, and the documented limits of build reproducibility.

The local signing configuration Config/Signing.local.xcconfig is intentionally
not included. Release artifacts are unsigned/ad-hoc and do not require an
Apple Developer Program identity.
EOF

/usr/bin/xattr -cr "$source_root" 2>/dev/null || true
COPYFILE_DISABLE=1 /usr/bin/tar -czf "$source_path" -C "$work_dir" \
    "HP-Laser-102w-Driver-Manager-$version"

if /usr/bin/tar -tzf "$source_path" | /usr/bin/grep -Fxq \
    "HP-Laser-102w-Driver-Manager-$version/Config/Signing.local.xcconfig"; then
    printf 'Source archive unexpectedly contains local signing configuration.\n' >&2
    exit 1
fi
for required in \
    'HP-Laser-102w-Driver-Manager-1.0.0/Scripts/build-release-pkg.sh' \
    'HP-Laser-102w-Driver-Manager-1.0.0/Shared/Sources/InstallModels.swift' \
    'HP-Laser-102w-Driver-Manager-1.0.0/Helper/Sources/DriverDiagnostics.swift' \
    'HP-Laser-102w-Driver-Manager-1.0.0/ThirdParty/SpliX-2.0.2/source/src/rastertoqpdl.cpp' \
    'HP-Laser-102w-Driver-Manager-1.0.0/ThirdParty/SpliX-2.0.2/BUILD-NOTES.md' \
    'HP-Laser-102w-Driver-Manager-1.0.0/ThirdParty/SpliX-2.0.2/patch/HP-Laser-102w.ppd.patch' \
    'HP-Laser-102w-Driver-Manager-1.0.0/Scripts/rebuild-ppd.sh' \
    'HP-Laser-102w-Driver-Manager-1.0.0/ThirdParty/SpliX-2.0.2/COPYING' \
    'HP-Laser-102w-Driver-Manager-1.0.0/LICENSE' \
    'HP-Laser-102w-Driver-Manager-1.0.0/COPYRIGHT' \
    'HP-Laser-102w-Driver-Manager-1.0.0/NOTICE' \
    'HP-Laser-102w-Driver-Manager-1.0.0/CONTRIBUTING.md' \
    'HP-Laser-102w-Driver-Manager-1.0.0/SECURITY.md' \
    'HP-Laser-102w-Driver-Manager-1.0.0/.github/workflows/static-checks.yml'
do
    if ! /usr/bin/tar -tzf "$source_path" | /usr/bin/grep -Fxq "$required"; then
        printf 'Source archive is missing: %s\n' "$required" >&2
        exit 1
    fi
done

if /usr/bin/tar -tzf "$source_path" | /usr/bin/grep -Eq '(^|/)(\.DS_Store|\._[^/]+)$'; then
    printf 'Source archive contains Finder metadata or AppleDouble entries.\n' >&2
    exit 1
fi

unexpected_docs="$(/usr/bin/tar -tzf "$source_path" \
    | /usr/bin/grep '^HP-Laser-102w-Driver-Manager-1\.0\.0/Docs/' || true)"
if [[ -n "$unexpected_docs" ]]; then
    printf 'Source archive unexpectedly contains local Docs entries:\n%s\n' "$unexpected_docs" >&2
    exit 1
fi

# Repository hygiene checks. These intentionally run before the archive is
# copied to the draft release directory, so an accidental local value cannot
# be published as a release asset.
if [[ -e "$source_root/Config/Signing.local.xcconfig" ]]; then
    printf 'Source archive tree contains local signing configuration.\n' >&2
    exit 1
fi
if /usr/bin/grep -REn '/Users/[A-Za-z0-9._-]+' "$source_root" >/dev/null 2>&1; then
    printf 'Source archive tree contains a local absolute user path.\n' >&2
    exit 1
fi

if /usr/bin/tar -xzOf "$source_path" 2>/dev/null | /usr/bin/grep -Eq '/Users/[A-Za-z0-9._-]+'; then
    printf 'Source archive contains a local absolute user path.\n' >&2
    exit 1
fi

/bin/cp "$pkg_path" "$output_dir/$pkg_name"
/bin/cp "$pkg_path.sha256" "$output_dir/$pkg_name.sha256"
/bin/cp INSTALL.md "$output_dir/INSTALL.md"
/bin/cp CONTRIBUTING.md "$output_dir/CONTRIBUTING.md"
/bin/cp SECURITY.md "$output_dir/SECURITY.md"
/bin/cp README.md "$output_dir/README.md"
/bin/cp LICENSE "$output_dir/LICENSE"
/bin/cp COPYRIGHT "$output_dir/COPYRIGHT"
/bin/cp NOTICE "$output_dir/NOTICE"

(cd "$output_dir" && /usr/bin/shasum -a 256 "$source_name" > "$source_name.sha256")

cat > "$output_dir/ASSETS.txt" <<EOF
version=$version
pkg=$pkg_name
pkg_sha256=$(/usr/bin/shasum -a 256 "$pkg_path" | /usr/bin/awk '{print $1}')
source=$source_name
source_sha256=$(/usr/bin/shasum -a 256 "$source_path" | /usr/bin/awk '{print $1}')
generated_at=$(/bin/date -u '+%Y-%m-%dT%H:%M:%SZ')
EOF

printf 'Draft release assets ready: %s\n' "$output_dir"
/bin/ls -lh "$output_dir"
