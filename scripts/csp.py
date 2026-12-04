#!/usr/bin/env python3
"""Refresh the inline-script hashes in the GitHub Pages CSP."""
import argparse
import base64
import hashlib
from pathlib import Path
import re

root = Path(__file__).resolve().parents[1]
cdn = "https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2.117.3/dist/umd/supabase.js"
integrity = "sha384-BWcjm9OdFth9TbhCxZPdm+gAOUMAzQy9nmTs12ioXdCcbVnJaPMn+fMUoQCLt60R"
supabase = "https://zdrtfhnppwvoxnphfnkg.supabase.co"
meta_pattern = r'  <meta http-equiv="Content-Security-Policy" content="[^"]*">\n'
args = argparse.ArgumentParser(description=__doc__)
args.add_argument("--check", action="store_true")
check = args.parse_args().check
stale = []

for path in sorted(root.glob("*.html")):
    current = path.read_text()
    html = re.sub(meta_pattern, "", current)
    hashes = [
        "'sha256-" + base64.b64encode(hashlib.sha256(body.encode()).digest()).decode() + "'"
        for attributes, body in re.findall(r"<script\b([^>]*)>(.*?)</script>", html, re.DOTALL)
        if not re.search(r"\bsrc\s*=", attributes)
    ]
    script_sources = ["'self'", *hashes]
    if cdn in html:
        script_sources.append(cdn)
        # defer se conserva: así el SDK no bloquea el primer pintado (LCP).
        html = re.sub(
            rf'<script src="{re.escape(cdn)}"[^>]*>',
            lambda tag: f'<script src="{cdn}"{" defer" if " defer" in tag[0] else ""} integrity="{integrity}" crossorigin="anonymous">',
            html,
        )
    directives = (
        "default-src 'none'; base-uri 'none'; object-src 'none'; form-action 'self'; "
        f"script-src {' '.join(script_sources)}; "
        "style-src 'self' 'unsafe-inline'; "
        "font-src 'self'; "
        f"img-src 'self' data: blob: {supabase}; connect-src 'self' {supabase}; manifest-src 'self'"
    )
    html, count = re.subn(
        r'(<meta charset="[^"]+">\n)',
        rf'\1  <meta http-equiv="Content-Security-Policy" content="{directives}">\n',
        html,
        count=1,
    )
    if count != 1:
        raise SystemExit(f"Falta meta charset en {path.name}")
    if current != html:
        stale.append(path.name)
        if not check:
            path.write_text(html)

if check and stale:
    raise SystemExit(f"CSP desactualizada en {', '.join(stale)}. Ejecutá python3 scripts/csp.py.")
