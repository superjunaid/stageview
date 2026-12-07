#!/bin/zsh
# Builds a signed, notarized StageView for direct download (like Ecamm: no App Store).
#
# One-time setup:
#   1. A "Developer ID Application: Humblezone. Inc." certificate in the login keychain
#      (build.sh signs with it automatically).
#   2. Notarization credentials: an App Store Connect API key (see below, preferred), or the keychain
#      profile made with an app-specific password from account.apple.com:
#        xcrun notarytool store-credentials stageview-notary --apple-id you@example.com --team-id NGEK7NY2X4
#
# Usage: scripts/release.sh   → build/StageView.zip, notarized and stapled
set -euo pipefail
cd "$(dirname "$0")/.."

./build.sh
APP=build/StageView.app
[[ "$(codesign -dvv "$APP" 2>&1)" == *"Authority=Developer ID Application"* ]] \
    || { echo "Not signed with Developer ID; can't notarize." >&2; exit 1; }

# Apple checks the app for malware and issues a ticket; stapling attaches it so the app
# opens without warnings, even offline.
# Notarize with an App Store Connect API key when one is set up (doesn't depend on the keychain):
#   ~/.appstoreconnect/notary.env with NOTARY_KEY_ID=... and NOTARY_ISSUER=...
#   ~/.appstoreconnect/private_keys/AuthKey_<NOTARY_KEY_ID>.p8
# Otherwise fall back to the keychain profile `stageview-notary`.
[[ -f ~/.appstoreconnect/notary.env ]] && source ~/.appstoreconnect/notary.env
NOTARY_KEY=${NOTARY_KEY:-$HOME/.appstoreconnect/private_keys/AuthKey_${NOTARY_KEY_ID:-none}.p8}
if [[ -n "${NOTARY_KEY_ID:-}" && -n "${NOTARY_ISSUER:-}" && -f "$NOTARY_KEY" ]]; then
    xcrun notarytool submit build/StageView.zip --key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER" --wait
else
    xcrun notarytool submit build/StageView.zip --keychain-profile stageview-notary --wait
fi
xcrun stapler staple "$APP"
rm -f build/StageView.zip
ditto -c -k --keepParent "$APP" build/StageView.zip
spctl --assess --type execute --verbose "$APP"
echo "Notarized: build/StageView.zip. Publish with scripts/publish.sh notes.md"
