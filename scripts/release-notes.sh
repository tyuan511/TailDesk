#!/usr/bin/env bash
# Validate the two reviewed source files and render one GitHub Release body.
set -euo pipefail
cd "$(dirname "$0")/.."
version="$(scripts/version.sh "$@")"
dir="docs/release/v$version"
for locale in en zh-CN; do
    file="$dir/$locale.md"
    [[ -s "$file" && ! -L "$file" ]] || { echo "Missing $file" >&2; exit 1; }
    grep -Fq "TailDesk-$version-macOS-arm64.zip" "$file" || { echo "Wrong asset in $file" >&2; exit 1; }
    if grep -Eq 'TODO|FIXME|TBD|待填写|待补充' "$file"; then
        echo "Incomplete notes: $file" >&2
        exit 1
    fi
done
grep -qx '## English' "$dir/en.md"
grep -qx '## 简体中文' "$dir/zh-CN.md"
python3 - "$dir" <<'PY'
from pathlib import Path
import re, sys
root = Path(sys.argv[1])
for name, pattern in [('en', r'[a-zA-Z]{3,}'), ('zh-CN', r'[\u4e00-\u9fff]{2,}')]:
    body = (root / (name + '.md')).read_text(encoding='utf-8').partition('\n')[2]
    if not re.search(pattern, body):
        sys.exit(f'Missing {name} body')
PY
cat "$dir/en.md"
printf '\n---\n\n'
cat "$dir/zh-CN.md"
