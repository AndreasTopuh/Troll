#!/bin/zsh
# Typechecks the whole app with Xcode's own Swift settings, against the package
# frameworks only: since 2026-12-22 Troll has no Swift packages (Sparkle and
# PostHog were Clicky leftovers), so no Xcode build is needed. No app is built,
# so the app's permissions (camera, microphone, accessibility) are not touched.
# Prints "errors: 0" when everything compiles.
PROJECT_DIRECTORY="${0:A:h:h:h}"
cd "$PROJECT_DIRECTORY/leanring-buddy" || exit 2
OUTPUT=$(xcrun swiftc -typecheck -swift-version 5 -target arm64-apple-macos14.2 -default-isolation MainActor -enable-upcoming-feature NonisolatedNonsendingByDefault -enable-upcoming-feature InferIsolatedConformances -enable-upcoming-feature InferSendableFromCaptures -enable-upcoming-feature DisableOutwardActorInference -enable-upcoming-feature GlobalActorIsolatedTypesUsability -enable-upcoming-feature MemberImportVisibility $(find . -name "*.swift" -not -path "*/.build/*") 2>&1)
echo "$OUTPUT" | grep -E ": error:" -A3 | head -40
echo "errors: $(echo "$OUTPUT" | grep -c ': error:')"
