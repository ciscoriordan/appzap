#!/bin/bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
    echo "Usage: $0 SPARKLE_TOOL_DIRECTORY" >&2
    exit 2
fi
sparkle_tools="$(cd "$1" && pwd)"
cd "$(dirname "$0")/.."

team_id="${APPZAP_DEVELOPMENT_TEAM:-RJB472R448}"
key_account="com.motomatic.AppZap"
if [[ -n "${APPZAP_NOTARY_PROFILE:-}" ]]; then
    notary_auth=(--keychain-profile "$APPZAP_NOTARY_PROFILE")
else
    notary_auth=(--key "${ASC_KEY_PATH:?Set ASC_KEY_PATH or APPZAP_NOTARY_PROFILE}"
        --key-id "${ASC_KEY_ID:?Set ASC_KEY_ID}"
        --issuer "${ASC_ISSUER_ID:?Set ASC_ISSUER_ID}")
fi
public_key="$("$sparkle_tools/generate_keys" --account "$key_account" -p)"

mkdir -p build
stage="$(mktemp -d "$PWD/build/direct-release.XXXXXX")"
echo "Staging AppZap in $stage"
xcodebuild -project AppZap.xcodeproj -scheme AppZap -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath build/direct-release-build \
    -clonedSourcePackagesDirPath build/sparkle-packages \
    -archivePath "$stage/AppZap.xcarchive" -quiet archive \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY='Developer ID Application' \
    "DEVELOPMENT_TEAM=$team_id"

export_options="$stage/ExportOptions.plist"
plutil -create xml1 "$export_options"
plutil -insert method -string developer-id "$export_options"
plutil -insert destination -string export "$export_options"
plutil -insert signingStyle -string manual "$export_options"
plutil -insert teamID -string "$team_id" "$export_options"
xcodebuild -exportArchive -archivePath "$stage/AppZap.xcarchive" \
    -exportPath "$stage/export" -exportOptionsPlist "$export_options"

app="$stage/export/AppZap.app"
info="$app/Contents/Info.plist"
if [[ "$(plutil -extract SUPublicEDKey raw "$info")" != "$public_key" ]]; then
    echo "The release's update key does not match the AppZap key in the Keychain." >&2
    exit 1
fi
feed_url="$(plutil -extract SUFeedURL raw "$info")"
if [[ "$feed_url" != https://*/appcast.xml ]]; then
    echo "The release must specify an HTTPS URL ending in /appcast.xml." >&2
    exit 1
fi
version="$(plutil -extract CFBundleShortVersionString raw "$info")"
build_number="$(plutil -extract CFBundleVersion raw "$info")"
if [[ "$(lipo -archs "$app/Contents/MacOS/AppZap")" != arm64 ]]; then
    echo "The release must contain a single arm64 application executable." >&2
    exit 1
fi
codesign --verify --deep --strict "$app"

ditto -c -k --sequesterRsrc --keepParent "$app" "$stage/AppZap-notary.zip"
xcrun notarytool submit "$stage/AppZap-notary.zip" "${notary_auth[@]}" \
    --wait --output-format json | tee "$stage/notarization.json"
[[ "$(plutil -extract status raw "$stage/notarization.json")" == Accepted ]]
xcrun stapler staple "$app"
xcrun stapler validate "$app"
codesign --verify --deep --strict "$app"

updates="$stage/updates"
mkdir "$updates"
archive="$updates/AppZap-$version-$build_number.zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$archive"
"$sparkle_tools/generate_appcast" --account "$key_account" \
    --download-url-prefix "${feed_url%/*}/" "$updates"

appcast="$updates/appcast.xml"
enclosure='/rss/channel/item/enclosure'
signature="$(xmllint --xpath "string($enclosure/@*[local-name()='edSignature'])" "$appcast")"
expected_url="${feed_url%/*}/${archive##*/}"
[[ "$(xmllint --xpath "string($enclosure/@url)" "$appcast")" == "$expected_url" ]]
"$sparkle_tools/sign_update" --account "$key_account" --verify "$archive" "$signature"
"$sparkle_tools/sign_update" --account "$key_account" --verify "$appcast"
echo "Release files are ready in $updates"
