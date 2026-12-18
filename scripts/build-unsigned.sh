#!/usr/bin/env bash
set -euo pipefail

# Build an unsigned IPA locally. Requires macOS + Xcode with the iOS SDK.
# Usage: ./scripts/build-unsigned.sh
# Output: dist/BD2Patcher-<CFBundleShortVersionString>-unsigned.ipa

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="${BUILD_DIR:-$ROOT/build}"
DERIVED="$BUILD_DIR/DerivedData"
OUT="${OUT_DIR:-$ROOT/dist}"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "This build script requires macOS with Xcode installed." >&2
  exit 1
fi
if ! command -v xcodebuild >/dev/null 2>&1; then
  echo "xcodebuild was not found. Install Xcode and select it with xcode-select." >&2
  exit 1
fi

mkdir -p "$OUT" "$BUILD_DIR"

xcodebuild \
  -project "$ROOT/hotd0g.xcodeproj" \
  -scheme hotd0g \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$DERIVED" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  DEVELOPMENT_TEAM="" \
  build

APP="$DERIVED/Build/Products/Release-iphoneos/hotd0g.app"
if [[ ! -d "$APP" ]]; then
  echo "Build succeeded but the app was not found at: $APP" >&2
  exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Info.plist")"
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/bd2patcher-stage.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT

mkdir -p "$STAGE/Payload"
cp -R "$APP" "$STAGE/Payload/hotd0g.app"

# Even with signing disabled, make the artifact explicitly unsigned:
# remove any signature directory, provisioning profile, or Mach-O signature.
rm -rf "$STAGE/Payload/hotd0g.app/_CodeSignature"
rm -f "$STAGE/Payload/hotd0g.app/embedded.mobileprovision"
while IFS= read -r -d '' binary; do
  if /usr/bin/file "$binary" | grep -q 'Mach-O'; then
    /usr/bin/codesign --remove-signature "$binary" 2>/dev/null || true
  fi
done < <(find "$STAGE/Payload/hotd0g.app" -type f -perm -111 -print0)

IPA="$OUT/BD2Patcher-${VERSION}-unsigned.ipa"
rm -f "$IPA"
(cd "$STAGE" && /usr/bin/zip -qry -X "$IPA" Payload)

echo "Built: $IPA"
