#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source macOS/compiler-flags.sh
acquire_build_lock "macOS/build.sh"
icon_source=macOS/Resources/ClipNestIcon.png
icon_set_dir=.work/macos/ClipNest.iconset
icon_cache=.work/macos/ClipNest-compact.icns
icon_tmp=.work/macos/ClipNest.tmp.icns
app_bundle=artifacts/macos/ClipNest.app
app_resources="$app_bundle/Contents/Resources"
if [[ ! -f "$icon_source" ]]; then
    echo "缺少应用图标：$icon_source" >&2
    exit 1
fi
# 打包前清理旧产物，避免删改后的资源文件残留在 .app 包内。
rm -rf "$app_bundle"
mkdir -p .work/macos/module-cache "$app_bundle/Contents/MacOS" "$app_resources"
sources=()
collect_swift_sources macOS/Sources
for arch in arm64 x86_64; do
    nice -n 10 xcrun swiftc "${swift_flags[@]}" "${release_flags[@]}" -target "$arch-apple-macos13.0" \
        -Xlinker -dead_strip -Xlinker -dead_strip_dylibs -Xlinker -no_adhoc_codesign \
        "${sources[@]}" -o ".work/macos/ClipNest-$arch"
    xcrun strip -S -x ".work/macos/ClipNest-$arch"
done
xcrun lipo -create .work/macos/ClipNest-arm64 .work/macos/ClipNest-x86_64 -output "$app_bundle/Contents/MacOS/ClipNest"
cp macOS/Info.plist "$app_bundle/Contents/Info.plist"
cp -R macOS/Resources/*.lproj "$app_resources/"
# 相同像素尺寸只存一次，保留 16、32、64、128、256、512、1024 七档。
if [[ ! -f "$icon_cache" || "$icon_source" -nt "$icon_cache" || "$0" -nt "$icon_cache" ]]; then
    rm -rf "$icon_set_dir" "$icon_tmp"
    mkdir -p "$icon_set_dir"
    for icon_size in 16 32 128 256 512; do
        if [[ "$icon_size" == 16 || "$icon_size" == 128 ]]; then
            sips -z "$icon_size" "$icon_size" "$icon_source" --out "$icon_set_dir/icon_${icon_size}x${icon_size}.png" >/dev/null
        fi
        icon_retina_size=$((icon_size * 2))
        sips -z "$icon_retina_size" "$icon_retina_size" "$icon_source" --out "$icon_set_dir/icon_${icon_size}x${icon_size}@2x.png" >/dev/null
    done
    iconutil -c icns "$icon_set_dir" -o "$icon_tmp"
    mv "$icon_tmp" "$icon_cache"
fi
cp "$icon_cache" "$app_resources/ClipNest.icns"
identifier=$(plutil -extract CFBundleIdentifier raw "$app_bundle/Contents/Info.plist")
codesign --force --sign "${CODESIGN_IDENTITY:--}" --identifier "$identifier" "$app_bundle"
# 验证实际证书的 Apple Developer ID Application 扩展，证书指纹和名称两种输入均可识别。
if [[ "${CODESIGN_IDENTITY:--}" != - ]] && codesign --verify --strict -R='anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$app_bundle" 2>/dev/null; then
    codesign --force --options runtime --timestamp --sign "$CODESIGN_IDENTITY" --identifier "$identifier" "$app_bundle"
fi
codesign --verify --strict --all-architectures --verbose=2 "$app_bundle"
if [[ "${CLIPNEST_SKIP_ZIP:-0}" != 1 ]]; then
    for arch in universal arm64 x86_64; do
        archive="artifacts/macos/ClipNest-macOS-$arch.zip"
        options=(-c -k --keepParent --zlibCompressionLevel 9)
        if [[ "$arch" != universal ]]; then options+=(--arch "$arch"); fi
        rm -f "$archive"
        ditto "${options[@]}" "$app_bundle" "$archive"
    done
fi
file "$app_bundle/Contents/MacOS/ClipNest"
