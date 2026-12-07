#!/bin/zsh
# Builds StageView.app without Xcode (Command Line Tools only), unsandboxed.
# Signs with a Developer ID or Apple Development certificate when the keychain has one, and
# falls back to ad hoc signing when it doesn't, so anyone can build and run from source.
# Force ad hoc with SIGN_IDENTITY=- ./build.sh. Notarized releases: scripts/release.sh (maintainers).
set -euo pipefail
cd "$(dirname "$0")"

VERSION=0.18.0  # keep in sync with MARKETING_VERSION in StageView.xcodeproj

# Universal binary: runs on both Apple silicon and Intel Macs.
# Both triples write to the same output path, so copy each binary out before the next build.
mkdir -p build
BINS=()
for ARCH in arm64 x86_64; do
    swift build -c release --triple $ARCH-apple-macosx14.0
    cp "$(swift build -c release --triple $ARCH-apple-macosx14.0 --show-bin-path)/StageView" build/StageView-$ARCH
    BINS+=(build/StageView-$ARCH)
done
APP=build/StageView.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create -output "$APP/Contents/MacOS/StageView" "${BINS[@]}"
rm "${BINS[@]}"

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
if [ "$SIGN_IDENTITY" = "-" ]; then
    codesign --force --sign - "$APP"
    echo "No signing certificate found (or SIGN_IDENTITY=-): signed ad hoc. Runs on this Mac;" \
        "macOS may ask for camera and microphone access again after each rebuild."
else
    # Hardened runtime needs the camera and microphone entitlements to use them.
    codesign --force --options runtime --timestamp --entitlements App/StageView.entitlements \
        --sign "$SIGN_IDENTITY" "$APP"
fi
echo "Signed with: $SIGN_IDENTITY"
rm -f build/StageView.zip
ditto -c -k --keepParent "$APP" build/StageView.zip
echo "Built $APP and build/StageView.zip"
