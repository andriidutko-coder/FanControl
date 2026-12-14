#!/bin/bash
# Створює production або ізольовану тестову збірку FanControl.
set -euo pipefail
cd "$(dirname "$0")"
TEST_BUILD=0
if [ "${1:-}" = "--test-package" ]; then TEST_BUILD=1; fi
if [ "$TEST_BUILD" -eq 1 ]; then
  APP="FanControl-Test.app"
  APP_DISPLAY_NAME="FanControl Test"
  BUNDLE_ID="local.fancontrol.test"
  SUPPORT_DIR="/Library/Application Support/FanControl-Test"
  HELPER="/Library/PrivilegedHelperTools/local.fancontrol.test.helper"
  DAEMON_PLIST="/Library/LaunchDaemons/local.fancontrol.test.helper.plist"
  HELPER_LABEL="local.fancontrol.test.helper"
  APP_DST="/Applications/FanControl-Test.app"
else
  APP="FanControl.app"
  APP_DISPLAY_NAME="FanControl"
  BUNDLE_ID="local.fancontrol"
  SUPPORT_DIR="/Library/Application Support/FanControl"
  HELPER="/Library/PrivilegedHelperTools/local.fancontrol.helper"
  DAEMON_PLIST="/Library/LaunchDaemons/local.fancontrol.helper.plist"
  HELPER_LABEL="local.fancontrol.helper"
  APP_DST="/Applications/FanControl.app"
fi
SOURCE_VERSION="$(awk -F'"' '/^let sourceVersion = / { print $2; exit }' main.swift)"
if [ -f version.txt ]; then
  VERSION="$(tr -d '[:space:]' < version.txt)"
else
  # Compatibility path for the original 1.1 updater, which downloads only main.swift and build.sh.
  VERSION="$SOURCE_VERSION"
fi
if ! [[ "$VERSION" =~ ^[0-9]+([.][0-9]+){1,3}$ ]] || [ "$VERSION" != "$SOURCE_VERSION" ]; then
  echo "Версії у main.swift та version.txt не збігаються або некоректні: $VERSION / $SOURCE_VERSION"; exit 1
fi
rm -rf "$APP"
if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Немає інструментів Apple. Виконайте: xcode-select --install"; exit 1
fi
echo "Компіляція, зачекайте..."
if [ "$TEST_BUILD" -eq 1 ]; then
  COMPILE_FLAG="-D FANCONTROL_TESTING"
else
  COMPILE_FLAG=""
fi
if ! xcrun swiftc -O $COMPILE_FLAG FanControlCore.swift Diagnostics.swift main.swift -o FanControl.bin > build-log.txt 2>&1; then
  echo "ПОМИЛКА КОМПІЛЯЦІЇ. Апку не створено. Надішліть цей текст:"
  grep -A3 "error:" build-log.txt | head -40
  exit 1
fi
mkdir -p "$APP/Contents/MacOS"
mv FanControl.bin "$APP/Contents/MacOS/FanControl"
cat > "$APP/Contents/Info.plist" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>FanControl</string>
<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleName</key><string>$APP_DISPLAY_NAME</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$VERSION</string>
<key>LSMinimumSystemVersion</key><string>12.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
mkdir -p AppIcon.iconset "$APP/Contents/Resources"
cat > "$APP/Contents/Resources/privileged-install.sh" << 'INSTALLER'
#!/bin/bash
set -Eeuo pipefail
ARCHIVE="$1"
EXPECTED_DIGEST="$2"
VERSION="$3"
BASE="__SUPPORT_DIR__"
APP_DST="__APP_DST__"
HELPER="__HELPER_PATH__"
DAEMON_PLIST="__DAEMON_PLIST__"
HELPER_LABEL="__HELPER_LABEL__"
APP_BUNDLE_NAME="__APP_BUNDLE_NAME__"
APP_DISPLAY_NAME="__APP_DISPLAY_NAME__"
EXPECTED_BUNDLE_ID="__BUNDLE_ID__"
if [ "$HELPER_LABEL" = "local.fancontrol.test.helper" ] \
   && launchctl print system/local.fancontrol.helper >/dev/null 2>&1; then
  echo "Спочатку зупиніть production helper. Тестовий helper не можна запускати паралельно." >&2
  exit 1
fi
mkdir -p "$BASE/Backups"
STAGE="$(mktemp -d "$BASE/.update.XXXXXX")"
chmod 700 "$STAGE"
BACKUP="$BASE/Backups/$(date +%Y%m%d-%H%M%S)-$VERSION"
mkdir -p "$BACKUP"
HAD_APP=0
HAD_HELPER=0
NEW_APP=0
NEW_HELPER=0
rollback() {
  local result=$?
  trap - ERR
  if [ "$result" -ne 0 ]; then
    echo "Помилка встановлення. Повертаю попередню версію..." >&2
    launchctl bootout system "$DAEMON_PLIST" >/dev/null 2>&1 || true
    if [ "$NEW_APP" -eq 1 ]; then rm -rf "$APP_DST"; fi
    if [ "$HAD_APP" -eq 1 ] && [ -d "$BACKUP/$APP_BUNDLE_NAME" ]; then
      mv "$BACKUP/$APP_BUNDLE_NAME" "$APP_DST"
    fi
    if [ "$NEW_HELPER" -eq 1 ]; then rm -f "$HELPER"; fi
    if [ "$HAD_HELPER" -eq 1 ] && [ -f "$BACKUP/$(basename "$HELPER")" ]; then
      cp "$BACKUP/$(basename "$HELPER")" "$HELPER"
      chown root:wheel "$HELPER"; chmod 755 "$HELPER"
    fi
    if [ -f "$DAEMON_PLIST" ]; then
      launchctl bootstrap system "$DAEMON_PLIST" >/dev/null 2>&1 || true
    fi
  fi
  rm -rf "$STAGE"
  exit "$result"
}
trap rollback ERR
cp "$ARCHIVE" "$STAGE/update.zip"
chown root:wheel "$STAGE/update.zip"
chmod 600 "$STAGE/update.zip"
ACTUAL_DIGEST="$(shasum -a 256 "$STAGE/update.zip" | awk '{print $1}')"
if [ "$ACTUAL_DIGEST" != "$EXPECTED_DIGEST" ]; then
  echo "SHA-256 не збігається" >&2; false
fi
ditto -x -k "$STAGE/update.zip" "$STAGE"
SOURCE_APP="$STAGE/$APP_BUNDLE_NAME"
if [ ! -x "$SOURCE_APP/Contents/MacOS/FanControl" ]; then
  echo "У ZIP немає виконуваного файла FanControl" >&2; false
fi
ACTUAL_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$SOURCE_APP/Contents/Info.plist")"
if [ "$ACTUAL_BUNDLE_ID" != "$EXPECTED_BUNDLE_ID" ]; then
  echo "Bundle ID пакета не відповідає цільовому інсталятору" >&2; false
fi
plutil -lint "$SOURCE_APP/Contents/Info.plist"
codesign --verify --deep --strict "$SOURCE_APP"
BUNDLE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$SOURCE_APP/Contents/Info.plist")"
if [ "$BUNDLE_VERSION" != "$VERSION" ]; then
  echo "Версія програми не збігається з релізом" >&2; false
fi
if [ -d "$APP_DST" ]; then
  mv "$APP_DST" "$BACKUP/$APP_BUNDLE_NAME"
  HAD_APP=1
fi
if [ -f "$HELPER" ]; then
  cp "$HELPER" "$BACKUP/$(basename "$HELPER")"
  HAD_HELPER=1
fi
launchctl bootout system "$DAEMON_PLIST" >/dev/null 2>&1 || true
mv "$SOURCE_APP" "$APP_DST"
NEW_APP=1
install -o root -g wheel -m 755 "$APP_DST/Contents/MacOS/FanControl" "$HELPER.new"
mv -f "$HELPER.new" "$HELPER"
NEW_HELPER=1
cat > "$DAEMON_PLIST" << DAEMON
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>Label</key><string>$HELPER_LABEL</string>
<key>ProgramArguments</key><array><string>$HELPER</string><string>--daemon</string></array>
<key>RunAtLoad</key><true/><key>KeepAlive</key><true/><key>ThrottleInterval</key><integer>10</integer>
<key>StandardOutPath</key><string>/Library/Logs/FanControl-Helper.log</string>
<key>StandardErrorPath</key><string>/Library/Logs/FanControl-Helper.log</string>
</dict></plist>
DAEMON
chown root:wheel "$DAEMON_PLIST"; chmod 644 "$DAEMON_PLIST"
launchctl bootstrap system "$DAEMON_PLIST"
sleep 1
launchctl print "system/$HELPER_LABEL" >/dev/null
trap - ERR
rm -rf "$STAGE"
echo "$APP_DISPLAY_NAME $VERSION встановлено успішно."
INSTALLER
sed -i '' \
  -e "s|__SUPPORT_DIR__|$SUPPORT_DIR|g" \
  -e "s|__APP_DST__|$APP_DST|g" \
  -e "s|__HELPER_PATH__|$HELPER|g" \
  -e "s|__DAEMON_PLIST__|$DAEMON_PLIST|g" \
  -e "s|__HELPER_LABEL__|$HELPER_LABEL|g" \
  -e "s|__APP_BUNDLE_NAME__|$APP|g" \
  -e "s|__APP_DISPLAY_NAME__|$APP_DISPLAY_NAME|g" \
  -e "s|__BUNDLE_ID__|$BUNDLE_ID|g" \
  "$APP/Contents/Resources/privileged-install.sh"
chmod 755 "$APP/Contents/Resources/privileged-install.sh"

# First-run installer for the isolated test helper. It installs only the helper
# and LaunchDaemon; it never replaces the app bundle or touches production paths.
cat > "$APP/Contents/Resources/install-helper.sh" << 'HELPER_INSTALLER'
#!/bin/bash
set -Eeuo pipefail
SOURCE="$1"
SUPPORT_DIR="$2"
HELPER="$3"
PLIST="$4"
LABEL="$5"
OWNER_UID="$6"
OWNER_GID="$7"
TEST_BUILD="$8"
PRODUCTION_PLIST="/Library/LaunchDaemons/local.fancontrol.helper.plist"
PRODUCTION_WAS_LOADED=0

[[ -x "$SOURCE" ]] || { echo "Не знайдено виконуваний файл тестової програми." >&2; exit 1; }
[[ "$OWNER_UID" =~ ^[0-9]+$ && "$OWNER_GID" =~ ^[0-9]+$ ]] || { echo "Некоректний власник каталогу команд." >&2; exit 1; }
if [[ "$TEST_BUILD" == "1" ]] && /bin/launchctl print system/local.fancontrol.helper >/dev/null 2>&1; then
  [[ -f "$PRODUCTION_PLIST" ]] || { echo "Production Helper активний, але його LaunchDaemon plist не знайдено. Зупини тестування й перевір стабільну інсталяцію." >&2; exit 1; }
  PRODUCTION_WAS_LOADED=1
fi

HELPER_DIR="$(dirname "$HELPER")"
PLIST_DIR="$(dirname "$PLIST")"
SUPPORT_PARENT="$(dirname "$SUPPORT_DIR")"
BACKUP="$(/usr/bin/mktemp -d)"
HAD_HELPER=0
HAD_PLIST=0
[[ -f "$HELPER" ]] && { /bin/cp -p "$HELPER" "$BACKUP/helper"; HAD_HELPER=1; }
[[ -f "$PLIST" ]] && { /bin/cp -p "$PLIST" "$BACKUP/daemon.plist"; HAD_PLIST=1; }

rollback() {
  local result=$?
  trap - ERR
  if [[ "$result" -ne 0 ]]; then
    /bin/launchctl bootout system "$PLIST" >/dev/null 2>&1 || true
    /bin/rm -f "$HELPER" "$PLIST" "$HELPER.new"
    if [[ "$HAD_HELPER" -eq 1 ]]; then /bin/cp -p "$BACKUP/helper" "$HELPER"; fi
    if [[ "$HAD_PLIST" -eq 1 && "$HAD_HELPER" -eq 1 ]]; then
      /bin/cp -p "$BACKUP/daemon.plist" "$PLIST"
      /bin/launchctl bootstrap system "$PLIST" >/dev/null 2>&1 || true
    fi
    if [[ "$PRODUCTION_WAS_LOADED" -eq 1 ]]; then
      /bin/launchctl bootstrap system "$PRODUCTION_PLIST" >/dev/null 2>&1 || true
    fi
  fi
  /bin/rm -rf "$BACKUP"
  exit "$result"
}
trap rollback ERR

# Pause the production daemon only after rollback protection is active.
if [[ "$PRODUCTION_WAS_LOADED" -eq 1 ]]; then
  /bin/launchctl bootout system "$PRODUCTION_PLIST"
  if /bin/launchctl print system/local.fancontrol.helper >/dev/null 2>&1; then
    echo "Не вдалося безпечно зупинити production Helper." >&2
    false
  fi
fi

/bin/mkdir -p "$HELPER_DIR" "$PLIST_DIR" "$SUPPORT_DIR"
/usr/sbin/chown "$OWNER_UID:$OWNER_GID" "$SUPPORT_DIR"
/bin/chmod 755 "$SUPPORT_DIR"
/bin/launchctl bootout system "$PLIST" >/dev/null 2>&1 || true
/usr/bin/install -o root -g wheel -m 755 "$SOURCE" "$HELPER.new"
/bin/mv -f "$HELPER.new" "$HELPER"

/bin/cat > "$PLIST" << DAEMON
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$LABEL</string>
<key>ProgramArguments</key><array><string>$HELPER</string><string>--daemon</string></array>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><true/>
<key>ThrottleInterval</key><integer>10</integer>
<key>StandardOutPath</key><string>/Library/Logs/FanControl-Test-Helper.log</string>
<key>StandardErrorPath</key><string>/Library/Logs/FanControl-Test-Helper.log</string>
</dict></plist>
DAEMON
/usr/sbin/chown root:wheel "$HELPER" "$PLIST"
/bin/chmod 755 "$HELPER"
/bin/chmod 644 "$PLIST"
/usr/bin/plutil -lint "$PLIST" >/dev/null
/usr/bin/touch /Library/Logs/FanControl-Test-Helper.log
/usr/sbin/chown root:wheel /Library/Logs/FanControl-Test-Helper.log
/bin/chmod 644 /Library/Logs/FanControl-Test-Helper.log
/bin/rm -f "$SUPPORT_DIR/command.json"
/bin/launchctl bootstrap system "$PLIST"
/bin/sleep 1
/bin/launchctl print "system/$LABEL" >/dev/null
trap - ERR
/bin/rm -rf "$BACKUP"
echo "Тестовий Helper встановлено й запущено."
HELPER_INSTALLER
chmod 755 "$APP/Contents/Resources/install-helper.sh"
"$APP/Contents/MacOS/FanControl" --icon AppIcon.iconset
iconutil -c icns AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
plutil -lint "$APP/Contents/Info.plist"
xattr -cr "$APP"
codesign --force -s - "$APP"
codesign --verify --strict "$APP"

if [ "$TEST_BUILD" -eq 1 ] || [ "${1:-}" = "--package" ]; then
  if [ "$TEST_BUILD" -eq 1 ]; then ZIP="FanControl-macOS-Intel-Test.zip"; else ZIP="FanControl-macOS-Intel.zip"; fi
  rm -f "$ZIP"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
  echo "Пакет створено: $ZIP"
  exit 0
fi

# Без термінала пароль запитує захищене системне вікно macOS.
if [ ! -t 0 ]; then
  export SUDO_ASKPASS="$(mktemp)"
  cat > "$SUDO_ASKPASS" << 'ASK'
#!/bin/bash
osascript -e 'text returned of (display dialog "FanControl: пароль адміністратора для встановлення" default answer "" with hidden answer)'
ASK
  chmod 700 "$SUDO_ASKPASS"
  sudo() { command sudo -A "$@"; }
  NEED_AUTH=1
fi

echo "Встановлення (потрібне підтвердження адміністратора)..."
PLIST="$DAEMON_PLIST"
if [ -n "${NEED_AUTH:-}" ]; then sudo -v; fi
if [ "$TEST_BUILD" -eq 0 ]; then pkill -x FanControl || true; fi
sudo launchctl bootout system "$PLIST" 2>/dev/null || true
sudo mkdir -p /Library/PrivilegedHelperTools "$SUPPORT_DIR"
sudo chown "$(id -un)" "$SUPPORT_DIR"
sudo cp "$APP/Contents/MacOS/FanControl" "$HELPER"
sudo chown root:wheel "$HELPER"; sudo chmod 755 "$HELPER"
sudo tee "$PLIST" >/dev/null << DAEMON
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>Label</key><string>$HELPER_LABEL</string>
<key>ProgramArguments</key><array><string>$HELPER</string><string>--daemon</string></array>
<key>RunAtLoad</key><true/><key>KeepAlive</key><true/><key>ThrottleInterval</key><integer>10</integer>
</dict></plist>
DAEMON
sudo chmod 644 "$PLIST"
sudo touch /Library/Logs/FanControl-Helper.log
sudo chown root:wheel /Library/Logs/FanControl-Helper.log
sudo chmod 644 /Library/Logs/FanControl-Helper.log
sleep 1
sudo launchctl bootstrap system "$PLIST"
sudo rm -rf "$APP_DST"
sudo cp -R "$APP" "$APP_DST"
rm -rf "$APP" AppIcon.iconset
echo "Готово: $APP_DISPLAY_NAME у Програмах"
open "$APP_DST"
