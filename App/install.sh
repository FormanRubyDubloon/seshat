#!/bin/zsh
# Builds Seshat in Release and installs it as /Applications/Seshat.app, the one copy to launch.
# The copy it replaces is moved to ~/Applications/Seshat old builds/<date time>, so it can be put back.
# Feed folders, sources and data live in ~/Library/Application Support/Seshat and carry over.
set -euo pipefail
cd "${0:A:h}"

if pgrep -f "Seshat.app/Contents/MacOS/Seshat" >/dev/null; then
    echo "Seshat is running. Quit it, then run this again." >&2
    exit 1
fi

xcodebuild -scheme Seshat -configuration Release -derivedDataPath build/install build -quiet
built="build/install/Build/Products/Release/Seshat.app"
[[ -d "$built" ]] || { echo "The build didn't produce $built" >&2; exit 1; }

if [[ -d /Applications/Seshat.app ]]; then
    old="$HOME/Applications/Seshat old builds/$(date '+%Y-%m-%d %H.%M.%S')"
    mkdir -p "$old"
    mv /Applications/Seshat.app "$old/"
    echo "Moved the old copy to $old"
fi
ditto "$built" /Applications/Seshat.app
echo "Installed /Applications/Seshat.app ($(git -C .. log -1 --format='%h %s'))"
