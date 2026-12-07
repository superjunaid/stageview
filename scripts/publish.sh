#!/bin/zsh
# Publishes the notarized build from scripts/release.sh: a release in the internal repo (stageview-internal), the public source repo (stageview)
# and the public download in superjunaid/stageview-releases, which the website links to
# (…/releases/latest/download/StageView.zip always points at the newest one).
# Also add a line for the release to the "What's new" list on homestudiomastery.com/stageview.
#
# Usage: scripts/publish.sh notes.md
set -euo pipefail
cd "$(dirname "$0")/.."
NOTES=${1:?Usage: scripts/publish.sh notes.md}
VERSION=$(sed -n 's/^VERSION=\([0-9.]*\).*/\1/p' build.sh)
[[ "$(xcrun stapler validate build/StageView.app 2>&1)" == *"worked"* ]] \
    || { echo "build/StageView.app isn't notarized; run scripts/release.sh first." >&2; exit 1; }
for REPO in superjunaid/stageview-internal superjunaid/stageview superjunaid/stageview-releases; do
    gh release create "v$VERSION" build/StageView.zip -R "$REPO" --title "StageView $VERSION" --notes-file "$NOTES"
done
