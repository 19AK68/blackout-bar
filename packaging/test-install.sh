#!/bin/bash
# Перевіряє встановлювач на чистій машині GitHub Actions. Не запускай на своєму Mac: видаляє SwiftBar і його налаштування.
set -euo pipefail
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "Лише для GitHub Actions" >&2; exit 1; }
cd "$(dirname "$0")/.."
export BLACKOUT_BAR_SOURCE="file://$PWD/svitlo.1m.sh"

check() { echo "  перевірка: $*"; "$@" || { echo "НЕ ПРОЙШЛО: $*" >&2; exit 1; }; }
wait_for() { for _ in $(seq 30); do if "$@" >/dev/null 2>&1; then return; fi; sleep 1; done; return 1; }
reset() {
  pkill -x SwiftBar || true; pkill osascript || true; sleep 1
  defaults delete com.ameba.SwiftBar 2>/dev/null || true
  rm -rf /Applications/SwiftBar.app ~/SwiftBar ~/plugins ~/.blackout-bar ~/Library/LaunchAgents/io.github.19ak68.*
}
shows_group() { "$1" | grep 'Група: 1.1'; }
head_is() { [ "$(head -n 1 "$1")" = "$2" ]; }

echo "== З нуля, через curl | bash"
reset
mkdir ~/SwiftBar; printf 'region=kyiv\ngroup=1.1\n' > ~/SwiftBar/svitlo.conf
cat install.sh | bash
check wait_for pgrep -x SwiftBar
check spctl --assess --type execute /Applications/SwiftBar.app
check [ "$(defaults read com.ameba.SwiftBar PluginDirectory)" = "$HOME/SwiftBar" ]
check head_is ~/SwiftBar/svitlo.1m.sh '#!/usr/bin/python3'
check plutil -lint ~/Library/LaunchAgents/io.github.19ak68.blackout-bar.plist
check [ "$(plutil -extract ProgramArguments.2 raw ~/Library/LaunchAgents/io.github.19ak68.blackout-bar.plist)" = /Applications/SwiftBar.app ]
check shows_group ~/SwiftBar/svitlo.1m.sh
~/SwiftBar/svitlo.1m.sh | cut -c1-120

echo "== Повторний запуск зберігає групу"
cat install.sh | bash
check grep -q '^group=1.1' ~/SwiftBar/svitlo.conf

echo "== Без інструментів Apple, своя папка плагінів"
reset
mkdir ~/plugins; printf 'region=kyiv\ngroup=1.1\n' > ~/plugins/svitlo.conf
defaults write com.ameba.SwiftBar PluginDirectory "$HOME/plugins"
BLACKOUT_BAR_PYTHON=bundled bash install.sh
check [ "$(defaults read com.ameba.SwiftBar PluginDirectory)" = "$HOME/plugins" ]
check [ ! -e ~/SwiftBar ]
check head_is ~/plugins/svitlo.1m.sh "#!$HOME/.blackout-bar/python/bin/python3"
check shows_group ~/plugins/svitlo.1m.sh

echo "== Пакет .pkg, група ще не вибрана"
reset
packaging/build-pkg.sh BlackoutBar.pkg
sudo installer -pkg BlackoutBar.pkg -target / || { sudo tail -40 /var/log/install.log; exit 1; }
check wait_for pgrep -x SwiftBar
check [ "$(stat -f %Su ~/SwiftBar/svitlo.1m.sh)" = "$(id -un)" ]
check wait_for pgrep -f 'osascript.*Вибери регіон'
pkgutil --expand BlackoutBar.pkg /tmp/expanded
check grep -q 'hostArchitectures="arm64,x86_64"' /tmp/expanded/Distribution
check [ -s /tmp/expanded/Resources/welcome.html ]
reset
