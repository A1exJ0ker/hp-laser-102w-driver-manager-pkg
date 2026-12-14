#!/bin/bash
# Manual fallback entry point installed at
# /Library/Printers/HP-Laser-102w/uninstall.sh.
#
# The App is the normal uninstall path. This script exists only for the case
# where the App cannot run but the installed fixed CLI is still available.
# It delegates to the same `hp102wctl uninstall` implementation so queue,
# filter, installation-directory, warning, and receipt behavior cannot drift.
#
# The CLI removes managed components only. It does not delete the App in
# /Applications, user preferences, or pkgutil receipts. In particular, this
# script does not run `pkgutil --forget`.
set -euo pipefail

if [[ "$EUID" -ne 0 ]]; then
    printf 'This uninstaller needs root privileges.\n' >&2
    printf 'Use the App when possible. Maintenance fallback: sudo /Library/Printers/HP-Laser-102w/uninstall.sh\n' >&2
    exit 1
fi

cli_path='/Library/Printers/HP-Laser-102w/bin/hp102wctl'
if [[ ! -f "$cli_path" || ! -x "$cli_path" ]]; then
    printf 'The fixed CLI is unavailable: %s\n' "$cli_path" >&2
    printf 'Reinstall the PKG or use the App maintenance path before retrying.\n' >&2
    exit 1
fi

exec "$cli_path" uninstall
