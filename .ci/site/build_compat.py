#!/usr/bin/env python3
"""Builds the website's compatibility list (site/data/compat.json) from the repository's issues.

Every open or closed issue labelled "compatibility" is one report, written with the issue form in
.github/ISSUE_TEMPLATE/0-compatibility.yml. Reports are grouped by game (system + title ID, or the
name when there's no ID); a game's status is its newest report's. Issues also labelled invalid,
duplicate or spam are left out, so a maintainer hides a report by adding one of those labels.

Usage: build_compat.py OWNER/REPO OUTPUT.json   (GITHUB_TOKEN in the environment)
"""

import datetime as dt
import json
import os
import re
import sys
import urllib.request

HIDDEN = {"invalid", "duplicate", "spam", "wontfix"}
STATUSES = ["Playable", "Ingame+", "Ingame-", "Menu", "Intro", "Boots", "Crashes", "Broken"]
FIELDS = {
    "System": "system",
    "Game": "game",
    "Title ID": "titleId",
    "Game version and region": "gameVersion",
    "Status": "status",
    "Speed": "speed",
    "Hinoki version": "hinokiVersion",
    "Device": "device",
    "iOS version": "ios",
    "JIT": "jit",
    "Settings that matter": "settings",
    "How it runs": "notes",
    "Screenshots": "screenshots",
    "Reported by": "reportedBy",
}
# Images are only taken from GitHub's own upload hosts
IMAGE_HOSTS = ("https://github.com/user-attachments/", "https://user-images.githubusercontent.com/",
               "https://private-user-images.githubusercontent.com/")
# Screenshots sent with the website's form live with the reports worker
WORKER_IMAGE_RE = re.compile(r"^https://hinoki-reports\.[a-z0-9-]+\.workers\.dev/img/[a-f0-9-]{36}\.(jpg|png|webp)$")
IMAGE_RE = re.compile(r'!\[[^\]]*\]\((https://[^)\s]+)\)|<img[^>]*\bsrc="(https://[^"]+)"', re.I)
# The settings line Hinoki fills in when a report is started from a game's page
SETTINGS_CODE_RE = re.compile(r"hinoki-settings:\s*([^\n]*)", re.I)
SETTING_PAIR_RE = re.compile(r"^([a-z0-9_-]{2,32})\s*=\s*([A-Za-z0-9._-]{1,16})$")
GOOD = {"Playable", "Ingame+"}
BARE_ATTACHMENT_RE = re.compile(r'(?<![("])https://github\.com/user-attachments/assets/[0-9a-f-]+')


def fetch_issues(repo, token):
    issues, page = [], 1
    while True:
        url = f"https://api.github.com/repos/{repo}/issues?labels=compatibility&state=all&per_page=100&page={page}"
        req = urllib.request.Request(url, headers={
            "Accept": "application/vnd.github+json",
            "User-Agent": "hinoki-site",
            **({"Authorization": f"Bearer {token}"} if token else {}),
        })
        with urllib.request.urlopen(req, timeout=30) as response:
            batch = json.load(response)
        issues += [i for i in batch if "pull_request" not in i]
        if len(batch) < 100:
            return issues
        page += 1


def parse_form(body):
    """The issue form's '### Label' sections, by our field names."""
    values, current, lines = {}, None, []
    for line in (body or "").replace("\r\n", "\n").split("\n"):
        heading = re.match(r"^###\s+(.+?)\s*$", line)
        if heading and heading.group(1) in FIELDS:
            if current:
                values[current] = "\n".join(lines).strip()
            current, lines = FIELDS[heading.group(1)], []
        elif current:
            lines.append(line)
    if current:
        values[current] = "\n".join(lines).strip()
    for key, value in list(values.items()):
        if value in ("_No response_", "None"):
            values[key] = ""
    return values


def images_in(text):
    found = []
    for match in IMAGE_RE.finditer(text or ""):
        url = match.group(1) or match.group(2)
        if (url.startswith(IMAGE_HOSTS) or WORKER_IMAGE_RE.match(url)) and url not in found:
            found.append(url)
    for url in BARE_ATTACHMENT_RE.findall(text or ""):
        if url not in found:
            found.append(url)
    return found


def strip_images(text):
    text = IMAGE_RE.sub("", text or "")
    # undo the website's escapes (a heading-like line, an @ that mustn't notify anyone)
    text = re.sub(r"(?m)^(\s*)\\#", r"\1#", text).replace("@\u200b", "@")
    text = BARE_ATTACHMENT_RE.sub("", text)
    return re.sub(r"\n{3,}", "\n\n", text).strip()


def settings_code(*texts):
    """The hinoki-settings pairs in a report (first line found), as a dict"""
    for text in texts:
        match = SETTINGS_CODE_RE.search(text or "")
        if not match:
            continue
        pairs = {}
        for part in match.group(1).split(";"):
            pair = SETTING_PAIR_RE.match(part.strip())
            if pair and len(pairs) < 24:
                pairs[pair.group(1).lower()] = pair.group(2)
        if pairs:
            return pairs
    return {}


def without_code(text):
    return re.sub(r"\n{3,}", "\n\n", SETTINGS_CODE_RE.sub("", text or "")).strip(" \n;,")


def normalise_status(value, title):
    candidates = [value or "", title or ""]
    for text in candidates:
        cleaned = text.replace("−", "-").replace("–", "-").strip().lower()
        for status in STATUSES:
            if cleaned == status.lower():
                return status
    # a status written in the title: "[Compat] Game - Playable"
    for status in STATUSES:
        if re.search(r"(^|[\s\-–—:|\[(])" + re.escape(status.lower()) + r"($|[\s\])])", (title or "").lower()):
            return status
    return None


def normalise_system(value):
    value = (value or "").lower()
    if "3ds" in value:
        return "3ds"
    if "vita" in value:
        return "vita"
    return None


def clean_title_id(value, system):
    value = re.sub(r"[^0-9A-Za-z]", "", value or "").upper()
    if system == "vita" and re.fullmatch(r"[A-Z]{4}\d{5}", value):
        return value
    if system == "3ds" and re.fullmatch(r"[0-9A-F]{16}", value):
        return value
    return ""


def short(text, limit):
    text = (text or "").strip()
    return text if len(text) <= limit else text[: limit - 1].rstrip() + "…"


def main():
    repo, out = sys.argv[1], sys.argv[2]
    issues = fetch_issues(repo, os.environ.get("GITHUB_TOKEN", ""))
    games = {}
    for issue in issues:
        labels = {l["name"].lower() for l in issue.get("labels", [])}
        if labels & HIDDEN:
            continue
        form = parse_form(issue.get("body"))
        system = normalise_system(form.get("system"))
        status = normalise_status(form.get("status"), issue.get("title"))
        name = (form.get("game") or "").strip()
        if not name:
            name = re.sub(r"^\[compat\]\s*", "", issue.get("title") or "", flags=re.I).strip()
        if not (system and status and name):
            continue
        title_id = clean_title_id(form.get("titleId"), system)
        key = f"{system}:{title_id or re.sub(r'[^a-z0-9]', '', name.lower())}"
        code = settings_code(form.get("settings"), form.get("notes"))
        images = images_in(form.get("screenshots")) + [u for u in images_in(form.get("notes")) if u not in images_in(form.get("screenshots"))]
        report = {
            "issue": issue["number"],
            "url": issue["html_url"],
            "status": status,
            "speed": form.get("speed", ""),
            "gameVersion": short(form.get("gameVersion"), 60),
            "hinokiVersion": short(form.get("hinokiVersion"), 24),
            "device": short(form.get("device"), 60),
            "ios": short(form.get("ios"), 24),
            "jit": form.get("jit", ""),
            "settings": short(without_code(strip_images(form.get("settings"))), 600),
            "settingsCode": code,
            "notes": short(without_code(strip_images(form.get("notes"))), 3000),
            "images": images[:8],
            # sent from the website: the name the player gave (the issue itself is the site's)
            "author": short(form.get("reportedBy", ""), 40) if "<sub>Sent from the Hinoki website.</sub>" in (issue.get("body") or "")
                      else (issue.get("user") or {}).get("login", ""),
            "created": issue.get("created_at"),
            "updated": issue.get("updated_at"),
        }
        game = games.setdefault(key, {"system": system, "title": name, "titleId": title_id, "reports": []})
        game["reports"].append(report)

    out_games = []
    for game in games.values():
        game["reports"].sort(key=lambda r: r["created"] or "", reverse=True)
        latest = game["reports"][0]
        game["status"] = latest["status"]
        game["updated"] = max(r["updated"] or "" for r in game["reports"])
        # Recommended settings: from the newest report that runs well and has Hinoki's settings line
        for r in game["reports"]:
            if r["status"] in GOOD and r["settingsCode"]:
                game["recommended"] = {"settings": r["settingsCode"], "status": r["status"], "issue": r["issue"]}
                break
        out_games.append(game)
    out_games.sort(key=lambda g: g["title"].lower())

    data = {
        "generated": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "repo": repo,
        "statuses": STATUSES,
        "games": out_games,
    }
    os.makedirs(os.path.dirname(out) or ".", exist_ok=True)
    with open(out, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, separators=(",", ":"))
    print(f"{len(out_games)} games from {sum(len(g['reports']) for g in out_games)} reports")


if __name__ == "__main__":
    main()
