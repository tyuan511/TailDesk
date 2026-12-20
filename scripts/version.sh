#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
version="$(<"$ROOT/VERSION")"
num='(0|[1-9][0-9]*)'
pattern="^${num}[.]${num}[.]${num}(-(alpha|beta|rc)[.][1-9][0-9]*)?$"
if ! [[ "$version" =~ $pattern ]]; then
    echo "Expected X.Y.Z or X.Y.Z-{alpha,beta,rc}.N in VERSION" >&2
    exit 1
fi
if [[ $# -gt 0 && "$1" != "v$version" ]]; then
    echo "Tag must match VERSION (v$version)" >&2
    exit 1
fi
printf '%s\n' "$version"
