#!/bin/bash
# Збирає BlackoutBar.pkg, який запускає install.sh: packaging/build-pkg.sh [куди покласти]
# Щоб macOS не блокувала завантажений файл, його треба підписати й перевірити в Apple:
#   SIGN_IDENTITY="Developer ID Installer: Ім'я (TEAMID)" NOTARY_PROFILE=blackout-bar packaging/build-pkg.sh
# Профіль один раз створює: xcrun notarytool store-credentials blackout-bar
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="${1:-BlackoutBar.pkg}"
id=io.github.19ak68.blackout-bar
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

mkdir "$work/scripts"
install -m 755 "$here/postinstall" "$here/../install.sh" "$work/scripts/"
pkgbuild --nopayload --scripts "$work/scripts" --identifier "$id" --version 1.0 "$work/timer.pkg"

# Без hostArchitectures Mac з Apple Silicon може попросити встановити Rosetta.
cat >"$work/distribution.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
  <title>Таймер світла</title>
  <welcome file="welcome.html" mime-type="text/html"/>
  <conclusion file="conclusion.html" mime-type="text/html"/>
  <options customize="never" require-scripts="false" hostArchitectures="arm64,x86_64"/>
  <domains enable_localSystem="true"/>
  <volume-check><allowed-os-versions><os-version min="12.0"/></allowed-os-versions></volume-check>
  <choices-outline><line choice="timer"/></choices-outline>
  <choice id="timer" title="Таймер світла"><pkg-ref id="$id"/></choice>
  <pkg-ref id="$id" version="1.0">timer.pkg</pkg-ref>
</installer-gui-script>
XML

args=(--distribution "$work/distribution.xml" --resources "$here/resources" --package-path "$work")
if [ -n "${SIGN_IDENTITY:-}" ]; then args+=(--sign "$SIGN_IDENTITY" --timestamp); fi
productbuild "${args[@]}" "$out"

if [ -n "${NOTARY_PROFILE:-}" ]; then
  xcrun notarytool submit "$out" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$out"
  spctl --assess --type install --verbose "$out"
fi
