#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

MODE="${1:-arm64}" # arm64 | universal | all
APP_NAME="BenLaunch"
DISPLAY_NAME="BenLaunch"
BUNDLE_ID="local.bart222.BenLaunch"
DIST_DIR="$SCRIPT_DIR/dist"
STAGE_DIR="$SCRIPT_DIR/.build/stage"

mkdir -p "$DIST_DIR" "$STAGE_DIR"

ensure_icon() {
    if [ ! -f "$DIST_DIR/AppIcon.icns" ]; then
        echo "==> 生成应用图标..."
        ICONSET_DIR="$DIST_DIR/AppIcon.iconset"
        rm -rf "$ICONSET_DIR"
        mkdir -p "$ICONSET_DIR"
        swift "$SCRIPT_DIR/scripts/make_icon.swift" "$ICONSET_DIR"
        iconutil -c icns "$ICONSET_DIR" -o "$DIST_DIR/AppIcon.icns"
        rm -rf "$ICONSET_DIR"
    fi
}

build_arch() {
    local arch="$1"
    echo "==> 编译 Release ($arch)..."
    swift build ${SWIFTPM_FLAGS:-} -c release --arch "$arch"
    local bin_dir
    bin_dir="$(swift build ${SWIFTPM_FLAGS:-} -c release --arch "$arch" --show-bin-path)"
    cp "$bin_dir/$APP_NAME" "$STAGE_DIR/${APP_NAME}-${arch}"
}

package_bundle() {
    local binary_path="$1"
    local app_bundle="$2"
    local contents_dir="$app_bundle/Contents"
    local macos_dir="$contents_dir/MacOS"
    local resources_dir="$contents_dir/Resources"

    echo "==> 组装 $(basename "$app_bundle")..."
    rm -rf "$app_bundle"
    mkdir -p "$macos_dir" "$resources_dir"

    cp "$binary_path" "$macos_dir/$APP_NAME"
    chmod +x "$macos_dir/$APP_NAME"
    cp "$DIST_DIR/AppIcon.icns" "$resources_dir/AppIcon.icns"

    cat > "$contents_dir/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${DISPLAY_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${DISPLAY_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.1.0</string>
    <key>CFBundleVersion</key>
    <string>2</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSMultipleInstancesProhibited</key>
    <true/>
    <key>LSUIElement</key>
    <false/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

    if [ -x "$HOME/.config/codesigning/sign-local.sh" ]; then
        echo "==> 固定本地证书签名 $(basename "$app_bundle")..."
        "$HOME/.config/codesigning/sign-local.sh" "$app_bundle"
    else
        echo "==> ad-hoc 签名 $(basename "$app_bundle")..."
        codesign --force --deep --sign - "$app_bundle"
    fi
    echo "==> 完成：$app_bundle"
}

package_zip() {
    local app_bundle="$1"
    local zip_path="${app_bundle}.zip"
    echo "==> 使用 ditto 打包分发压缩包 $(basename "$zip_path")..."
    rm -f "$zip_path"
    ditto -c -k --sequesterRsrc --keepParent "$app_bundle" "$zip_path"
    echo "==> 完成：$zip_path"
}

ensure_icon

case "$MODE" in
    arm64)
        build_arch arm64
        package_bundle "$STAGE_DIR/${APP_NAME}-arm64" "$DIST_DIR/${DISPLAY_NAME}.app"
        ;;
    universal)
        build_arch arm64
        build_arch x86_64
        echo "==> 合并通用二进制 (arm64 + x86_64)..."
        lipo -create \
            "$STAGE_DIR/${APP_NAME}-arm64" \
            "$STAGE_DIR/${APP_NAME}-x86_64" \
            -output "$STAGE_DIR/${APP_NAME}-universal"
        package_bundle "$STAGE_DIR/${APP_NAME}-universal" "$DIST_DIR/${DISPLAY_NAME}-Universal.app"
        package_zip "$DIST_DIR/${DISPLAY_NAME}-Universal.app"
        ;;
    all)
        build_arch arm64
        build_arch x86_64
        package_bundle "$STAGE_DIR/${APP_NAME}-arm64" "$DIST_DIR/${DISPLAY_NAME}.app"
        echo "==> 合并通用二进制 (arm64 + x86_64)..."
        lipo -create \
            "$STAGE_DIR/${APP_NAME}-arm64" \
            "$STAGE_DIR/${APP_NAME}-x86_64" \
            -output "$STAGE_DIR/${APP_NAME}-universal"
        package_bundle "$STAGE_DIR/${APP_NAME}-universal" "$DIST_DIR/${DISPLAY_NAME}-Universal.app"
        package_zip "$DIST_DIR/${DISPLAY_NAME}-Universal.app"
        ;;
    *)
        echo "用法: $0 [arm64|universal|all]" >&2
        exit 1
        ;;
esac
