#!/bin/sh
# Builds build/TurnBackTime.app, with the command-line tool inside it.
#
# To sign it with your own certificate, set SIGN_IDENTITY or put the certificate's name or
# hash in .signing-identity. Without one, macOS asks for permissions again after every build.
#
# Or, without a keychain, set SIGN_P12 and SIGN_P12_PASSWORD to the certificate's file and a file
# with its password. That needs rcodesign (https://github.com/indygreg/apple-platform-rs), or
# RCODESIGN with its path. macOS only lets codesign use a key in a keychain while its user is logged
# in, which the user that builds the releases never is.
#
# For a release: VERSION, BUILD_NUMBER (updates go by this one), UNIVERSAL=1 for Intel Macs too, and
# TIMESTAMP=1, which Apple needs to notarize it.
set -eu
cd "$(dirname "$0")/.."
identity="${SIGN_IDENTITY:-$(cat .signing-identity 2>/dev/null || echo -)}"
version="${VERSION:-0.1}"
number="${BUILD_NUMBER:-1}"
if [ "${UNIVERSAL:-0}" = 1 ]; then set -- --arch arm64 --arch x86_64; else set --; fi

swift build -c release "$@" --product TurnBackTimeApp
swift build -c release "$@" --product turnback
bin="$(swift build -c release "$@" --show-bin-path)"

app=build/TurnBackTime.app
# An app that is open while its files are replaced can still save keys in the Keychain, but not
# read them back. So the old one is moved away, and deleted by the next build.
rm -rf build/previous
if [ -d "$app" ]; then mkdir -p build/previous && mv "$app" build/previous/; fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources" "$app/Contents/Frameworks"
cp "$bin/TurnBackTimeApp" "$app/Contents/MacOS/TurnBackTime"
cp "$bin/turnback" "$app/Contents/Helpers/turnback"
cp Resources/AppIcon.icns "$app/Contents/Resources/"
licenses="$app/Contents/Resources/Licenses"
mkdir -p "$licenses"
cp LICENSE "$licenses/TurnBackTime.txt"
cp .build/checkouts/Sparkle/LICENSE "$licenses/Sparkle.txt"
cp .build/checkouts/zstd/LICENSE "$licenses/Zstandard.txt"
cp .build/checkouts/swift-argument-parser/LICENSE.txt "$licenses/SwiftArgumentParser.txt"
ditto "$bin/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.larspehrsson.turnbacktime</string>
  <key>CFBundleName</key><string>TurnBackTime</string>
  <key>CFBundleExecutable</key><string>TurnBackTime</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$number</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>SUFeedURL</key><string>https://github.com/larspehrsson/TurnBackTime/releases/download/latest/appcast.xml</string>
  <key>SUPublicEDKey</key><string>mkXG20bzSx1pB7USozTAj0egmfQWV3MwAXqmMKqUejU=</string>
  <key>SUVerifyUpdateBeforeExtraction</key><true/>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSServices</key><array>
  <dict>
    <key>NSMessage</key><string>restoreFiles</string>
    <key>NSPortName</key><string>TurnBackTime</string>
    <key>NSMenuItem</key><dict><key>default</key><string>Restore with TurnBackTime…</string></dict>
    <key>NSSendFileTypes</key><array><string>public.item</string></array>
    <key>NSRequiredContext</key><dict/>
  </dict>
  <dict>
    <key>NSMessage</key><string>backUpFiles</string>
    <key>NSPortName</key><string>TurnBackTime</string>
    <key>NSMenuItem</key><dict><key>default</key><string>Back Up Now with TurnBackTime</string></dict>
    <key>NSSendFileTypes</key><array><string>public.item</string></array>
    <key>NSRequiredContext</key><dict/>
  </dict>
  </array>
  <key>UTExportedTypeDeclarations</key><array><dict>
    <key>UTTypeIdentifier</key><string>com.larspehrsson.turnbacktime.backup</string>
    <key>UTTypeDescription</key><string>TurnBackTime backup</string>
    <key>UTTypeConformsTo</key><array><string>com.apple.package</string></array>
    <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>turnbacktime</string></array></dict>
  </dict></array>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeName</key><string>TurnBackTime backup</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSTypeIsPackage</key><true/>
    <key>LSItemContentTypes</key><array><string>com.larspehrsson.turnbacktime.backup</string></array>
  </dict></array>
</dict></plist>
PLIST
mkdir -p "$app/Contents/Library/LaunchAgents"
cat > "$app/Contents/Library/LaunchAgents/com.larspehrsson.turnbacktime.schedule.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.larspehrsson.turnbacktime.schedule</string>
  <key>BundleProgram</key><string>Contents/MacOS/TurnBackTime</string>
  <key>ProgramArguments</key><array><string>TurnBackTime</string><string>--scheduled</string></array>
  <key>AssociatedBundleIdentifiers</key><string>com.larspehrsson.turnbacktime</string>
  <key>StartInterval</key><integer>300</integer>
  <key>RunAtLoad</key><true/>
  <key>Nice</key><integer>5</integer>
</dict></plist>
PLIST

if [ -n "${SIGN_P12:-}" ]; then
  # rcodesign would keep the entitlements of Sparkle's own signatures, which codesign doesn't below.
  for part in Autoupdate Updater.app XPCServices/Installer.xpc; do
    codesign --remove-signature "$app/Contents/Frameworks/Sparkle.framework/Versions/B/$part"
  done
  # Everything inside the app too. The tool gets the same identifier as the app, see below.
  "${RCODESIGN:-rcodesign}" sign --p12-file "$SIGN_P12" --p12-password-file "$SIGN_P12_PASSWORD" --for-notarization \
    --binary-identifier Contents/Helpers/turnback:com.larspehrsson.turnbacktime "$app"
  codesign --verify --deep --strict "$app"
  echo "Built $app, version $version ($number)"
  exit
fi

# Without a certificate, the app couldn't load its own framework with the hardened runtime.
if [ "$identity" = - ]; then runtime=""; else runtime="--options runtime"; fi
if [ "${TIMESTAMP:-0}" = 1 ]; then timestamp="--timestamp"; else timestamp="--timestamp=none"; fi
sign() { codesign --force $runtime $timestamp -s "$identity" "$@"; }

# From the inside out.
sparkle="$app/Contents/Frameworks/Sparkle.framework"
sign "$sparkle/Versions/B/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$sparkle/Versions/B/XPCServices/Downloader.xpc"
sign "$sparkle/Versions/B/Autoupdate"
sign "$sparkle/Versions/B/Updater.app"
sign "$sparkle"
# The same identifier as the app, so that macOS lets the tool use the keys that the app saved.
sign --identifier com.larspehrsson.turnbacktime "$app/Contents/Helpers/turnback"
sign "$app"
codesign --verify --deep --strict "$app"
echo "Built $app, version $version ($number)"
