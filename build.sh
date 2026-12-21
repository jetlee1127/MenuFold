#!/bin/bash
# bash build.sh        編譯成 build/收合列.app
# bash build.sh icon   重新產生圖示，再編譯
set -euo pipefail
cd "$(dirname "$0")"
VERSION="1.7"
BUILD="8"
OUT="build/收合列.app"
APP="$(mktemp -d)/收合列.app"   # 在暫存位置編譯：桌面等資料夾會加上標記，讓簽署失敗

if [[ "${1:-}" == "icon" || ! -f Icon/AppIcon.icns ]]; then
  SET="$(mktemp -d)/AppIcon.iconset"
  mkdir "$SET"
  swift - "$SET" < Icon/make_icon.swift.txt
  iconutil -c icns "$SET" -o Icon/AppIcon.icns
  cp "$SET/icon_512x512.png" Icon/預覽.png
fi

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp -X Icon/AppIcon.icns "$APP/Contents/Resources/"
swiftc -O -swift-version 5 -target "$(uname -m)-apple-macosx14.0" Sources/*.swift -o "$APP/Contents/MacOS/MenuFold"
cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.menufold</string>
<key>CFBundleName</key><string>收合列</string>
<key>CFBundleExecutable</key><string>MenuFold</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$BUILD</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>CFBundleURLTypes</key><array><dict>
<key>CFBundleURLName</key><string>local.menufold</string>
<key>CFBundleURLSchemes</key><array><string>menufold</string></array>
</dict></array>
</dict></plist>
P
codesign --force --options runtime --sign - "$APP"   # runtime：強化保護，擋下外來程式碼混入
codesign --verify --strict "$APP"

mkdir -p build
rm -rf "$OUT"
ditto "$APP" "$OUT"
ditto -c -k --keepParent --norsrc --noextattr "$APP" "build/MenuFold-$VERSION.zip"
echo "完成：$OUT、build/MenuFold-$VERSION.zip（$VERSION）"
