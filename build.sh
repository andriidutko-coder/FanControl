#!/bin/bash
# Створює FanControl.app поруч із main.swift
set -e
# Без термінала (оновлення з апки) пароль запитує вікно macOS
if [ ! -t 0 ]; then
  export SUDO_ASKPASS="$(mktemp)"
  cat > "$SUDO_ASKPASS" << 'ASK'
#!/bin/bash
osascript -e 'text returned of (display dialog "FanControl: пароль для встановлення оновлення" default answer "" with hidden answer)'
ASK
  chmod 700 "$SUDO_ASKPASS"
  sudo() { command sudo -A "$@"; }
  # пароль перевіряємо до того, як щось змінювати
  NEED_AUTH=1
fi
cd "$(dirname "$0")"
APP=FanControl.app
rm -rf "$APP"
if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Немає інструментів Apple. Виконайте: xcode-select --install"; exit 1
fi
echo "Компіляція, зачекайте..."
if ! xcrun swiftc -O main.swift -o FanControl.bin > build-log.txt 2>&1; then
  echo "ПОМИЛКА КОМПІЛЯЦІЇ. Апку не створено. Надішліть цей текст:"
  grep -A3 "error:" build-log.txt | head -40
  exit 1
fi
mkdir -p "$APP/Contents/MacOS"
mv FanControl.bin "$APP/Contents/MacOS/FanControl"
cat > "$APP/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>FanControl</string>
<key>CFBundleIdentifier</key><string>local.fancontrol</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleName</key><string>FanControl</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>12.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
mkdir -p AppIcon.iconset "$APP/Contents/Resources"
"$APP/Contents/MacOS/FanControl" --icon AppIcon.iconset
iconutil -c icns AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
plutil -lint "$APP/Contents/Info.plist"
xattr -cr "$APP"
codesign --force -s - "$APP"
codesign --verify --strict "$APP"

echo "Встановлення (пароль потрібен один раз)..."
HELPER=/Library/PrivilegedHelperTools/local.fancontrol.helper
PLIST=/Library/LaunchDaemons/local.fancontrol.helper.plist
[ -n "$NEED_AUTH" ] && sudo -v
pkill -x FanControl || true
sudo launchctl bootout system "$PLIST" 2>/dev/null || true
sudo mkdir -p /Library/PrivilegedHelperTools "/Library/Application Support/FanControl"
sudo chown "$(id -un)" "/Library/Application Support/FanControl"
sudo cp "$APP/Contents/MacOS/FanControl" "$HELPER"
sudo chown root:wheel "$HELPER"; sudo chmod 755 "$HELPER"
sudo tee "$PLIST" >/dev/null << DAEMON
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>Label</key><string>local.fancontrol.helper</string>
<key>ProgramArguments</key><array><string>$HELPER</string><string>--daemon</string></array>
<key>RunAtLoad</key><true/><key>KeepAlive</key><true/>
</dict></plist>
DAEMON
sudo chmod 644 "$PLIST"
sleep 1
sudo launchctl bootstrap system "$PLIST"
sudo rm -rf /Applications/FanControl.app
sudo cp -R "$APP" /Applications/
rm -rf "$APP" AppIcon.iconset
echo "Готово: FanControl у Програмах"
open /Applications/FanControl.app
