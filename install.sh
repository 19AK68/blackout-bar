#!/bin/bash
# Встановлює таймер світла: SwiftBar, сам скрипт і, якщо треба, Python. Пароль і Homebrew не потрібні.
# Повторний запуск оновлює таймер, регіон і група зберігаються.
#   curl -fsSL https://raw.githubusercontent.com/19AK68/blackout-bar/main/install.sh | bash
set -euo pipefail

SOURCE="${BLACKOUT_BAR_SOURCE:-https://raw.githubusercontent.com/19AK68/blackout-bar/main/svitlo.1m.sh}"
SWIFTBAR_URL="https://github.com/swiftbar/SwiftBar/releases/download/v2.1.1/SwiftBar.v2.1.1.b597.zip"
SWIFTBAR_SHA="fcdec490782d6587046304044951c63de49ac422fc63892a6fab2dd7bc70c0cd"
PY_URL="https://github.com/astral-sh/python-build-standalone/releases/download/20261215/cpython-3.13.18%2B20261215"
PY_SHA_ARM="d48c41b0e03bb060c3a87e18b00e4b1947671fb0286fa6c9066e1637f40c82c8"
PY_SHA_INTEL="f42a1c210e73a27dcbecb5bafc0ef6733b5d9f2606c73fc714ecef3e3428cfc0"
PY_DIR="$HOME/.blackout-bar"
AGENT="$HOME/Library/LaunchAgents/io.github.19ak68.blackout-bar.plist"

say() { printf '%s\n' "$*"; }
die() { printf 'Помилка: %s\n' "$*" >&2; exit 1; }

# download адреса файл sha256
download() {
  curl -fsSL --retry 3 "$1" -o "$2" </dev/null || die "не вдалося завантажити $1"
  [ "$(shasum -a 256 "$2" | cut -d' ' -f1)" = "$3" ] || die "завантажений файл пошкоджений: $1"
}

find_swiftbar() {
  local app
  for app in /Applications/SwiftBar.app "$HOME/Applications/SwiftBar.app"; do
    if [ -d "$app" ]; then printf '%s' "$app"; return; fi
  done
}

install_swiftbar() {
  local apps=/Applications
  [ -w "$apps" ] || { apps="$HOME/Applications"; mkdir -p "$apps"; }
  say "Завантажую SwiftBar…"
  download "$SWIFTBAR_URL" "$TMP/swiftbar.zip" "$SWIFTBAR_SHA"
  ditto -x -k "$TMP/swiftbar.zip" "$TMP/swiftbar"
  codesign --verify --deep "$TMP/swiftbar/SwiftBar.app" || die "підпис SwiftBar не пройшов перевірку"
  mv "$TMP/swiftbar/SwiftBar.app" "$apps/"
  SWIFTBAR="$apps/SwiftBar.app"

  # Щоб таймер з'являвся і після перезавантаження.
  mkdir -p "$(dirname "$AGENT")"
  rm -f "$AGENT"
  plutil -create xml1 "$AGENT"
  plutil -insert Label -string io.github.19ak68.blackout-bar "$AGENT"
  plutil -insert ProgramArguments -json '["/usr/bin/open", "-g"]' "$AGENT"
  plutil -insert ProgramArguments.2 -string "$SWIFTBAR" "$AGENT"
  plutil -insert RunAtLoad -bool true "$AGENT"
}

# Без інструментів Apple /usr/bin/python3 лише пропонує їх встановити (понад гігабайт),
# тож спершу питаємо xcode-select, а якщо їх нема, ставимо невеликий окремий Python.
choose_python() {
  PYTHON=/usr/bin/python3
  if [ "${BLACKOUT_BAR_PYTHON:-}" != bundled ] && xcode-select -p >/dev/null 2>&1 \
    && "$PYTHON" -c 'import zoneinfo' >/dev/null 2>&1 </dev/null; then
    return
  fi
  PYTHON="$PY_DIR/python/bin/python3"
  if "$PYTHON" -c 'import zoneinfo' >/dev/null 2>&1 </dev/null; then return; fi
  case "$HOME" in *[[:space:]]*) die "у шляху до домашньої папки є пробіл, тому Python не встановити. Виконай xcode-select --install і спробуй ще раз";; esac
  say "Завантажую Python…"
  local arch=x86_64 sha="$PY_SHA_INTEL"
  if [ "$(sysctl -n hw.optional.arm64 2>/dev/null || true)" = 1 ]; then arch=aarch64 sha="$PY_SHA_ARM"; fi
  download "$PY_URL-$arch-apple-darwin-install_only_stripped.tar.gz" "$TMP/python.tar.gz" "$sha"
  mkdir -p "$PY_DIR"
  rm -rf "$PY_DIR/python"
  tar -xzf "$TMP/python.tar.gz" -C "$PY_DIR"
  "$PYTHON" -c 'import zoneinfo; zoneinfo.ZoneInfo("Europe/Kyiv")' </dev/null || die "Python не запускається"
}

install_plugin() {
  PLUGIN="$PLUGINS/svitlo.1m.sh"
  mkdir -p "$PLUGINS"
  if [ -L "$PLUGIN" ] || [ -e "$PLUGINS/.git" ]; then
    [ -e "$PLUGIN" ] || die "$PLUGINS керує git, але svitlo.1m.sh там нема"
    say "Таймер у $PLUGINS керується через git або посилання, тому його не змінюю."
    return
  fi
  say "Завантажую таймер…"
  curl -fsSL --retry 3 "$SOURCE" -o "$TMP/svitlo" </dev/null || die "не вдалося завантажити таймер"
  [ "$(head -n 1 "$TMP/svitlo")" = '#!/usr/bin/python3' ] || die "замість таймера завантажилося щось інше"
  sed "1s|.*|#!$PYTHON|" "$TMP/svitlo" >"$TMP/svitlo.new"
  chmod 755 "$TMP/svitlo.new"
  mv -f "$TMP/svitlo.new" "$PLUGIN"
}

main() {
  [ "$(uname)" = Darwin ] || die "це встановлювач для Mac"
  [ "$(id -u)" != 0 ] || die "запусти без sudo"
  [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 12 ] || die "потрібна macOS 12 або новіша"
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT

  SWIFTBAR="$(find_swiftbar)"
  [ -n "$SWIFTBAR" ] || install_swiftbar
  choose_python

  # Папку плагінів, яку людина вже вибрала, не змінюємо.
  PLUGINS="$(defaults read com.ameba.SwiftBar PluginDirectory 2>/dev/null || true)"
  PLUGINS="${PLUGINS/#\~/$HOME}"
  local new_dir=
  if [ -z "$PLUGINS" ]; then PLUGINS="$HOME/SwiftBar" new_dir=1; fi
  install_plugin
  if [ -n "$new_dir" ]; then
    # Запущений без папки SwiftBar чекає на її вибір, тож перезапускаємо його.
    if pkill -x SwiftBar; then sleep 1; fi
    defaults write com.ameba.SwiftBar PluginDirectory "$PLUGINS"
  fi

  if pgrep -x SwiftBar >/dev/null; then
    open -g 'swiftbar://refreshallplugins'
  else
    open "$SWIFTBAR"
  fi

  if grep -q '^group=.' "$PLUGINS/svitlo.conf" 2>/dev/null; then
    say "Готово. Таймер у рядку меню вгорі праворуч."
  else
    # shellcheck disable=SC2016
    nohup bash -c '"$1" group; open -g "swiftbar://refreshallplugins"' _ "$PLUGIN" >/dev/null 2>&1 </dev/null &
    say "Готово. Вибери регіон і групу у вікні, що відкриється, і таймер з'явиться в рядку меню."
  fi
}

main "$@"
