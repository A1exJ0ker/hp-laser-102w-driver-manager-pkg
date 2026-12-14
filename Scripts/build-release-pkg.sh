#!/bin/bash
# Build one unsigned component package containing the App, privileged CLI,
# driver resources, CUPS filter and PPD.
# The package is intentionally unsigned: users allow it once via right-click > Open,
# and the installed App then carries no quarantine attribute.
set -euo pipefail

cd "$(dirname "$0")/.."
project_root="$PWD"

bash Scripts/check-public-tree.sh

work_dir="$(mktemp -d /private/tmp/hp102w-release-pkg.XXXXXXXX)"
cleanup() {
    if [[ "${KEEP_PKG_WORK_DIR:-0}" != "1" ]]; then
        /bin/rm -rf "$work_dir"
    else
        printf 'KEEP_PKG_WORK_DIR=1, preserved work dir: %s\n' "$work_dir" >&2
    fi
}
trap cleanup EXIT

app_name='HP Laser 102w Driver Manager'
app_rel_path="Applications/$app_name.app"
pkg_identifier='com.Manager.HPLaser102wDriver.pkg'
install_root_rel='Library/Printers/HP-Laser-102w'
driver_root_rel="$install_root_rel/Drivers/HP-Laser-102w"
cli_rel_path="$install_root_rel/bin/hp102wctl"
filter_rel_path='Drivers/HP-Laser-102w/arm64/rastertoqpdl'
ppd_rel_path='Drivers/HP-Laser-102w/PPD/HP-Laser-102w.ppd'
manifest_rel_path='Drivers/HP-Laser-102w/manifest.json'
license_rel_path='Drivers/HP-Laser-102w/LICENSES/GPL-2.0.txt'
filter_expected_sha='ed253f2635016ac09815506d83cfd15a7d4f9db2318f65032e667b1604dfb4b0'
ppd_expected_sha='181eec621b0ec3cfbd4a503e08f17755fac69fb28c2cda2e312ad1c502671475'

staging_dir="$work_dir/staging"
scripts_dir="$work_dir/scripts"
derived_data="$work_dir/DerivedData"
output_dir="$project_root/build/GitHubRelease/VerifiedArtifacts"

# Build inputs are public source files. Fail early if a local Team ID, local
# signing configuration, or absolute user path slips into the reproducible tree.
if /usr/bin/grep -REn '/Users/[A-Za-z0-9._-]+' \
    App CLI Config Drivers Helper Shared Scripts Tests ThirdParty \
    README.md INSTALL.md CONTRIBUTING.md SECURITY.md LICENSE COPYRIGHT NOTICE \
    project.yml checksums.sha256 \
    HPLaser102wDriverManager.xcodeproj \
    --exclude-dir=xcuserdata --exclude-dir=DerivedData --exclude-dir=build \
    --exclude='*.xcuserstate' >/dev/null 2>&1; then
    printf 'Public build inputs contain a local absolute user path.\n' >&2
    exit 1
fi

mkdir -p "$staging_dir/Applications" \
    "$staging_dir/usr/local/libexec/cups/filter" \
    "$staging_dir/$install_root_rel/bin" \
    "$staging_dir/$driver_root_rel" \
    "$scripts_dir" "$output_dir"

sha256_of() {
    /usr/bin/shasum -a 256 "$1" | /usr/bin/awk '{print $1}'
}

assert_sha256() {
    local expected="$1" path="$2" actual
    actual="$(sha256_of "$path")"
    if [[ "$actual" != "$expected" ]]; then
        printf 'SHA-256 mismatch for %s: expected %s, got %s\n' "$path" "$expected" "$actual" >&2
        exit 1
    fi
}

# Fail before the (slow) App build if the shipped driver resources changed.
assert_sha256 "$filter_expected_sha" "$filter_rel_path"
assert_sha256 "$ppd_expected_sha" "$ppd_rel_path"
bash Scripts/rebuild-ppd.sh >/dev/null

# The target PKG architecture ships unsigned/ad-hoc artifacts without Apple
# Developer Program identity. For local payload verification we override signing
# on the command line only; we never write these overrides into project files.
common_build_flags=(
    -project HPLaser102wDriverManager.xcodeproj
    -configuration Release
    -destination 'platform=macOS'
    -derivedDataPath "$derived_data"
    CODE_SIGNING_ALLOWED=NO
    CODE_SIGNING_REQUIRED=NO
    CODE_SIGN_IDENTITY=
    DEVELOPMENT_TEAM=
)

xcodebuild \
    "${common_build_flags[@]}" \
    -scheme App \
    build \
    'OTHER_SWIFT_FLAGS=-disable-sandbox'

xcodebuild \
    "${common_build_flags[@]}" \
    -scheme hp102wctl \
    build

app_bundle="$derived_data/Build/Products/Release/$app_name.app"
cli_binary="$derived_data/Build/Products/Release/hp102wctl"
if [[ ! -d "$app_bundle" ]]; then
    printf 'Built App not found at %s\n' "$app_bundle" >&2
    exit 1
fi
if [[ ! -x "$cli_binary" ]]; then
    printf 'Built CLI not found at %s\n' "$cli_binary" >&2
    exit 1
fi
app_info_plist="$app_bundle/Contents/Info.plist"
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app_info_plist")"
if [[ -z "$version" || "$version" == *'/'* ]]; then
    printf 'Invalid CFBundleShortVersionString: %s\n' "$version" >&2
    exit 1
fi

# Payload: installed at / with --install-location /.
/usr/bin/ditto "$app_bundle" "$staging_dir/$app_rel_path"
/usr/bin/rsync -a --exclude '.DS_Store' "Drivers/HP-Laser-102w/" "$staging_dir/$driver_root_rel/"
/bin/cp "$cli_binary" "$staging_dir/$cli_rel_path"
/bin/cp "$filter_rel_path" "$staging_dir/usr/local/libexec/cups/filter/rastertoqpdl"
/bin/cp Scripts/pkg-scripts/uninstall.sh "$staging_dir/$install_root_rel/uninstall.sh"
/bin/cp INSTALL.md "$staging_dir/$install_root_rel/INSTALL.txt"
# GPLv2 binary distribution must carry the license text and notices with the
# payload. NOTICE identifies the project and the bundled SpliX source.
/bin/cp LICENSE "$staging_dir/$install_root_rel/LICENSE.txt"
/bin/cp COPYRIGHT "$staging_dir/$install_root_rel/COPYRIGHT.txt"
/bin/cp NOTICE "$staging_dir/$install_root_rel/NOTICE.txt"

# Extended attributes on downloaded sources can become AppleDouble entries
# (for example `._rastertoqpdl`) inside the package payload. Clear metadata only
# from the temporary staging tree; the source files and installed bundle are
# left untouched.
/usr/bin/xattr -cr "$staging_dir"

/bin/chmod 755 "$staging_dir/$cli_rel_path"
/bin/chmod 755 "$staging_dir/$install_root_rel/uninstall.sh"
/bin/chmod 755 "$staging_dir/usr/local/libexec/cups/filter/rastertoqpdl"
/bin/chmod 644 "$staging_dir/$install_root_rel/INSTALL.txt" \
    "$staging_dir/$install_root_rel/LICENSE.txt" \
    "$staging_dir/$install_root_rel/COPYRIGHT.txt" \
    "$staging_dir/$install_root_rel/NOTICE.txt" \
    "$staging_dir/$driver_root_rel/PPD/HP-Laser-102w.ppd" \
    "$staging_dir/$driver_root_rel/manifest.json" \
    "$staging_dir/$driver_root_rel/LICENSES/GPL-2.0.txt"
/usr/bin/cmp "$staging_dir/$install_root_rel/LICENSE.txt" LICENSE
/usr/bin/cmp "$staging_dir/$install_root_rel/COPYRIGHT.txt" COPYRIGHT
/usr/bin/cmp "$staging_dir/$install_root_rel/NOTICE.txt" NOTICE
/usr/bin/cmp "$staging_dir/$driver_root_rel/LICENSES/GPL-2.0.txt" \
    "$license_rel_path"
assert_sha256 "$filter_expected_sha" "$staging_dir/$driver_root_rel/arm64/rastertoqpdl"
assert_sha256 "$ppd_expected_sha" "$staging_dir/$driver_root_rel/PPD/HP-Laser-102w.ppd"

# Sign the complete staged App ad-hoc so its resources are sealed without a
# Team ID. This is not a Developer ID signature and does not affect Gatekeeper's
# first-open warning; it only keeps the installed bundle internally consistent.
/usr/bin/codesign --force --sign - --timestamp=none "$staging_dir/$app_rel_path"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$staging_dir/$app_rel_path"
app_signing_details="$(/usr/bin/codesign -dv --verbose=4 "$staging_dir/$app_rel_path" 2>&1)"
if ! /usr/bin/grep -Fxq 'Signature=adhoc' <<<"$app_signing_details" \
    || ! /usr/bin/grep -Fxq 'TeamIdentifier=not set' <<<"$app_signing_details"; then
    printf 'Staged App is not the expected ad-hoc signature without a Team ID:\n%s\n' \
        "$app_signing_details" >&2
    exit 1
fi

# The CLI is linker-signed by the toolchain. Verify that it remains ad-hoc and
# carries no Team ID, so the release does not silently depend on a developer identity.
/usr/bin/codesign --verify --strict --verbose=2 "$staging_dir/$cli_rel_path"
cli_signing_details="$(/usr/bin/codesign -dv --verbose=4 "$staging_dir/$cli_rel_path" 2>&1)"
if ! /usr/bin/grep -Fxq 'Signature=adhoc' <<<"$cli_signing_details" \
    || ! /usr/bin/grep -Fxq 'TeamIdentifier=not set' <<<"$cli_signing_details"; then
    printf 'Staged CLI is not the expected ad-hoc signature without a Team ID:\n%s\n' \
        "$cli_signing_details" >&2
    exit 1
fi

# Only postinstall is a package script; uninstall.sh ships as payload.
/bin/cp Scripts/pkg-scripts/postinstall "$scripts_dir/postinstall"
/bin/chmod 755 "$scripts_dir/postinstall"
/usr/bin/printf '%s\n' "$version" > "$scripts_dir/pkg-version.txt"

# macOS Installer relocates an App to an existing copy with the same bundle
# identifier by default. That can silently install this release into an old
# development build directory instead of /Applications. Disable relocation so
# the fixed PKG layout is authoritative.
component_plist="$work_dir/components.plist"
/usr/bin/pkgbuild --analyze --root "$staging_dir" "$component_plist"
component_count="$(/usr/libexec/PlistBuddy -c 'Print' "$component_plist" 2>/dev/null | /usr/bin/grep -c 'RootRelativeBundlePath' || true)"
if [[ "$component_count" -ne 1 ]]; then
    printf 'Expected exactly one component bundle, found %s\n' "$component_count" >&2
    exit 1
fi
if ! /usr/libexec/PlistBuddy -c 'Print :0:RootRelativeBundlePath' "$component_plist" \
    | /usr/bin/grep -Fxq 'Applications/HP Laser 102w Driver Manager.app'; then
    printf 'Unexpected component bundle path in %s\n' "$component_plist" >&2
    exit 1
fi
/usr/libexec/PlistBuddy -c 'Set :0:BundleIsRelocatable false' "$component_plist"
if [[ "$(/usr/libexec/PlistBuddy -c 'Print :0:BundleIsRelocatable' "$component_plist")" != 'false' ]]; then
    printf 'Failed to disable App bundle relocation in %s\n' "$component_plist" >&2
    exit 1
fi

pkg_name="HP-Laser-102w-Driver-Manager-$version-arm64.pkg"
pkg_path="$work_dir/$pkg_name"

# The package is unsigned on purpose. Do not add --sign here.
/usr/bin/pkgbuild \
    --root "$staging_dir" \
    --scripts "$scripts_dir" \
    --component-plist "$component_plist" \
    --identifier "$pkg_identifier" \
    --install-location / \
    --version "$version" \
    --ownership recommended \
    "$pkg_path"

# Read-only verification: payload contents, expansion structure, signature
# absence, and checksum. Nothing below installs or modifies the live system.
payload_list="$work_dir/payload.txt"
/usr/sbin/pkgutil --payload-files "$pkg_path" \
    | /usr/bin/sed 's#^\./##' > "$payload_list"
for expected in \
    "$app_rel_path" \
    "$app_rel_path/Contents/Info.plist" \
    "$cli_rel_path" \
    "$driver_root_rel/manifest.json" \
    "$driver_root_rel/arm64/rastertoqpdl" \
    "$driver_root_rel/PPD/HP-Laser-102w.ppd" \
    "$driver_root_rel/LICENSES/GPL-2.0.txt" \
    'usr/local/libexec/cups/filter/rastertoqpdl' \
    "$install_root_rel/uninstall.sh" \
    "$install_root_rel/INSTALL.txt" \
    "$install_root_rel/LICENSE.txt" \
    "$install_root_rel/COPYRIGHT.txt" \
    "$install_root_rel/NOTICE.txt"
do
    if ! /usr/bin/grep -Fxq "$expected" "$payload_list"; then
        printf 'Missing payload entry: %s\n' "$expected" >&2
        exit 1
    fi
done

legacy_payload_pattern='HPLaser102wDriverHelper|HPLaser102wDriver\.Helper|Contents/Library/LaunchDaemons|SMAppService|HelperXPCProtocol|HelperConnectionManager|DaemonServiceManager'
if /usr/bin/grep -Eqi "$legacy_payload_pattern" "$payload_list"; then
    printf 'Payload contains legacy Helper/XPC/LaunchDaemon/SMAppService artifacts:\n' >&2
    /usr/bin/grep -Ei "$legacy_payload_pattern" "$payload_list" >&2
    exit 1
fi
if /usr/bin/grep -Eq '(^|/)\._' "$payload_list"; then
    printf 'Payload contains AppleDouble metadata entries:\n' >&2
    /usr/bin/grep -E '(^|/)\._' "$payload_list" >&2
    exit 1
fi

if [[ ! -x "$staging_dir/$cli_rel_path" ]]; then
    printf 'CLI is not executable in staging: %s\n' "$staging_dir/$cli_rel_path" >&2
    exit 1
fi

expanded_dir="$work_dir/expanded"
/usr/sbin/pkgutil --expand "$pkg_path" "$expanded_dir"
if [[ ! -f "$expanded_dir/Scripts/postinstall" ]]; then
    printf 'Expanded package is missing Scripts/postinstall\n' >&2
    exit 1
fi
if [[ ! -f "$expanded_dir/Scripts/pkg-version.txt" ]]; then
    printf 'Expanded package is missing Scripts/pkg-version.txt\n' >&2
    exit 1
fi
if /usr/bin/grep -Eq 'relocatable="true"' "$expanded_dir/PackageInfo" \
    || /usr/bin/grep -Eq '<relocate>' "$expanded_dir/PackageInfo"; then
    printf 'Expanded package still allows App bundle relocation:\n' >&2
    /usr/bin/grep -E 'relocatable="true"|<relocate>|Applications/HP Laser' "$expanded_dir/PackageInfo" >&2 || true
    exit 1
fi
if [[ -e "$expanded_dir/Signature" ]]; then
    printf 'Package unexpectedly contains a Signature; unsigned build required\n' >&2
    exit 1
fi

(cd "$work_dir" && /usr/bin/shasum -a 256 "$pkg_name" > "$pkg_name.sha256")
/bin/mv "$pkg_path" "$work_dir/$pkg_name.sha256" "$output_dir/"
(cd "$output_dir" && /usr/bin/shasum -a 256 -c "$pkg_name.sha256")

printf 'Payload entries verified:\n'
/usr/bin/sed 's/^/  /' "$payload_list"
printf 'Unsigned pkg ready: %s/%s\n' "$output_dir" "$pkg_name"
