#!/bin/bash
# Собирает Packages/GigaKit/Frameworks/onnxruntime.xcframework из официального
# NuGet-пакета Microsoft.ML.OnnxRuntime (бинарник Microsoft для osx-arm64 с CoreML EP).
# Причина: репозиторий microsoft/onnxruntime-swift-package-manager больше недоступен
# (см. DECISIONS.md). Версия и sha256 зафиксированы.
set -euo pipefail

VERSION="1.32.0"
SHA256="a9150bc2992cbbb6722070da9910e1ffa989a8bfc67bdd5bb8e745ca755641db"
URL="https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime/${VERSION}/microsoft.ml.onnxruntime.${VERSION}.nupkg"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/Packages/GigaKit/Frameworks/onnxruntime.xcframework"
if [ -f "$OUT/macos-arm64/onnxruntime.framework/Versions/A/onnxruntime" ] && [ "${1:-}" != "--force" ]; then
  echo "onnxruntime.xcframework уже есть: $OUT"
  exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
echo "Скачиваю ONNX Runtime $VERSION…"
for i in 1 2 3 4 5 6 7 8; do
  curl -fsSL --retry 4 -C - -o "$WORK/ort.nupkg" "$URL" && break
  echo "Обрыв загрузки, повтор $i…"; sleep 3
done
echo "$SHA256  $WORK/ort.nupkg" | shasum -a 256 -c -
unzip -q "$WORK/ort.nupkg" 'runtimes/osx-arm64/native/libonnxruntime.dylib' 'build/native/include/*' -d "$WORK/x"

rm -rf "$OUT"
FW="$OUT/macos-arm64/onnxruntime.framework"
mkdir -p "$FW/Versions/A/Headers" "$FW/Versions/A/Modules" "$FW/Versions/A/Resources"
cp "$WORK/x/runtimes/osx-arm64/native/libonnxruntime.dylib" "$FW/Versions/A/onnxruntime"
chmod u+w "$FW/Versions/A/onnxruntime"
install_name_tool -id "@rpath/onnxruntime.framework/Versions/A/onnxruntime" "$FW/Versions/A/onnxruntime" 2>/dev/null
codesign --force --sign - "$FW/Versions/A/onnxruntime" >/dev/null 2>&1 || true
cp "$WORK/x/build/native/include/"*.h "$FW/Versions/A/Headers/"
cp "$WORK/x/build/native/include/"*.inc "$FW/Versions/A/Headers/" 2>/dev/null || true

cat > "$FW/Versions/A/Headers/onnxruntime_umbrella.h" <<'EOF'
#include "onnxruntime_c_api.h"
#include "cpu_provider_factory.h"
EOF
cat > "$FW/Versions/A/Modules/module.modulemap" <<'EOF'
framework module onnxruntime {
  umbrella header "onnxruntime_umbrella.h"
  export *
  link "c++"
}
EOF
cat > "$FW/Versions/A/Resources/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>onnxruntime</string>
  <key>CFBundleIdentifier</key><string>com.microsoft.onnxruntime</string>
  <key>CFBundleName</key><string>onnxruntime</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
EOF
ln -s A "$FW/Versions/Current"
ln -s Versions/Current/onnxruntime "$FW/onnxruntime"
ln -s Versions/Current/Headers "$FW/Headers"
ln -s Versions/Current/Modules "$FW/Modules"
ln -s Versions/Current/Resources "$FW/Resources"

cat > "$OUT/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>AvailableLibraries</key>
  <array><dict>
    <key>LibraryIdentifier</key><string>macos-arm64</string>
    <key>LibraryPath</key><string>onnxruntime.framework</string>
    <key>SupportedArchitectures</key><array><string>arm64</string></array>
    <key>SupportedPlatform</key><string>macos</string>
  </dict></array>
  <key>CFBundlePackageType</key><string>XFWK</string>
  <key>XCFrameworkFormatVersion</key><string>1.0</string>
</dict></plist>
EOF
echo "Готово: $OUT"
