#!/bin/sh
# Makes dist/TurnBackTime-<version>.zip, for updates, and .dmg, for installing, from
# build/TurnBackTime.app.
#
# Apple notarizes both when NOTARY_KEY_PATH, NOTARY_KEY_ID and NOTARY_ISSUER are set (a key from App
# Store Connect), or NOTARY_PROFILE (made with: xcrun notarytool store-credentials).
#
# With SIGN_P12 (see build-app.sh) the .dmg itself isn't signed, because macOS doesn't accept
# rcodesign's signatures on those. It is notarized all the same, and the app in it is signed.
set -eu
cd "$(dirname "$0")/.."
app=build/TurnBackTime.app
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")"
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT

if [ -n "${NOTARY_PROFILE:-}" ]; then set -- --keychain-profile "$NOTARY_PROFILE"
elif [ -n "${NOTARY_KEY_PATH:-}" ]; then set -- --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER"
else set --; fi

notarize() {
  file="$1"; shift
  xcrun notarytool submit "$file" "$@" --wait --timeout 20m --output-format json > "$temp/answer.json" || true
  cat "$temp/answer.json"; echo
  if [ "$(plutil -extract status raw -o - "$temp/answer.json" 2>/dev/null)" != Accepted ]; then
    id="$(plutil -extract id raw -o - "$temp/answer.json" 2>/dev/null)" && xcrun notarytool log "$id" "$@" || true
    echo "Apple didn't notarize $file" >&2
    exit 1
  fi
}

rm -rf dist
mkdir dist
if [ $# -gt 0 ]; then
  ditto -c -k --sequesterRsrc --keepParent "$app" "$temp/app.zip"
  notarize "$temp/app.zip" "$@"
  xcrun stapler staple "$app"
fi
ditto -c -k --sequesterRsrc --keepParent "$app" "dist/TurnBackTime-$version.zip"

mkdir "$temp/dmg"
ditto "$app" "$temp/dmg/TurnBackTime.app"
ln -s /Applications "$temp/dmg/Applications"
dmg="dist/TurnBackTime-$version.dmg"
# Something else, such as Spotlight, sometimes holds on to the new disk image. On a busy Mac that can take a while.
end=$(($(date +%s) + 120))
while true; do
  rm -f "$dmg"
  if diskutil image create from -h > /dev/null 2>&1; then
    # What replaces hdiutil on newer versions of macOS.
    if diskutil image create from --format UDZO --volumeName TurnBackTime "$temp/dmg" "$dmg" > "$temp/log" 2>&1; then break; fi
  elif hdiutil create -quiet -volname TurnBackTime -srcfolder "$temp/dmg" -ov -format UDZO "$dmg" > "$temp/log" 2>&1; then break; fi
  [ "$(date +%s)" -lt "$end" ] || { cat "$temp/log" >&2; exit 1; }
  echo "macOS is still busy with the new disk image. Trying again"
  sleep 10
done
if [ $# -gt 0 ]; then
  if [ -z "${SIGN_P12:-}" ]; then codesign --force --timestamp -s "$SIGN_IDENTITY" "$dmg"; fi
  notarize "$dmg" "$@"
  xcrun stapler staple "$dmg"
fi
ls -l dist
