#!/usr/bin/env bash
# build.sh 1.0.0 - inline three.global.js (three.js r170, MIT, wrapped as a classic-script
# global) into template.html and write ../static/3d.html, served at /3d.html (go:embed).
# Run by ../deploy.sh before every deploy; safe to run any time.
set -euo pipefail
cd "$(dirname "$0")"
python3 - <<'PY'
three = open('three.global.js', encoding='utf-8').read()
tpl = open('template.html', encoding='utf-8').read()
assert '</script>' not in three
assert tpl.count('/*__THREE__*/') == 1
html = tpl.replace('/*__THREE__*/', three, 1)
import re
ext = re.findall(r'(?:src|href)=["\']https?://', html)
assert not ext, ext
open('../static/3d.html', 'w', encoding='utf-8').write(html)
print('wrote static/3d.html', len(html), 'bytes')
PY
