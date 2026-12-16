#!/usr/bin/env bash
# 构建 OpalCast iOS 并产出 IPA。供 GitHub Actions 与本地 Mac 共用。
# 用法: ./scripts/build-ipa.sh <version> [build-number]
# 未配置签名密钥时产出未签名 IPA（可用 Sideloadly/AltStore 等重签安装）。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
VERSION="${1:-0.1.0}"
BUILD_NUMBER="${2:-1}"
OUT_DIR="$PROJECT_DIR/build/output"
DERIVED="$PROJECT_DIR/build"
RUNNER_TEMP="${RUNNER_TEMP:-/tmp/opencode}"

cd "$PROJECT_DIR"

# 1) 同步网页前端（CI 已同步时可跳过）
if [[ "${SKIP_SYNC:-0}" != "1" ]]; then
  ./scripts/sync-frontend.sh
fi

# XcodeGen 的 folder 资源在目录为空时会报
# "Decoding failed at path: Nothing found"。确保 cast 目录至少有一个文件。
CAST_DIR="$PROJECT_DIR/OpalCast/Resources/cast"
mkdir -p "$CAST_DIR"
if [[ -z "$(ls -A "$CAST_DIR" 2>/dev/null)" ]]; then
  echo '<!doctype html><meta charset="utf-8"><title>OpalCast</title><body>OpalCast</body>' > "$CAST_DIR/index.html"
fi

# 2) 生成 Xcode 工程
xcodegen generate

# 3) 准备签名（可选）。任何签名准备失败都会自动回退到未签名 IPA，
# 保证 CI 始终能产出可安装（需重签）的产物，而不是整条流水线中断。
SIGNED=0
if [[ -n "${IOS_P12_BASE64:-}" && -n "${IOS_P12_PASSWORD:-}" ]]; then
  set +e
  KEYCHAIN_PATH="$RUNNER_TEMP/opalcast-signing.keychain-db"
  KEYCHAIN_PASSWORD="${IOS_KEYCHAIN_PASSWORD:-opalcast-ci}"
  P12="$RUNNER_TEMP/opalcast.p12"
  if echo "$IOS_P12_BASE64" | base64 --decode > "$P12" 2>/dev/null \
    && security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH" \
    && security set-keychain-settings -lut 21600 "$KEYCHAIN_PATH" \
    && security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH" \
    && security import "$P12" -k "$KEYCHAIN_PATH" -P "$IOS_P12_PASSWORD" \
         -T /usr/bin/codesign -T /usr/bin/security >/dev/null 2>&1 \
    && security set-key-partition-list -S apple-tool:,apple:,codesign: \
         -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH" >/dev/null 2>&1; then
    SIGNED=1
    if [[ -n "${IOS_PROVISIONING_PROFILE_BASE64:-}" ]]; then
      PP_PATH="$HOME/Library/MobileDevice/Provisioning Profiles/opalcast.mobileprovision"
      mkdir -p "$(dirname "$PP_PATH")"
      echo "$IOS_PROVISIONING_PROFILE_BASE64" | base64 --decode > "$PP_PATH" 2>/dev/null || true
    fi
  else
    echo "警告: 签名密钥准备失败，回退到未签名 IPA。" >&2
  fi
  set -e
fi

EXTRA_ARGS=()
if [[ "$SIGNED" == "1" ]]; then
  EXTRA_ARGS+=(
    CODE_SIGNING_ALLOWED=YES
    CODE_SIGNING_REQUIRED=YES
    CODE_SIGN_STYLE=Manual
    DEVELOPMENT_TEAM="${IOS_TEAM_ID:-}"
    CODE_SIGN_IDENTITY="${IOS_CODE_SIGN_IDENTITY:-iPhone Developer}"
    PROVISIONING_PROFILE_SPECIFIER="${IOS_PROVISIONING_PROFILE_SPECIFIER:-}"
  )
else
  echo "构建未签名 IPA（安装时需用 Sideloadly/AltStore 重签）。"
  EXTRA_ARGS+=(CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO)
fi

# 4) 构建
xcodebuild \
  -project OpalCast.xcodeproj \
  -scheme OpalCast \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath "$DERIVED" \
  MARKETING_VERSION="$VERSION" \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  "${EXTRA_ARGS[@]}" \
  build

APP="$DERIVED/Build/Products/Release-iphoneos/OpalCast.app"
if [[ ! -d "$APP" ]]; then
  echo "构建产物不存在: $APP" >&2
  exit 1
fi

# 5) 打包 IPA
mkdir -p "$OUT_DIR"
rm -rf "$PROJECT_DIR/Payload"
mkdir -p "$PROJECT_DIR/Payload"
cp -R "$APP" "$PROJECT_DIR/Payload/OpalCast.app"
IPA="$OUT_DIR/OpalCast-ios-${VERSION}.ipa"
rm -f "$IPA"
(cd "$PROJECT_DIR" && zip -qry "$IPA" Payload)

echo "IPA: $IPA"
