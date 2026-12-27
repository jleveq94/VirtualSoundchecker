#!/bin/bash
# Prints two words: the version number (1.2.0) and the label used in file names. They match for a release.
# Other builds are labelled with the last release, the commits since then and the commit: 1.2.0-3-gabc1234.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -n ${VERSION:-} ]]; then label=$VERSION
elif [[ ${GITHUB_REF:-} == refs/tags/v* ]]; then label=${GITHUB_REF#refs/tags/v}
else label=$(git describe --tags --match 'v*' 2>/dev/null || echo v0.0.0-dev); label=${label#v}; fi
[[ $label =~ ^([0-9]+)(\.([0-9]+))?(\.([0-9]+))?(-[0-9A-Za-z.-]+)?$ ]] || { echo "'$label' is not a version such as 1.2.0" >&2; exit 1; }
echo "${BASH_REMATCH[1]}.${BASH_REMATCH[3]:-0}.${BASH_REMATCH[5]:-0} $label"
