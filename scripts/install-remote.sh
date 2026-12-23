#!/bin/zsh
# Installs build/StageView.zip on another Mac over ssh, e.g. scripts/install-remote.sh me@studio-mac.local
# Refuses while StageView is recording there: quitting mid-take cuts the recording short.
set -euo pipefail
cd "$(dirname "$0")/.."
HOST=${1:?Usage: scripts/install-remote.sh user@host}
# A take being recorded is open for writing; one being finished is only read (and its finished
# copy written under Finished/). Both mean "not now", with different messages.
if ssh "$HOST" 'bash -s' <<'CHECK'
lsof -F an -c StageView 2>/dev/null | awk '/^a/ {m = $0} /^n/ {p = substr($0, 2); if (p ~ "/Movies/StageView/[^/]*[.]mov$" && m ~ "[wu]") f = 1} END {exit !f}'
CHECK
then
    echo "StageView is recording on $HOST right now. Not updating; try again when the take is done." >&2
    exit 2
fi
if ssh "$HOST" 'lsof -c StageView 2>/dev/null | grep -q "/Movies/StageView/Finished/"'; then
    echo "StageView is finishing a take on $HOST right now. Not updating; try again in a few minutes." >&2
    exit 2
fi
scp -q build/StageView.zip "$HOST:/tmp/StageView.zip"
ssh "$HOST" 'set -e
    WAS_OPEN=$(pgrep -x StageView >/dev/null && echo yes || echo no)
    osascript -e "quit app \"StageView\"" 2>/dev/null || true
    for i in $(seq 1 30); do pgrep -x StageView >/dev/null || break; sleep 1; done
    if pgrep -x StageView >/dev/null; then echo "StageView did not quit; not updating." >&2; exit 3; fi
    cd /tmp && rm -rf sv && mkdir sv && ditto -x -k StageView.zip sv
    rm -rf /Applications/StageView.app && ditto sv/StageView.app /Applications/StageView.app && rm -rf sv StageView.zip
    echo "Installed $(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" /Applications/StageView.app/Contents/Info.plist)"
    [ "$WAS_OPEN" = yes ] && open /Applications/StageView.app || true'
