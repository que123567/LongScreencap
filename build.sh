#!/bin/zsh
set -eu
cd "${0:A:h}"
# 屏幕录制/辅助功能授权（TCC）按签名身份识别应用。默认的临时签名（ad-hoc）
# 每次编译 cdhash 都变，系统把它当成另一个应用，授权随之失效；改用固定的
# 自签名证书后，重新编译不再要求重新授权。从临时签名切换过来的这一次，
# 需要在系统设置里最后重新授权一回。
longshot_identity="${LONGSHOT_SIGNING_IDENTITY:-LongShot Local Dev}"
# 不带 -v 检测：新建的自签名证书尚未标记信任，-v 会漏报导致重复创建。
if [[ "$longshot_identity" != "-" ]] && ! security find-identity -p codesigning 2>/dev/null | grep -qF "\"$longshot_identity\""; then
    echo "签名身份「$longshot_identity」不存在，正在创建自签名证书（10 年有效，仅用于本机签名）…"
    longshot_cert_dir=$(mktemp -d /tmp/longshot-cert.XXXXXX)
    cat > "$longshot_cert_dir/openssl.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $longshot_identity
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF
    openssl req -x509 -newkey rsa:2048 -sha256 -nodes \
        -keyout "$longshot_cert_dir/key.pem" -out "$longshot_cert_dir/cert.pem" \
        -days 3650 -config "$longshot_cert_dir/openssl.cnf"
    openssl pkcs12 -export -name "$longshot_identity" \
        -inkey "$longshot_cert_dir/key.pem" -in "$longshot_cert_dir/cert.pem" \
        -out "$longshot_cert_dir/id.p12" -passout pass:longshot-dev
    security import "$longshot_cert_dir/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" \
        -P longshot-dev -T /usr/bin/codesign
    # 标记为本机代码签名可信（用户域，不需要管理员），与钥匙串访问手动创建的证书一致。
    security add-trusted-cert -d -r trustAsRoot -p codeSign \
        -k "$HOME/Library/Keychains/login.keychain-db" "$longshot_cert_dir/cert.pem" 2>/dev/null || true
    rm -rf "$longshot_cert_dir"
    echo "证书已导入登录钥匙串。首次签名若弹出钥匙串访问确认框，点「始终允许」（仅此一次）。"
fi
# Keep identical builds intact; the identity is part of the fingerprint.

longshot_fingerprint=$( { shasum -a 256 Sources/*.swift build.sh; [[ -f Assets/AppIcon.icns ]] && shasum -a 256 Assets/AppIcon.icns; printf '%s' "$longshot_identity"; } | shasum -a 256 | cut -d ' ' -f 1)
if [[ -f .build-fingerprint && "$(cat .build-fingerprint)" == "$longshot_fingerprint" ]] && codesign --verify 'LongScreencap.app' 2>/dev/null; then
    echo '源代码未变化，保留现有应用和签名。'
    exit 0
fi
mkdir -p 'LongScreencap.app/Contents/MacOS'
longshot_min_macos='14.0'
longshot_build_dir=$(mktemp -d /tmp/longshot-build.XXXXXX)
trap 'rm -rf "$longshot_build_dir"' EXIT
# 并行编译 Apple Silicon (arm64) 与 Intel (x86_64)，各自使用独立模块缓存避免并发竞争。
swiftc -target "arm64-apple-macos${longshot_min_macos}" Sources/*.swift -O \
    -o "$longshot_build_dir/LongScreenshot-arm64" \
    -framework Cocoa -framework ScreenCaptureKit -framework Accelerate \
    -module-cache-path /tmp/long-screenshot-module-cache/arm64 &
longshot_pid_arm64=$!
swiftc -target "x86_64-apple-macos${longshot_min_macos}" Sources/*.swift -O \
    -o "$longshot_build_dir/LongScreenshot-x86_64" \
    -framework Cocoa -framework ScreenCaptureKit -framework Accelerate \
    -module-cache-path /tmp/long-screenshot-module-cache/x86_64 &
longshot_pid_x86_64=$!
wait "$longshot_pid_arm64"
wait "$longshot_pid_x86_64"
lipo -create \
    "$longshot_build_dir/LongScreenshot-arm64" \
    "$longshot_build_dir/LongScreenshot-x86_64" \
    -output "$longshot_build_dir/LongScreenshot"
mv "$longshot_build_dir/LongScreenshot" 'LongScreencap.app/Contents/MacOS/LongScreenshot'
cat > 'LongScreencap.app/Contents/Info.plist'  <<PLIST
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
<key>LSMinimumSystemVersion</key><string>${longshot_min_macos}</string>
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
