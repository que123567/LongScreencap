#!/bin/zsh
set -eu
cd "${0:A:h}"
# Keep identical builds intact; ad-hoc signing is version-specific.
longshot_identity="${LONGSHOT_SIGNING_IDENTITY:--}"
longshot_fingerprint=$( { shasum -a 256 Sources/*.swift build.sh; [[ -f Assets/AppIcon.icns ]] && shasum -a 256 Assets/AppIcon.icns; printf '%s' "$longshot_identity"; } | shasum -a 256 | cut -d ' ' -f 1)
if [[ -f .build-fingerprint && "$(cat .build-fingerprint)" == "$longshot_fingerprint" ]] && codesign --verify 'LongScreencap.app' 2>/dev/null; then
    echo '源代码未变化，保留现有应用和签名。'
    exit 0
fi
mkdir -p 'LongScreencap.app/Contents/MacOS'
longshot_binary=$(mktemp /tmp/longshot-build.XXXXXX)
trap 'rm -f "$longshot_binary"' EXIT
swiftc Sources/*.swift -O -o "$longshot_binary" -framework Cocoa -framework ScreenCaptureKit -module-cache-path /tmp/long-screenshot-module-cache
mv "$longshot_binary" 'LongScreencap.app/Contents/MacOS/LongScreenshot'
cat > 'LongScreencap.app/Contents/Info.plist'  <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>LongScreenshot</string>
<key>CFBundleIdentifier</key><string>local.captain.long-screenshot</string>
<key>CFBundleName</key><string>LongScreencap</string>
<key>CFBundleDisplayName</key><string>LongScreencap</string>
<key>CFBundleIconFile</key><string>AppIcon.icns</string>
<key>LSUIElement</key><true/>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
mkdir -p LongScreencap.app/Contents/Resources
# The icon may be absent in a source checkout; build without it rather than aborting.
[[ -f Assets/AppIcon.icns ]] && cp Assets/AppIcon.icns LongScreencap.app/Contents/Resources/AppIcon.icns
codesign --force --sign "$longshot_identity" 'LongScreencap.app'
codesign --verify --strict 'LongScreencap.app'
printf '%s' "$longshot_fingerprint" > .build-fingerprint

# Notify Launch Services when an existing bundle has acquired a new icon.
touch LongScreencap.app
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$PWD/LongScreencap.app"
