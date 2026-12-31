#!/bin/bash
# Збирає BlackoutBar.pkg, який запускає install.sh: packaging/build-pkg.sh [куди покласти]
# Без підпису Developer ID і нотаризації macOS блокує завантажений .pkg.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="${1:-BlackoutBar.pkg}"
scripts="$(mktemp -d)"
trap 'rm -rf "$scripts"' EXIT
install -m 755 "$here/postinstall" "$here/../install.sh" "$scripts/"
pkgbuild --nopayload --scripts "$scripts" --identifier io.github.19ak68.blackout-bar --version 1.0 "$out"
