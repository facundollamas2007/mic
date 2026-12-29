#!/bin/zsh
# Type-checks the iOS app without Xcode, against the Mac Catalyst half of the macOS SDK.
# It catches wrong APIs and concurrency errors; it does not replace a real iOS build.
set -euo pipefail
cd "$(dirname "$0")/.."
SDK="$(xcrun --show-sdk-path)"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
FLAGS=(-target arm64-apple-ios27.0-macabi -sdk "$SDK" -swift-version 6
  -Fsystem "$SDK/System/iOSSupport/System/Library/Frameworks" -I "$SDK/System/iOSSupport/usr/lib/swift")
swiftc "${FLAGS[@]}" -emit-module -parse-as-library -module-name CaptureCore \
  -emit-module-path "$OUT/CaptureCore.swiftmodule" Packages/CaptureCore/Sources/CaptureCore/*.swift
swiftc "${FLAGS[@]}" -emit-module -parse-as-library -module-name SyncCore -I "$OUT" \
  -emit-module-path "$OUT/SyncCore.swiftmodule" Packages/SyncCore/Sources/SyncCore/*.swift
# The @State macro plugin ships only with Xcode, so check a copy that uses the equivalent property wrapper.
cp -R App "$OUT/App"
print 'import SwiftUI\ntypealias StateWrapper = SwiftUI.State' > "$OUT/App/StateWrapper.swift"
sed -i '' 's/@State /@StateWrapper /' "$OUT"/App/UI/*.swift
swiftc "${FLAGS[@]}" -typecheck -parse-as-library -module-name Mic -I "$OUT" "$OUT"/App/**/*.swift
echo "Type check passed"
