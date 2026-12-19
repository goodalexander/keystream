#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="${ROOT_DIR}/dist"
APP_NAME="KeyStream"
APP_BUNDLE="${DIST_DIR}/${APP_NAME}.app"
DMG_PATH="${DIST_DIR}/${APP_NAME}-macOS-arm64.dmg"

SIGNING_IDENTITY="${SIGNING_IDENTITY:--}" # Set to "Developer ID Application: ..." for notarized release

echo "==> Building ${APP_NAME} (release, arm64)..."
cd "${ROOT_DIR}"
swift build -c release --arch arm64

BIN_PATH="$(swift build -c release --arch arm64 --show-bin-path)/${APP_NAME}"
if [[ ! -x "${BIN_PATH}" ]]; then
  echo "ERROR: Built binary not found at ${BIN_PATH}" >&2
  exit 1
fi

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}" "${DMG_PATH}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"

cp "${BIN_PATH}" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
cp "${ROOT_DIR}/Resources/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"
chmod +x "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"

echo "==> Signing ${APP_BUNDLE} with identity '${SIGNING_IDENTITY}'..."
if [[ "${SIGNING_IDENTITY}" == "-" ]]; then
  codesign --force --deep --sign - \
    --entitlements "${ROOT_DIR}/Resources/KeyStream.entitlements" \
    "${APP_BUNDLE}"
else
  codesign --force --deep --options runtime --timestamp \
    --sign "${SIGNING_IDENTITY}" \
    --entitlements "${ROOT_DIR}/Resources/KeyStream.entitlements" \
    "${APP_BUNDLE}"
fi

echo "==> Creating DMG at ${DMG_PATH}..."
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "${STAGE_DIR}"' EXIT
cp -R "${APP_BUNDLE}" "${STAGE_DIR}/"
ln -s /Applications "${STAGE_DIR}/Applications"
hdiutil create -volname "${APP_NAME}" -srcfolder "${STAGE_DIR}" -ov -format UDZO "${DMG_PATH}"

if [[ -n "${NOTARY_KEYCHAIN_PROFILE:-}" && "${SIGNING_IDENTITY}" != "-" ]]; then
  echo "==> Submitting ${DMG_PATH} for Apple notarization..."
  xcrun notarytool submit "${DMG_PATH}" --keychain-profile "${NOTARY_KEYCHAIN_PROFILE}" --wait
  xcrun stapler staple "${DMG_PATH}"
fi

echo "==> Done:"
du -sh "${APP_BUNDLE}" "${DMG_PATH}"
