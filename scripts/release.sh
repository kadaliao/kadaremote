#!/bin/bash
# 构建、签名、公证并打包发布文件到 build/release/。
#
#   scripts/release.sh
#   APP=<没签名的 KadaRemote.app> scripts/release.sh    # 在别的机器上编译好了，这里只签名和打包
#
# 公证用 App Store Connect API key：NOTARY_KEY（.p8 文件）、NOTARY_KEY_ID、NOTARY_ISSUER。
# 没设置时从 ~/.appstoreconnect/notary.env 读。NOTARIZE=0 只签名不公证，这样的包不要发布。
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=$(sed -nE 's/^ *MARKETING_VERSION: "?([^"]+)"?$/\1/p' project.yml)
IDENTITY="${SIGN_IDENTITY:-Developer ID Application: Xingyi Liao (HMDAVG9B8J)}"
NOTARY_ENV="$HOME/.appstoreconnect/notary.env"
OUT=build/release
STAGE="$OUT/stage"
NOTARY=()
if [ "${NOTARIZE:-1}" != 0 ]; then
    # shellcheck disable=SC1090
    if [ -z "${NOTARY_KEY:-}" ] && [ -r "$NOTARY_ENV" ]; then . "$NOTARY_ENV"; fi
    : "${NOTARY_KEY:?没有公证凭据}" "${NOTARY_KEY_ID:?缺少 NOTARY_KEY_ID}" "${NOTARY_ISSUER:?缺少 NOTARY_ISSUER}"
    NOTARY=(--key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER")
    # 编译之前就确认凭据能用
    xcrun notarytool history "${NOTARY[@]}" >/dev/null || { echo "公证凭据登录失败" >&2; exit 1; }
fi

notarize() {  # <要提交的文件>：等结果，没通过就停下
    local result status
    result=$(xcrun notarytool submit "$1" "${NOTARY[@]}" --wait --output-format json)
    status=$(/usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin).get("status",""))' <<<"$result")
    [ "$status" = Accepted ] || { echo "公证没有通过：$result" >&2; exit 1; }
}

rm -rf "$OUT"
mkdir -p "$STAGE"
echo "▸ KadaRemote $VERSION"
if [ -z "${APP:-}" ]; then
    xcodegen generate --quiet
    xcodebuild -project KadaRemote.xcodeproj -scheme KadaRemote-Mac -configuration Release -skipPackagePluginValidation \
        -destination 'generic/platform=macOS' -derivedDataPath build/ddm-release CODE_SIGNING_ALLOWED=NO build -quiet
    APP=build/ddm-release/Build/Products/Release/KadaRemote.app
fi
SIGNED="$STAGE/KadaRemote.app"
ditto "$APP" "$SIGNED"
BUILT=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$SIGNED/Contents/Info.plist")
[ "$BUILT" = "$VERSION" ] || { echo "App 是 $BUILT，project.yml 是 $VERSION" >&2; exit 1; }
for arch in arm64 x86_64; do lipo "$SIGNED/Contents/MacOS/KadaRemote" -verify_arch "$arch"; done

echo "▸ 签名"
codesign --force --options runtime --timestamp --sign "$IDENTITY" "$SIGNED"
codesign --verify --deep --strict "$SIGNED"
if [ ${#NOTARY[@]} -gt 0 ]; then
    echo "▸ 公证 App"
    ditto -c -k --keepParent "$SIGNED" "$OUT/notarize.zip"
    notarize "$OUT/notarize.zip"
    rm "$OUT/notarize.zip"
    xcrun stapler staple -q "$SIGNED"
    spctl --assess --type execute "$SIGNED"
fi

echo "▸ 磁盘映像"
DMG="$OUT/KadaRemote-$VERSION.dmg"
mkdir "$OUT/dmg"
ditto "$SIGNED" "$OUT/dmg/KadaRemote.app"
ln -s /Applications "$OUT/dmg/Applications"
hdiutil create -quiet -volname "KadaRemote $VERSION" -srcfolder "$OUT/dmg" -fs APFS -format ULFO -ov "$DMG"
codesign --sign "$IDENTITY" --timestamp "$DMG"
if [ ${#NOTARY[@]} -gt 0 ]; then
    echo "▸ 公证磁盘映像"
    notarize "$DMG"
    xcrun stapler staple -q "$DMG"
    spctl --assess --type open --context context:primary-signature "$DMG"
fi
ditto -c -k --keepParent "$SIGNED" "$OUT/KadaRemote-$VERSION.zip"
# 只留安装包：散落的 App 副本会出现在聚焦和“打开方式”里
rm -rf "$STAGE" "$OUT/dmg"
(cd "$OUT" && shasum -a 256 -- *.dmg *.zip > SHA256SUMS)
ls -lh "$OUT"
