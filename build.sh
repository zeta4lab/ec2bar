#!/bin/zsh
# Build ec2bar.app + ec2bar CLI release bundle (optionally install to /Applications & ~/.local/bin with --install).
set -euo pipefail
cd "${0:A:h}"

INSTALL=false
CLI_ONLY=false
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=true ;;
    --cli-only) CLI_ONLY=true ;;
    -h|--help)
      echo "Usage: ./build.sh [--install] [--cli-only]"
      echo "  --install           Install /Applications/ec2bar.app and symlink CLI to CLI_INSTALL_DIR/ec2bar"
      echo "  --cli-only          Build only the ec2bar-cli binary"
      echo "Env vars:"
      echo "  CLI_INSTALL_DIR     CLI install dir (default: \$HOME/.local/bin)"
      echo "  SIGN_IDENTITY       codesign identity (default: '-' ad-hoc)"
      echo "  BUNDLE_ID           CFBundleIdentifier (default: net.zeta4.ec2bar)"
      echo "  APP_VERSION         CFBundleShortVersionString (default: 0.3.1)"
      exit 0
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      exit 1
      ;;
  esac
done

CLI_INSTALL_DIR="${CLI_INSTALL_DIR:-$HOME/.local/bin}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
BUNDLE_ID="${BUNDLE_ID:-net.zeta4.ec2bar}"
APP_VERSION="${APP_VERSION:-0.3.1}"
APP_BUILD="${APP_BUILD:-1}"

if [[ "$CLI_ONLY" == "true" ]]; then
  swift build -c release --product ec2bar-cli
  mkdir -p build
  cp .build/release/ec2bar-cli build/ec2bar
  codesign --force --sign "$SIGN_IDENTITY" build/ec2bar
  echo "built CLI: build/ec2bar (signed with: $SIGN_IDENTITY)"
  if [[ "$INSTALL" == "true" ]]; then
    mkdir -p "$CLI_INSTALL_DIR"
    cp build/ec2bar "$CLI_INSTALL_DIR/ec2bar"
    echo "installed CLI: $CLI_INSTALL_DIR/ec2bar"
  fi
  exit 0
fi

swift build -c release

APP="build/ec2bar.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/EC2Bar "$APP/Contents/MacOS/ec2bar"
cp .build/release/ec2bar-cli "$APP/Contents/MacOS/ec2bar-cli"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleName</key><string>ec2bar</string>
  <key>CFBundleDisplayName</key><string>ec2bar</string>
  <key>CFBundleExecutable</key><string>ec2bar</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${APP_VERSION}</string>
  <key>CFBundleVersion</key><string>${APP_BUILD}</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>ec2bar needs permission to open Terminal and run your SSH command.</string>
</dict>
</plist>
PLIST

codesign --force --sign "$SIGN_IDENTITY" "$APP/Contents/MacOS/ec2bar-cli"
codesign --force --sign "$SIGN_IDENTITY" "$APP"
echo "built: $APP (signed with: $SIGN_IDENTITY)"

if [[ "$INSTALL" == "true" ]]; then
  ditto "$APP" /Applications/ec2bar.app
  mkdir -p "$CLI_INSTALL_DIR"
  ln -sf /Applications/ec2bar.app/Contents/MacOS/ec2bar-cli "$CLI_INSTALL_DIR/ec2bar"
  echo "installed app: /Applications/ec2bar.app"
  echo "installed CLI: $CLI_INSTALL_DIR/ec2bar -> /Applications/ec2bar.app/Contents/MacOS/ec2bar-cli"
fi
