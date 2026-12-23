#!/usr/bin/env bash
set -euo pipefail

APP_PATH=""
if [[ "${1:-}" == "--app" ]]; then
    APP_PATH="${2:-build/Crucial.app}"
fi

echo "==> Validating docs/ assets, SEO files, and performance budgets"
python3 - <<'PY'
import json, os, re, sys, xml.etree.ElementTree as ET
from pathlib import Path

docs = Path("docs")
required = [
    "index.html",
    "404.html",
    "privacy.html",
    "robots.txt",
    "sitemap.xml",
    "ROLLBACK.md",
    "styles.css",
    "main.js",
    "brand-icon.png",
    "brand-icon.webp",
    "favicon.png",
    "video-poster.jpg",
]
for rel in required:
    p = docs / rel
    if not p.is_file():
        sys.exit(f"FAIL: missing required file {p}")

# XML syntax check on sitemap.xml
ET.parse(docs / "sitemap.xml")

# JSON-LD check in index.html
index_html = (docs / "index.html").read_text(encoding="utf-8")
ld_matches = re.findall(r'<script type="application/ld\+json">(.*?)</script>', index_html, re.S)
if not ld_matches:
    sys.exit("FAIL: missing application/ld+json block in docs/index.html")
for raw in ld_matches:
    data = json.loads(raw)
    if data.get("@type") != "SoftwareApplication":
        sys.exit(f"FAIL: unexpected JSON-LD @type {data.get('@type')}")

# Local asset reference check across HTML files
for html_name in ("index.html", "404.html", "privacy.html"):
    text = (docs / html_name).read_text(encoding="utf-8")
    for ref in re.findall(r'(?:src|href|srcset)="([^"]+)"', text):
        if ref.startswith(("http://", "https://", "#", "mailto:", "data:")):
            continue
        clean = ref.split("#", 1)[0].split("?", 1)[0]
        if not clean or clean in ("./", "/crucial/"):
            continue
        if clean.startswith("/crucial/"):
            target = docs / clean.removeprefix("/crucial/")
        else:
            target = docs / clean
        if not target.exists():
            sys.exit(f"FAIL: broken local reference '{ref}' in docs/{html_name}")

# Performance weight budgets
budgets = {
    docs / "brand-icon.png": 40 * 1024,
    docs / "brand-icon.webp": 20 * 1024,
    docs / "AppIcon.png": 40 * 1024,
    docs / "video-poster.jpg": 200 * 1024,
}
for p in sorted((docs / "screens").glob("*.webp")):
    budgets[p] = 250 * 1024

for path, limit in budgets.items():
    if not path.exists():
        sys.exit(f"FAIL: budgeted asset missing {path}")
    size = path.stat().st_size
    if size > limit:
        sys.exit(f"FAIL: {path} is {size} bytes (budget {limit} bytes)")
    print(f"OK asset budget: {path} ({size // 1024} KB / {limit // 1024} KB)")

print("OK: docs/ smoke checks passed.")
PY

if [[ -n "$APP_PATH" ]]; then
    echo "==> Verifying macOS bundle at $APP_PATH"
    test -x "$APP_PATH/Contents/MacOS/Crucial"
    codesign --verify --deep --strict "$APP_PATH"
    echo "OK: codesign verified."

    if [[ -x "$APP_PATH/Contents/Resources/bin/llama-cli" ]]; then
        VERSION_OUT="$("$APP_PATH/Contents/Resources/bin/llama-cli" --version 2>&1)"
        echo "OK: bundled llama-cli -> $(echo "$VERSION_OUT" | head -n 1)"
    else
        echo "WARN: bundled llama-cli not present in $APP_PATH"
    fi
fi
