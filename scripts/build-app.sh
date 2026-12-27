#!/bin/bash
# Builds dist/Virtual Soundchecker.app for Apple silicon and Intel, and dist/VirtualSoundchecker-<version>.dmg and .zip.
#   VERSION=1.2.0  (default: from the git tag)
#   SIGN_IDENTITY="Developer ID Application: ..."  sign for distribution (default: ad hoc)
set -euo pipefail
cd "$(dirname "$0")/.."
read -r version label < <(scripts/version.sh)
[[ -n $label ]]
bins=()
for arch in arm64 x86_64; do
    swift build -c release --product VirtualSoundcheck --triple "$arch-apple-macosx13.0" --scratch-path ".build/$arch"
    bins+=("$(swift build -c release --triple "$arch-apple-macosx13.0" --scratch-path ".build/$arch" --show-bin-path)/VirtualSoundcheck")
done
app="dist/Virtual Soundchecker.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
lipo -create "${bins[@]}" -output "$app/Contents/MacOS/VirtualSoundcheck"
sed -e "s/VERSION/$version/" -e "s/BUILD/$(git rev-list --count HEAD 2>/dev/null || echo 1)/" scripts/Info.plist > "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist"
swift scripts/make-icon.swift .build/AppIcon.iconset
iconutil -c icns .build/AppIcon.iconset -o "$app/Contents/Resources/AppIcon.icns"
identity=${SIGN_IDENTITY:--}
opts=(--force --options runtime --entitlements scripts/entitlements.plist --sign "$identity")
[[ $identity != - ]] && opts+=(--timestamp)
codesign "${opts[@]}" "$app"
codesign --verify --strict "$app"
lipo -archs "$app/Contents/MacOS/VirtualSoundcheck"
rm -f dist/VirtualSoundchecker*.zip dist/VirtualSoundchecker*.dmg
ditto -c -k --keepParent "$app" "dist/VirtualSoundchecker-$label.zip"
stage=$(mktemp -d); cp -R "$app" "$stage/"; ln -s /Applications "$stage/Applications"
hdiutil create -quiet -volname "Virtual Soundchecker $version" -srcfolder "$stage" -format UDZO "dist/VirtualSoundchecker-$label.dmg"
rm -rf "$stage"
echo "Built $app $label"
