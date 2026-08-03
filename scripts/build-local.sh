#!/bin/bash
# Build Vibe Notch locally (unsigned), ad-hoc sign inside-out, install to /Applications.
# For local testing only. Real releases use build.sh (Developer ID + notarization).
#
# Inside-out ad-hoc signing is required: `codesign --deep` does NOT reliably
# re-sign the embedded Sparkle.framework and its nested bundles, which leaves a
# Team ID mismatch that makes dyld abort at launch. We sign nested code first,
# then the framework, then the app.
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
DERIVED="$PROJECT_DIR/build/localapp"
APP="$DERIVED/Build/Products/Release/Vibe Notch.app"
DEST="/Applications/Vibe Notch.app"

cd "$PROJECT_DIR"

echo "=== Building (Release, unsigned) ==="
rm -rf "$DERIVED"
xcodebuild -project ClaudeIsland.xcodeproj -scheme ClaudeIsland \
    -configuration Release -derivedDataPath "$DERIVED" \
    CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
    ENABLE_HARDENED_RUNTIME=NO build 2>&1 | grep -iE "error:|BUILD SUCCEEDED|BUILD FAILED" || true

if [ ! -d "$APP" ]; then
    echo "ERROR: build product not found at $APP"
    exit 1
fi

echo "=== Ad-hoc signing (inside-out) ==="
SP="$APP/Contents/Frameworks/Sparkle.framework"
if [ -d "$SP" ]; then
    # Nested code first (deepest / helper bundles), then the framework itself.
    find "$SP" -type d \( -name "*.xpc" -o -name "*.app" \) -print0 | while IFS= read -r -d '' b; do
        codesign --force -s - "$b" >/dev/null 2>&1
    done
    find "$SP" -type f -name "Autoupdate" -print0 | while IFS= read -r -d '' f; do
        codesign --force -s - "$f" >/dev/null 2>&1
    done
    codesign --force -s - "$SP" >/dev/null 2>&1
fi
# Main app last (NOT --deep).
codesign --force -s - "$APP" >/dev/null 2>&1
codesign --verify --strict "$APP" && echo "signature OK"

echo "=== Installing to $DEST ==="
osascript -e 'quit app "Vibe Notch"' 2>/dev/null || true
sleep 1
pkill -f "Vibe Notch" 2>/dev/null || true
sleep 1
rm -rf "$DEST"
ditto "$APP" "$DEST"
xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true

echo "=== Launching ==="
open "$DEST"
sleep 2
pgrep -lf "Vibe Notch" || echo "WARNING: app not running after launch"
echo "Done."
