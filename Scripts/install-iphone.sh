#!/bin/zsh
# Builds a Release app and installs it on the iPhone. Needs Xcode and the phone paired; no cable needed on the same WiFi.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
[[ -f Scripts/local.env ]] && source Scripts/local.env
: "${MIC_TEAM_ID:?Set MIC_TEAM_ID to your Apple development team in Scripts/local.env}"
DEVICE="${MIC_DEVICE:?Set MIC_DEVICE in Scripts/local.env to the identifier shown by: xcrun devicectl list devices}"
export MIC_TEAM_ID MIC_HOME_HOST="${MIC_HOME_HOST:-}"
xcodegen generate --quiet
xcodebuild -project Mic.xcodeproj -scheme Mic -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath build/DerivedData -allowProvisioningUpdates -quiet build
xcrun devicectl device install app --device "$DEVICE" build/DerivedData/Build/Products/Release-iphoneos/Mic.app
