#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:-1.0.0}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="${ROOT_DIR}/dist"
STAGE_DIR="${DIST_DIR}/dmg-stage"
DMG_PATH="${DIST_DIR}/EveryFile-${VERSION}-universal.dmg"

echo "==> Generating Xcode project..."
cd "${ROOT_DIR}"
xcodegen generate

echo "==> Building Universal ef CLI (arm64 + x86_64)..."
swift build -c release --arch arm64 --arch x86_64 --product ef
EF_BIN_DIR="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"
EF_BIN="${EF_BIN_DIR}/ef"

echo "==> Building Universal EveryFileDirect.app..."
xcodebuild -project EveryFile.xcodeproj \
  -scheme EveryFileDirect \
  -configuration Release \
  -derivedDataPath "${ROOT_DIR}/.build/dd-release" \
  ARCHS="arm64 x86_64" \
  ONLY_ACTIVE_ARCH=NO \
  ${SIGNING_IDENTITY:+CODE_SIGN_IDENTITY="$SIGNING_IDENTITY"} \
  ${SIGNING_IDENTITY:-CODE_SIGNING_ALLOWED=NO} \
  build

APP_SRC="${ROOT_DIR}/.build/dd-release/Build/Products/Release/EveryFile.app"
rm -rf "${STAGE_DIR}" "${DMG_PATH}"
mkdir -p "${STAGE_DIR}"
cp -R "${APP_SRC}" "${STAGE_DIR}/EveryFile.app"

echo "==> Embedding ef CLI into EveryFile.app/Contents/Helpers/ef..."
mkdir -p "${STAGE_DIR}/EveryFile.app/Contents/Helpers"
cp "${EF_BIN}" "${STAGE_DIR}/EveryFile.app/Contents/Helpers/ef"
chmod +x "${STAGE_DIR}/EveryFile.app/Contents/Helpers/ef"

if [[ -n "${SIGNING_IDENTITY:-}" ]]; then
  echo "==> Codesigning EveryFile.app with Hardened Runtime..."
  codesign --force --options runtime --timestamp --sign "${SIGNING_IDENTITY}" "${STAGE_DIR}/EveryFile.app/Contents/Helpers/ef"
  codesign --force --deep --options runtime --timestamp --entitlements "${ROOT_DIR}/Resources/EveryFileDirect.entitlements" --sign "${SIGNING_IDENTITY}" "${STAGE_DIR}/EveryFile.app"
fi

ln -s /Applications "${STAGE_DIR}/Applications"

echo "==> Creating DMG at ${DMG_PATH}..."
hdiutil create -volname "EveryFile ${VERSION}" \
  -srcfolder "${STAGE_DIR}" \
  -ov -format UDZO \
  "${DMG_PATH}"

if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  echo "==> Notarizing DMG..."
  xcrun notarytool submit "${DMG_PATH}" --keychain-profile "${NOTARY_PROFILE}" --wait
  xcrun stapler staple "${DMG_PATH}"
fi

shasum -a 256 "${DMG_PATH}"
echo "==> Done: ${DMG_PATH}"
