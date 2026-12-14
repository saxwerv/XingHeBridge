## 1. 在 macOS runner 上构建 unsigned IPA

工程使用共享的 `XingheBridge` scheme：

```bash
set -euo pipefail
cd ios-bridge

DERIVED_DATA="$RUNNER_TEMP/XingheBridgeDerivedData"
APP="$DERIVED_DATA/Build/Products/Release-iphoneos/XingheBridge.app"

xcodebuild \
  -project XingheBridge.xcodeproj \
  -scheme XingheBridge \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath "$DERIVED_DATA" \
  MARKETING_VERSION="1.0.0" \
  CURRENT_PROJECT_VERSION="${GITHUB_RUN_NUMBER}" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGN_ENTITLEMENTS="" \
  DEVELOPMENT_TEAM="" \
  PROVISIONING_PROFILE_SPECIFIER="" \
  clean build

test -d "$APP"
```

## 2. 打包 Payload/XingheBridge.app 为 IPA

```bash
IPA="$RUNNER_TEMP/XingheBridge-unsigned.ipa"
STAGE="$RUNNER_TEMP/XingheBridgeIPA"

rm -rf "$STAGE" "$IPA"
mkdir -p "$STAGE/Payload"
cp -R "$APP" "$STAGE/Payload/XingheBridge.app"

(
  cd "$STAGE"
  /usr/bin/ditto -c -k --sequesterRsrc --keepParent Payload "$IPA"
)

test -f "$IPA"
```

## 3. 必须覆盖的版本与签名参数

- `MARKETING_VERSION`：必须显式传入，建议 `1.0.0`；`Info.plist` 的 `CFBundleShortVersionString` 使用该值。
- `CURRENT_PROJECT_VERSION`：必须显式传入且每次构建递增，CI 使用 `${GITHUB_RUN_NUMBER}`；`Info.plist` 的 `CFBundleVersion` 使用该值。
- `CODE_SIGNING_ALLOWED=NO`、`CODE_SIGNING_REQUIRED=NO`：关闭代码签名。
- `CODE_SIGN_IDENTITY=""`、`CODE_SIGN_ENTITLEMENTS=""`、`DEVELOPMENT_TEAM=""`、`PROVISIONING_PROFILE_SPECIFIER=""`：清空证书、entitlements、Team 和描述文件，避免 runner 查找签名材料。

## 4. 需要上传的 artifact

- artifact 名称：`XingheBridge-unsigned-ipa`
- 上传路径：`${{ runner.temp }}/XingheBridge-unsigned.ipa`
- 建议设置 `if-no-files-found: error`
