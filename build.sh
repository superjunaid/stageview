#!/bin/zsh
# Builds StageView.app without Xcode (Command Line Tools only), unsandboxed.
# Signs with a Developer ID or Apple Development certificate when the keychain has one, and
# falls back to ad hoc signing when it doesn't, so anyone can build and run from source.
# Force ad hoc with SIGN_IDENTITY=- ./build.sh. Notarized releases: scripts/release.sh (maintainers).
set -euo pipefail
cd "$(dirname "$0")"

VERSION=0.19.1  # keep in sync with MARKETING_VERSION in StageView.xcodeproj

# Universal binary: runs on both Apple silicon and Intel Macs.
# Both triples write to the same output path, so copy each binary out before the next build.
mkdir -p build
# stageview-mcp is the MCP helper for AI agents; it ships next to StageView in Contents/MacOS.
BINS=()
HELPERS=()
for ARCH in arm64 x86_64; do
    swift build -c release --triple $ARCH-apple-macosx14.0
    BIN_PATH="$(swift build -c release --triple $ARCH-apple-macosx14.0 --show-bin-path)"
    cp "$BIN_PATH/StageView" build/StageView-$ARCH
    cp "$BIN_PATH/stageview-mcp" build/stageview-mcp-$ARCH
    BINS+=(build/StageView-$ARCH)
    HELPERS+=(build/stageview-mcp-$ARCH)
done
APP=build/StageView.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create -output "$APP/Contents/MacOS/StageView" "${BINS[@]}"
lipo -create -output "$APP/Contents/MacOS/stageview-mcp" "${HELPERS[@]}"
rm "${BINS[@]}" "${HELPERS[@]}"

# The build number in About StageView: the commit count, so every release has its own.
# Override with BUILD_NUMBER=123 ./build.sh (e.g. to keep numbers rising in a fresh repository).
BUILD_NUMBER=${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}
# Same Info.plist as the Xcode build, with its build-setting variables filled in.
sed -e 's/$(DEVELOPMENT_LANGUAGE)/en/' \
    -e 's/$(EXECUTABLE_NAME)/StageView/' \
    -e 's/$(PRODUCT_BUNDLE_IDENTIFIER)/com.podglue.stageview/' \
    -e 's/$(PRODUCT_NAME)/StageView/' \
    -e 's/$(PRODUCT_BUNDLE_PACKAGE_TYPE)/APPL/' \
    -e "s/\$(MARKETING_VERSION)/$VERSION/" \
    -e "s/\$(CURRENT_PROJECT_VERSION)/$BUILD_NUMBER/" \
    -e 's/$(MACOSX_DEPLOYMENT_TARGET)/14.0/' \
    App/Info.plist > "$APP/Contents/Info.plist"
plutil -insert CFBundleIconFile -string AppIcon "$APP/Contents/Info.plist"

ICONSET=build/AppIcon.iconset
rm -rf "$ICONSET"
cp -R App/Assets.xcassets/AppIcon.appiconset "$ICONSET"
rm "$ICONSET/Contents.json"
iconutil -c icns -o "$APP/Contents/Resources/AppIcon.icns" "$ICONSET"
rm -rf "$ICONSET"

# Signed with a real certificate when there is one, so macOS treats every build as the same
# app and camera/microphone permission survives updates. Developer ID (for other Macs and
# notarization) is preferred; ad hoc is the fallback, which makes macOS ask again each update.
# Not sandboxed. Override with SIGN_IDENTITY="..." (or "-" for ad hoc).
IDENTITIES=$(security find-identity -v -p codesigning 2>/dev/null || true)
SIGN_IDENTITY=${SIGN_IDENTITY:-$(echo "$IDENTITIES" | grep -o '"Developer ID Application: [^"]*"' | head -1 | tr -d '"' || true)}
SIGN_IDENTITY=${SIGN_IDENTITY:-$(echo "$IDENTITIES" | grep -o '"Apple Development: [^"]*"' | head -1 | tr -d '"' || true)}
SIGN_IDENTITY=${SIGN_IDENTITY:--}
# The helper is signed first (nested code). With a certificate: hardened runtime, no entitlements.
HELPER="$APP/Contents/MacOS/stageview-mcp"
if [ "$SIGN_IDENTITY" = "-" ]; then
    codesign --force --identifier com.podglue.stageview.mcp --sign - "$HELPER"
    codesign --force --sign - "$APP"
    echo "No signing certificate found (or SIGN_IDENTITY=-): signed ad hoc. Runs on this Mac;" \
        "macOS may ask for camera and microphone access again after each rebuild."
else
    codesign --force --options runtime --timestamp --identifier com.podglue.stageview.mcp \
        --sign "$SIGN_IDENTITY" "$HELPER"
    # Hardened runtime needs the camera and microphone entitlements to use them.
    codesign --force --options runtime --timestamp --entitlements App/StageView.entitlements \
        --sign "$SIGN_IDENTITY" "$APP"
fi
echo "Signed with: $SIGN_IDENTITY"
rm -f build/StageView.zip
ditto -c -k --keepParent "$APP" build/StageView.zip
echo "Built $APP and build/StageView.zip"
