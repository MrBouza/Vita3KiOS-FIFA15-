#!/usr/bin/env python3
"""Puts the website together: every page in site/pages gets the shared header and footer.

A page starts with a comment that names it:
    <!-- title: Install | description: How to install Hinoki | nav: install -->
Usage: build_site.py OUTPUT_DIR   (copies site/assets and site/data along)
"""

import html
import os
import re
import shutil
import sys

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
SITE = os.path.join(ROOT, "site")
BASE_URL = "https://oledz-i.github.io/Hinoki/"

NAV = [
    ("install", "install.html", "Install"),
    ("guide", "guide.html", "Guide"),
    ("compat", "compat.html", "Compatibility"),
    ("releases", "releases.html", "Releases"),
    ("faq", "faq.html", "FAQ"),
]

HEAD = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<title>{title}</title>
<meta name="description" content="{description}">
<meta name="theme-color" content="#16241d">
<link rel="icon" href="assets/img/mark.svg" type="image/svg+xml">
<link rel="apple-touch-icon" href="assets/img/icon-180.png">
<link rel="canonical" href="{canonical}">
<meta property="og:type" content="website">
<meta property="og:title" content="{title}">
<meta property="og:description" content="{description}">
<meta property="og:image" content="{base}assets/img/hero.jpg">
<meta name="twitter:card" content="summary_large_image">
<link rel="preconnect" href="https://fonts.googleapis.com">
<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
<link href="https://fonts.googleapis.com/css2?family=Shippori+Mincho:wght@500;700;800&family=Zen+Kaku+Gothic+New:wght@400;500;700&display=swap" rel="stylesheet">
<link rel="stylesheet" href="assets/site.css">
</head>
<body>
<a class="skip" href="#main">Skip to content</a>
<header class="site-header">
  <div class="wrap">
    <a class="brand" href="./"><img src="assets/img/icon-180.png" alt="" width="30" height="30">Hinoki</a>
    <button class="menu-button" aria-expanded="false" aria-controls="nav">Menu</button>
    <nav class="nav" id="nav" aria-label="Main">
{nav}
      <a class="button primary" href="{releases_latest}" data-release="ipa">Download</a>
    </nav>
  </div>
</header>
<main id="main">
"""

FOOT = """</main>
<footer class="site-footer">
  <div class="wrap">
    <div class="about">
      <a class="brand" href="./"><img src="assets/img/icon-180.png" alt="" width="30" height="30">Hinoki</a>
      <p>PS Vita and Nintendo 3DS emulation for iPhone and iPad, built on Vita3K and Azahar. Free and open source under the GPL.</p>
      <p class="small">Hinoki isn't affiliated with Sony or Nintendo. Play games you own.</p>
    </div>
    <div>
      <h2>Hinoki</h2>
      <ul>
        <li><a href="install.html">Install</a></li>
        <li><a href="guide.html">Guide</a></li>
        <li><a href="compat.html">Compatibility</a></li>
        <li><a href="report.html">Report a game</a></li>
        <li><a href="releases.html">Releases</a></li>
        <li><a href="faq.html">FAQ</a></li>
      </ul>
    </div>
    <div>
      <h2>Community</h2>
      <ul>
        <li><a href="https://discord.gg/pZyQDPHKF">Discord</a></li>
        <li><a href="https://github.com/oledz-i/Hinoki">Source code</a></li>
        <li><a href="https://github.com/oledz-i/Hinoki/issues">Report a problem</a></li>
        <li><a href="https://ko-fi.com/Oledz">Support on Ko-fi</a></li>
      </ul>
    </div>
  </div>
</footer>
<script src="assets/site.js" defer></script>
{scripts}
</body>
</html>
"""


def build(out):
    if os.path.exists(out):
        shutil.rmtree(out)
    os.makedirs(out)
    shutil.copytree(os.path.join(SITE, "assets"), os.path.join(out, "assets"))
    if os.path.isdir(os.path.join(SITE, "data")):
        shutil.copytree(os.path.join(SITE, "data"), os.path.join(out, "data"))
    pages = sorted(f for f in os.listdir(os.path.join(SITE, "pages")) if f.endswith(".html"))
    for name in pages:
        with open(os.path.join(SITE, "pages", name), encoding="utf-8") as f:
            source = f.read()
        meta_match = re.match(r"\s*<!--(.*?)-->", source, re.S)
        meta = {}
        if meta_match:
            for part in meta_match.group(1).split("|"):
                if ":" in part:
                    key, value = part.split(":", 1)
                    meta[key.strip()] = value.strip()
            source = source[meta_match.end():]
        scripts = "".join(f'<script src="{s.strip()}" defer></script>\n' for s in meta.get("scripts", "").split(",") if s.strip())
        current = meta.get("nav", "")
        nav = "\n".join(
            f'      <a href="{href}"{" aria-current=\"page\"" if key == current else ""}>{label}</a>'
            for key, href, label in NAV)
        title = meta.get("title", "Hinoki")
        page = HEAD.format(
            title=html.escape(title if title.startswith("Hinoki") else f"{title} – Hinoki"),
            description=html.escape(meta.get("description", "")),
            canonical=BASE_URL + ("" if name == "index.html" else name),
            base=BASE_URL,
            nav=nav,
            releases_latest="https://github.com/oledz-i/Hinoki/releases/latest",
        ) + source.strip() + "\n" + FOOT.format(scripts=scripts)
        if name == "404.html":
            # shown for any missing address, however deep: links resolve from the site's root
            page = page.replace("<head>\n", '<head>\n<base href="/Hinoki/">\n', 1)
        with open(os.path.join(out, name), "w", encoding="utf-8") as f:
            f.write(page)
    # GitHub Pages: serve files as they are
    open(os.path.join(out, ".nojekyll"), "w").close()
    print(f"{len(pages)} pages in {out}")


if __name__ == "__main__":
    build(sys.argv[1] if len(sys.argv) > 1 else "_site")
