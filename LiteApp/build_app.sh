#!/bin/bash
# Собирает LiteApp/build/Qaztribber Native.app без Xcode (только Command Line Tools) и подписывает ad-hoc.
# Модель приложение берёт из ~/Library/Application Support/Qaztribber-Mac-ML2/models/multilingual_v2_rnnt
# (tools/export_model.py + tools/install_model.sh; веса берутся из папки QazTriber, без скачивания).
set -euo pipefail
VERSION="$(cat "$(dirname "$0")/VERSION")"

HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE"
swift build -c release --product QaztribberLite

APP="$HERE/build/Qaztribber Native.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
cp .build/release/QaztribberLite "$APP/Contents/MacOS/Qaztribber"
# Иконка: иконка QazTriber, перекрашенная в жёлтый (исходник Resources/AppIcon-1024.png).
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp -R ../Packages/GigaKit/Frameworks/onnxruntime.xcframework/macos-arm64/onnxruntime.framework "$APP/Contents/Frameworks/"
rm -rf "$APP/Contents/Frameworks/onnxruntime.framework/Headers" "$APP/Contents/Frameworks/onnxruntime.framework/Versions/A/Headers" \
       "$APP/Contents/Frameworks/onnxruntime.framework/Modules" "$APP/Contents/Frameworks/onnxruntime.framework/Versions/A/Modules"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Qaztribber Native</string>
  <key>CFBundleDisplayName</key><string>Qaztribber Native</string>
  <key>CFBundleIdentifier</key><string>kz.aidilab.qaztribber.native</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleExecutable</key><string>Qaztribber</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Микрофон нужен, чтобы записать речь и расшифровать её локально.</string>
  <key>NSAudioCaptureUsageDescription</key><string>Доступ к системному звуку нужен, чтобы записать созвон или видео и расшифровать речь локально.</string>
  <key>NSHumanReadableCopyright</key><string>© ТОО Aidi-Lab</string>
  <key>CFBundleDevelopmentRegion</key><string>ru</string>
  <key>CFBundleDocumentTypes</key>
  <array><dict>
    <key>CFBundleTypeName</key><string>Аудио и видео</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSHandlerRank</key><string>Alternate</string>
    <key>LSItemContentTypes</key><array><string>public.audio</string><string>public.movie</string></array>
  </dict></array>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP/Contents/Frameworks/onnxruntime.framework"
codesign --force --sign - --entitlements /dev/stdin "$APP" <<ENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.device.audio-input</key><true/></dict></plist>
ENT
echo "Готово: $APP"
