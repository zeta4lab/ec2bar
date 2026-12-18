#!/bin/zsh
# Build ec2bar.app release bundle (optionally install to /Applications with --install).
set -euo pipefail
cd "${0:A:h}"

INSTALL=false
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=true ;;
    -h|--help)
      echo "Usage: ./build.sh [--install]"
      echo "  --install           Copy build/ec2bar.app to /Applications/ec2bar.app"
      echo "Env vars:"
      echo "  SIGN_IDENTITY       codesign identity (default: '-' ad-hoc)"
      echo "  BUNDLE_ID           CFBundleIdentifier (default: net.zeta4.ec2bar)"
      echo "  APP_VERSION         CFBundleShortVersionString (default: 0.1.0)"
      exit 0
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      exit 1
      ;;
  esac
done

SIGN_IDENTITY="${SIGN_IDENTITY:--}"
BUNDLE_ID="${BUNDLE_ID:-net.zeta4.ec2bar}"
APP_VERSION="${APP_VERSION:-0.1.0}"
APP_BUILD="${APP_BUILD:-1}"

swift build -c release

APP="build/ec2bar.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/EC2Bar "$APP/Contents/MacOS/ec2bar"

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

codesign --force --sign "$SIGN_IDENTITY" "$APP"
echo "built: $APP (signed with: $SIGN_IDENTITY)"

if [[ "$INSTALL" == "true" ]]; then
  ditto "$APP" /Applications/ec2bar.app
  echo "installed: /Applications/ec2bar.app"
fi
