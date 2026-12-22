#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT_DIR="$(pwd)"
APP_NAME="FindMyAlert"
BUILD_DIR="$ROOT_DIR/build"
DERIVED_DIR="$BUILD_DIR/DerivedData"
STAGE_APP="$BUILD_DIR/$APP_NAME.app"

if ! command -v ldid >/dev/null 2>&1; then
    echo "Error: ldid not found. Install via: brew install ldid"
    exit 1
fi

mkdir -p "$BUILD_DIR"
rm -rf "$DERIVED_DIR" "$STAGE_APP" "$BUILD_DIR/Payload"

echo "==> [1/5] Building SwiftUI App ($APP_NAME, Release, arm64, iOS 15.0+)"
xcodebuild -project "$ROOT_DIR/FindMyAlert.xcodeproj" \
    -scheme "$APP_NAME" \
    -configuration Release \
    -derivedDataPath "$DERIVED_DIR" \
    -destination 'generic/platform=iOS' \
    ARCHS=arm64 \
    ONLY_ACTIVE_ARCH=NO \
    CODE_SIGNING_ALLOWED=NO \
    ENABLE_DEBUG_DYLIB=NO \
    build

DD_APP="$DERIVED_DIR/Build/Products/Release-iphoneos/$APP_NAME.app"
cp -R "$DD_APP" "$STAGE_APP"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$STAGE_APP/Info.plist")"
TIPA_PATH="$BUILD_DIR/${APP_NAME}_v${VERSION}.tipa"

# Remove Xcode signature / debug artifacts
rm -rf "$STAGE_APP/_CodeSignature" "$STAGE_APP/embedded.mobileprovision"
find "$STAGE_APP" -name "*.debug.dylib" -delete

echo "==> [2/5] Building FindMyAlertDaemon (arm64, iOS 15.0+)"
xcrun --sdk iphoneos clang \
    -arch arm64 \
    -miphoneos-version-min=15.0 \
    -fobjc-arc \
    -Wall -Werror -O2 \
    -framework Foundation \
    -framework CoreFoundation \
    -framework UserNotifications \
    "$ROOT_DIR/Daemon/DetectionEngine.m" \
    "$ROOT_DIR/Daemon/LiveLogStream.m" \
    "$ROOT_DIR/Daemon/Notifier.m" \
    "$ROOT_DIR/Daemon/main.m" \
    -o "$STAGE_APP/FindMyAlertDaemon"

echo "==> [3/5] Building FindMyAlertRootHelper (arm64, iOS 15.0+)"
xcrun --sdk iphoneos clang \
    -arch arm64 \
    -miphoneos-version-min=15.0 \
    -fobjc-arc \
    -Wall -Werror -O2 \
    -framework Foundation \
    -framework CoreFoundation \
    "$ROOT_DIR/RootHelper/main.m" \
    -o "$STAGE_APP/FindMyAlertRootHelper"

chmod 0755 "$STAGE_APP/$APP_NAME" "$STAGE_APP/FindMyAlertDaemon" "$STAGE_APP/FindMyAlertRootHelper"

echo "==> [4/5] Applying ldid private entitlements"
ldid -S"$ROOT_DIR/Entitlements/FindMyAlert.entitlements.plist" "$STAGE_APP/$APP_NAME"
ldid -S"$ROOT_DIR/Daemon/entitlements.plist" "$STAGE_APP/FindMyAlertDaemon"
ldid -S"$ROOT_DIR/RootHelper/entitlements.plist" "$STAGE_APP/FindMyAlertRootHelper"

echo "==> [5/5] Packaging $TIPA_PATH"
rm -rf "$BUILD_DIR/Payload"
rm -f "$TIPA_PATH"
mkdir -p "$BUILD_DIR/Payload"
cp -R "$STAGE_APP" "$BUILD_DIR/Payload/$APP_NAME.app"
(cd "$BUILD_DIR" && zip -qr "$TIPA_PATH" Payload)

rm -rf "$BUILD_DIR/Payload" "$STAGE_APP"
echo "==> Done: $TIPA_PATH ($(du -h "$TIPA_PATH" | awk '{print $1}'))"
