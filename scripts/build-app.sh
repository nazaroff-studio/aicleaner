#!/bin/zsh
# Builds build/AICleaner.app (release, ad-hoc signed). Usage: scripts/build-app.sh
# Version from VERSION; build number = the git commit.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product AICleaner
swift build -c release --product aiclean
APP=build/AICleaner.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/AICleaner "$APP/Contents/MacOS/AICleaner"
cp .build/release/aiclean "$APP/Contents/Resources/aiclean"   # the same core as a CLI

# icon
ICONSET=build/AppIcon.iconset
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
swift scripts/make-icon.swift build/icon-1024.png
for s in 16 32 128 256 512; do
  sips -z $s $s build/icon-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) build/icon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# Russian and English: the system picks by the user's language (or the per-app one in System Settings)
mkdir -p "$APP/Contents/Resources/en.lproj" "$APP/Contents/Resources/ru.lproj"
cat > "$APP/Contents/Resources/en.lproj/InfoPlist.strings" <<'STRINGS'
"NSDownloadsFolderUsageDescription" = "AICleaner looks at which files in Downloads have not been used for a long time. Nothing is removed without your confirmation.";
"NSDesktopFolderUsageDescription" = "To scan a folder on the Desktop that you chose.";
"NSDocumentsFolderUsageDescription" = "To scan a folder in Documents that you chose.";
"NSRemovableVolumesUsageDescription" = "The archive is kept on the external disk you chose.";
STRINGS
cat > "$APP/Contents/Resources/ru.lproj/InfoPlist.strings" <<'STRINGS'
"NSDownloadsFolderUsageDescription" = "AICleaner смотрит, какие файлы в «Загрузках» давно не используются. Ничего не удаляется без вашего подтверждения.";
"NSDesktopFolderUsageDescription" = "Чтобы сканировать выбранную вами папку на рабочем столе.";
"NSDocumentsFolderUsageDescription" = "Чтобы сканировать выбранную вами папку в «Документах».";
"NSRemovableVolumesUsageDescription" = "Архив хранится на внешнем диске, который вы выбрали.";
STRINGS

VERSION=$(cat VERSION 2>/dev/null || echo 0.0.0)
BUILD=$(git rev-parse --short HEAD 2>/dev/null || echo dev)
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>AICleaner</string>
  <key>CFBundleDisplayName</key><string>AICleaner</string>
  <key>CFBundleIdentifier</key><string>studio.nazaroff.aicleaner</string>
  <key>CFBundleExecutable</key><string>AICleaner</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>ru</string></array>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD}</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSDownloadsFolderUsageDescription</key><string>AICleaner looks at which files in Downloads have not been used for a long time. Nothing is removed without your confirmation.</string>
  <key>NSDesktopFolderUsageDescription</key><string>To scan a folder on the Desktop that you chose.</string>
  <key>NSDocumentsFolderUsageDescription</key><string>To scan a folder in Documents that you chose.</string>
  <key>NSRemovableVolumesUsageDescription</key><string>The archive is kept on the external disk you chose.</string>
</dict></plist>
PLIST
codesign --force --deep --sign - "$APP"
echo "Built $APP"
