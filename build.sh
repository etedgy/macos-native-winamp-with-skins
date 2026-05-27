#!/bin/bash
set -e
cd "$(dirname "$0")"

APP="Winamp"
BUNDLE="$APP.app"
ID="com.yan.winamp"

echo "==> Cleaning"
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS"
mkdir -p "$BUNDLE/Contents/Resources"

echo "==> Compiling (universal: arm64 + x86_64)"
FW="-framework Cocoa -framework WebKit -framework UniformTypeIdentifiers"
swiftc -swift-version 5 -O -target arm64-apple-macosx12.0  Sources/*.swift $FW -o /tmp/wa_arm64
swiftc -swift-version 5 -O -target x86_64-apple-macosx12.0 Sources/*.swift $FW -o /tmp/wa_x86_64
lipo -create /tmp/wa_arm64 /tmp/wa_x86_64 -o "$BUNDLE/Contents/MacOS/$APP"
rm -f /tmp/wa_arm64 /tmp/wa_x86_64

if [ ! -f Resources/Winamp.icns ]; then
  echo "==> Generating app icon"
  swift makeicon.swift && iconutil -c icns Winamp.iconset -o Resources/Winamp.icns && rm -rf Winamp.iconset
fi

echo "==> Copying web assets + skins + icon"
cp -R Resources/web   "$BUNDLE/Contents/Resources/web"
cp -R Resources/skins "$BUNDLE/Contents/Resources/skins"
cp Resources/Winamp.icns "$BUNDLE/Contents/Resources/Winamp.icns"

echo "==> Bundling librespot (Spotify playback engine), if available"
LIBRESPOT="$(command -v librespot || true)"
if [ -n "$LIBRESPOT" ]; then
  cp "$LIBRESPOT" "$BUNDLE/Contents/MacOS/librespot"
  chmod +x "$BUNDLE/Contents/MacOS/librespot"
  # Sign the nested helper before the outer bundle so --strict verify passes.
  codesign --force --sign - "$BUNDLE/Contents/MacOS/librespot"
  echo "    bundled $LIBRESPOT"
else
  echo "    librespot not found on PATH — app will fall back to a system install at runtime"
fi

echo "==> Writing Info.plist"
cat > "$BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$APP</string>
  <key>CFBundleDisplayName</key><string>Winamp</string>
  <key>CFBundleIdentifier</key><string>$ID</string>
  <key>CFBundleExecutable</key><string>$APP</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleIconFile</key><string>Winamp</string>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>Audio File</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.audio</string>
        <string>public.mp3</string>
        <string>public.mpeg-4-audio</string>
        <string>com.microsoft.waveform-audio</string>
        <string>public.aifc-audio</string>
        <string>public.aiff-audio</string>
        <string>org.xiph.flac</string>
        <string>org.xiph.ogg</string>
        <string>com.microsoft.windows-media-wma</string>
      </array>
      <key>CFBundleTypeExtensions</key>
      <array>
        <string>mp3</string><string>m4a</string><string>aac</string>
        <string>wav</string><string>aiff</string><string>aif</string>
        <string>flac</string><string>ogg</string><string>oga</string><string>opus</string>
        <string>wma</string>
      </array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>Playlist</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>CFBundleTypeExtensions</key>
      <array><string>m3u</string><string>m3u8</string><string>pls</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST

echo "==> Code signing (ad-hoc, seals resources so it isn't seen as 'damaged')"
codesign --force --sign - --identifier "$ID" "$BUNDLE"
codesign --verify --strict "$BUNDLE" && echo "    signature valid"

echo "==> Built $BUNDLE"
