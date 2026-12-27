#!/bin/bash
# Packs the Companion module as companion/VirtualSoundchecker-Companion-<version>.tgz. Run npm ci in companion first.
set -euo pipefail
cd "$(dirname "$0")/.."
read -r version label < <(scripts/version.sh)
[[ -n $label ]]
cd companion
keep=$(mktemp -d); cp package.json companion/manifest.json "$keep/"
trap 'cp "$keep/package.json" package.json; cp "$keep/manifest.json" companion/manifest.json; rm -rf "$keep"' EXIT
for f in package.json companion/manifest.json; do
  sed -E "s/^(	\"version\": )\"[^\"]*\"/\1\"$version\"/" "$f" > "$keep/new"; cat "$keep/new" > "$f"
done
rm -f ./*.tgz
npm run package
mv ./*.tgz "VirtualSoundchecker-Companion-$label.tgz"
