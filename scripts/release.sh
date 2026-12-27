#!/bin/bash
# Publishes a tag on GitHub with a title, notes and files: release.sh v1.2.0 <file>...
# The release may already exist, if it was published on the website. A title or notes typed there are kept.
set -euo pipefail
tag=$1; shift
cd "$(dirname "$0")/.."
notes=$(mktemp)
title=$(python3 scripts/release-notes.py "$tag" "$notes")
if gh release view "$tag" >/dev/null 2>&1; then
  has_title=$(gh release view "$tag" --json name --jq .name)
  has_notes=$(gh release view "$tag" --json body --jq .body)
  if [[ -z $has_title || $has_title == "$tag" ]]; then gh release edit "$tag" --title "$title"; fi
  if [[ -z $has_notes ]]; then gh release edit "$tag" --notes-file "$notes"; fi
else
  gh release create "$tag" --title "$title" --notes-file "$notes"
fi
gh release upload "$tag" "$@" --clobber
