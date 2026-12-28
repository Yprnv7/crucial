#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$DIR"

APP_PATH="$DIR/build/Crucial.app"
DIST_DIR="$DIR/dist"
DMG_NAME="Crucial-1.0.0-arm64.dmg"
DMG_PATH="$DIST_DIR/$DMG_NAME"
VOLUME_NAME="Crucial Installer"
SIGN_ID="${CODESIGN_IDENTITY:--}"

if [ ! -d "$APP_PATH" ]; then
    echo "Error: $APP_PATH does not exist. Run ./scripts/build_app.sh first."
    exit 1
fi

mkdir -p "$DIST_DIR"
rm -f "$DMG_PATH"

STAGING="$(mktemp -d "${TMPDIR:-/tmp}/crucial_dmg_staging.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT

echo "==> Staging Crucial.app and Applications shortcut..."
ditto "$APP_PATH" "$STAGING/Crucial.app"
find "$STAGING/Crucial.app/Contents/Resources/models" -type l -delete 2>/dev/null || true
xattr -cr "$STAGING/Crucial.app" || true
if [ -d "$STAGING/Crucial.app/Contents/Resources/bin" ]; then
    if [ "$SIGN_ID" = "-" ]; then
        find "$STAGING/Crucial.app/Contents/Resources/bin" -maxdepth 1 -type f \( -name "*.dylib" -o -name "llama-cli" \) -exec codesign --force --sign - {} \;
    else
        find "$STAGING/Crucial.app/Contents/Resources/bin" -maxdepth 1 -type f \( -name "*.dylib" -o -name "llama-cli" \) -exec codesign --force --options runtime --timestamp --sign "$SIGN_ID" {} \;
    fi
fi
if [ "$SIGN_ID" = "-" ]; then
    codesign --force --sign - "$STAGING/Crucial.app"
else
    codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$STAGING/Crucial.app"
fi
codesign --verify --deep --strict "$STAGING/Crucial.app"
ln -s /Applications "$STAGING/Applications"

if [ "$SIGN_ID" = "-" ]; then
    cat << 'EOF' > "$STAGING/Install Crucial (Ad-Hoc Build).command"
#!/usr/bin/env bash
DIR="$(cd "$(dirname "$0")" && pwd)"
echo "==> Stopping any running Crucial instance..."
pkill -x Crucial 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do
    if ! pgrep -x Crucial >/dev/null 2>&1; then break; fi
    sleep 0.2
done
echo "==> Installing Crucial to /Applications..."
rm -rf /Applications/Crucial.app
ditto "$DIR/Crucial.app" /Applications/Crucial.app
echo "==> Clearing quarantine attribute for unsigned local build..."
xattr -cr /Applications/Crucial.app
echo "==> Launching Crucial..."
open /Applications/Crucial.app
exit 0
EOF
    chmod +x "$STAGING/Install Crucial (Ad-Hoc Build).command"
fi

cat << 'EOF' > "$STAGING/INSTALL_INSTRUCTIONS.txt"
Crucial for macOS - Installation Guide
======================================

1. Drag Crucial.app to the Applications folder shortcut.
2. Open Crucial from Applications.

For ad-hoc (non-notarized) local builds, macOS may show a Gatekeeper warning:
- Right-click (or Control-click) Crucial in Applications and choose "Open", or
- Open System Settings -> Privacy & Security -> Security -> "Open Anyway".
EOF

echo "==> Building compressed DMG..."
hdiutil create \
    -volname "$VOLUME_NAME" \
    -srcfolder "$STAGING" \
    -ov \
    -format UDZO \
    "$DMG_PATH"

rm -rf "$STAGING"

echo "==> DMG successfully created at: $DMG_PATH"
ls -lh "$DMG_PATH"
