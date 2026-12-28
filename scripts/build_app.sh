#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$DIR"
SIGN_ID="${CODESIGN_IDENTITY:--}"

echo "==> Building Crucial in release mode..."
swift build -c release

APP_NAME="Crucial.app"
APP_DIR="$DIR/build/$APP_NAME"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "==> Packaging $APP_NAME..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR"
mkdir -p "$RESOURCES_DIR"

# Copy compiled executable
cp ".build/release/Crucial" "$MACOS_DIR/Crucial"
chmod +x "$MACOS_DIR/Crucial"

# Copy AppIcon.icns if available
if [ -f "$DIR/resources/AppIcon.icns" ]; then
    cp "$DIR/resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
fi

# Copy embedded llama-cli binary and its required @rpath dylibs (preserving internal relative symlinks)
mkdir -p "$RESOURCES_DIR/bin"
LLAMA_DIR="$DIR/bin/llama-b12633"
if [ -f "$LLAMA_DIR/llama-cli" ]; then
    cp "$LLAMA_DIR/llama-cli" "$RESOURCES_DIR/bin/llama-cli"
    chmod +x "$RESOURCES_DIR/bin/llama-cli"
    for lib in \
        libllama-cli-impl.dylib \
        libllama-server-impl.dylib \
        libmtmd.1.dylib \
        libllama-common.1.dylib \
        libllama.1.dylib \
        libggml.1.dylib \
        libggml-cpu.1.dylib \
        libggml-blas.1.dylib \
        libggml-metal.1.dylib \
        libggml-rpc.1.dylib \
        libggml-base.1.dylib
    do
        src_lib="$LLAMA_DIR/$lib"
        if [ -e "$src_lib" ]; then
            if [ -L "$src_lib" ]; then
                target="$(readlink "$src_lib")"
                cp -f "$LLAMA_DIR/$target" "$RESOURCES_DIR/bin/$target"
                chmod +x "$RESOURCES_DIR/bin/$target"
                ln -sf "$target" "$RESOURCES_DIR/bin/$lib"
            else
                cp -f "$src_lib" "$RESOURCES_DIR/bin/$lib"
                chmod +x "$RESOURCES_DIR/bin/$lib"
            fi
        fi
    done
fi

# Never embed external absolute symlinks inside Crucial.app (breaks codesign --verify --deep --strict).
# Keep the optional 807 MB GGUF model outside the bundle in Application Support/Crucial/models/.
mkdir -p "$RESOURCES_DIR/models"

# Create Info.plist
cat << 'EOF' > "$CONTENTS_DIR/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>Crucial</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.crucial.cleaner</string>
    <key>CFBundleName</key>
    <string>Crucial</string>
    <key>CFBundleDisplayName</key>
    <string>Crucial</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <false/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSDesktopFolderUsageDescription</key>
    <string>Crucial needs access to scan and clean idle developer caches, build artifacts, and junk files on your Desktop.</string>
    <key>NSDocumentsFolderUsageDescription</key>
    <string>Crucial needs access to scan and clean idle project caches, node_modules, and build artifacts in Documents.</string>
    <key>NSDownloadsFolderUsageDescription</key>
    <string>Crucial needs access to identify large, idle installer images (DMGs, PKGs, ZIPs) in your Downloads folder.</string>
    <key>NSSystemAdministrationUsageDescription</key>
    <string>Crucial needs administrative access to inspect system caches, Xcode DerivedData, and orphaned application residue.</string>
    <key>NSFullDiskAccessUsageDescription</key>
    <string>Crucial requires Full Disk Access to scan all junk categories, DerivedData, and orphaned application residue without prompting repeatedly.</string>
</dict>
</plist>
EOF

echo "==> Stripping quarantine attributes & code-signing Crucial.app..."
xattr -cr "$APP_DIR" || true
# Sign bundled dylibs and helper binaries inside-out before signing the outer app bundle
if [ -d "$RESOURCES_DIR/bin" ]; then
    if [ "$SIGN_ID" = "-" ]; then
        find "$RESOURCES_DIR/bin" -maxdepth 1 -type f \( -name "*.dylib" -o -name "llama-cli" \) -exec codesign --force --sign - {} \;
    else
        find "$RESOURCES_DIR/bin" -maxdepth 1 -type f \( -name "*.dylib" -o -name "llama-cli" \) -exec codesign --force --options runtime --timestamp --sign "$SIGN_ID" {} \;
    fi
fi
if [ "$SIGN_ID" = "-" ]; then
    codesign --force --sign - "$APP_DIR"
else
    codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$APP_DIR"
fi
codesign --verify --deep --strict "$APP_DIR"

echo "==> Done! App bundle created at: $APP_DIR"
if [ -w "/Applications" ]; then
    echo "==> Installing to /Applications/Crucial.app..."
    pkill -x Crucial 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        if ! pgrep -x Crucial >/dev/null 2>&1; then
            break
        fi
        sleep 0.2
    done
    rm -rf "/Applications/$APP_NAME"
    ditto "$APP_DIR" "/Applications/$APP_NAME"
    xattr -cr "/Applications/$APP_NAME" || true
    codesign --verify --deep --strict "/Applications/$APP_NAME"
fi

# Provision local GGUF model into Application Support (if present in repo checkout)
APP_SUPPORT_MODELS="$HOME/Library/Application Support/Crucial/models"
SRC_MODEL="$DIR/models/llama-3.2-1b-instruct-q4_k_m.gguf"
if [ -f "$SRC_MODEL" ]; then
    mkdir -p "$APP_SUPPORT_MODELS"
    if [ ! -f "$APP_SUPPORT_MODELS/llama-3.2-1b-instruct-q4_k_m.gguf" ]; then
        echo "==> Installing local Llama model to $APP_SUPPORT_MODELS..."
        cp "$SRC_MODEL" "$APP_SUPPORT_MODELS/llama-3.2-1b-instruct-q4_k_m.gguf"
    fi
fi
echo "You can run it with: open -a Crucial"
