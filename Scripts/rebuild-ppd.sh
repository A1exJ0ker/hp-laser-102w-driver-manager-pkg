#!/bin/bash
# Rebuild the shipped PPD from the vendored SpliX 2.0.2 source and verify it
# byte-for-byte against Drivers/HP-Laser-102w/PPD/HP-Laser-102w.ppd.
#
# The upstream hp.drv.in uses a custom "#import" directive that ppdc does not
# understand directly, so compilation must go through the upstream compile.sh
# preprocessor. The project-specific edits are recorded as a unified diff in
# ThirdParty/SpliX-2.0.2/patch/, not hidden in a hand-edited generated file.
set -euo pipefail

cd "$(dirname "$0")/.."
project_root="$PWD"

source_ppd_dir="ThirdParty/SpliX-2.0.2/source/ppd"
patch_file="ThirdParty/SpliX-2.0.2/patch/HP-Laser-102w.ppd.patch"
expected_ppd="Drivers/HP-Laser-102w/PPD/HP-Laser-102w.ppd"

for tool in ppdc patch diff; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        printf 'Required tool not found: %s\n' "$tool" >&2
        exit 1
    fi
done

if [[ ! -f "$patch_file" ]]; then
    printf 'PPD patch not found: %s\n' "$patch_file" >&2
    exit 1
fi

work_dir="$(mktemp -d /private/tmp/hp102w-ppd.XXXXXXXX)"
cleanup() {
    /bin/rm -rf "$work_dir"
}
trap cleanup EXIT

/bin/cp "$source_ppd_dir"/*.in "$source_ppd_dir"/*.defs "$source_ppd_dir/compile.sh" "$work_dir/"

(
    cd "$work_dir"
    sh ./compile.sh hp.drv.in -I . -d ./ >/dev/null
)

generated_ppd="$work_dir/laser10x.ppd"
if [[ ! -f "$generated_ppd" ]]; then
    printf 'Upstream compile.sh did not produce laser10x.ppd\n' >&2
    exit 1
fi

(
    cd "$work_dir"
    patch -p0 --quiet < "$project_root/$patch_file"
)

if ! cmp -s "$generated_ppd" "$project_root/$expected_ppd"; then
    printf 'Rebuilt PPD does not match %s\n' "$expected_ppd" >&2
    diff -u "$project_root/$expected_ppd" "$generated_ppd" >&2 || true
    exit 1
fi

printf 'PPD rebuilt and verified: %s\n' "$expected_ppd"
