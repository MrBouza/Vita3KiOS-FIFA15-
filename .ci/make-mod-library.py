#!/usr/bin/env python3
"""Writes dist/library.json, the part of the mod library that 3.0 added to dist/mods.json.

Nintendo Switch: the mods stay with their authors. The list holds links into their public collections,
at a fixed commit, so what was looked at is what gets installed. Only what makes sense on a phone is
taken: no 4K to 8K rendering and no monitor shapes.

PS Vita: the frame rate patches of VitaGrafix's list, written out as the bytes Vita3K's patch files
hold (vblank = 1), one per title ID and game version. Those that need VitaGrafix's own hooks are left out.

usage: make-mod-library.py <folder with clones of the collections> dist/library.json
"""
import json, math, re, subprocess, sys
from pathlib import Path
from urllib.parse import quote

COLLECTIONS = [("Kenji-NX/switch-pchtxt-mods", "KeatonTheBot"),
               ("StevensND/switch-port-mods", "StevensND"),
               ("StevensND/ue4-emuswitch-60fps", "StevensND")]
SKIP = re.compile(r"aspect|ultrawide|\b[2-8]k\b|[2-8]k[-+]|\b(1[1-9]|2\d|3\d)\d\dp|ssaa|1920x1080|shadow resolution"
                  r"|\d:\d|yuzu only|resolution|1080p|gfx|graphics mod", re.I)
SPEED = re.compile(r"\b(720p|900p|30 ?fps)\b|disable (bloom|dof|fxaa|aa|ssao|ssr|fog|clouds|motion|shadow|hdr|heat|rain)|reduce", re.I)


def describe(name):
    low = name.lower()
    if "uncap" in low or "unlocked" in low: return "Takes the frame rate limit away. The game may run faster than normal speed.", ["frame rate"]
    if "60" in low and "fps" in low or low == "fps": return "Lets the game run at 60 frames a second. It needs more power: try it once the game is fluid without.", ["frame rate"]
    if "30 fps" in low: return "Holds the game at 30 frames a second: steady and cooler.", ["speed"]
    if SPEED.search(low): return "Takes work off the graphics chip. Good for speed and heat.", ["speed"]
    if "music" in low: return "Turns the game's music off (for your own).", ["gameplay"]
    if "skip" in low or "boot" in low or "press any" in low: return "Gets you into the game faster.", ["gameplay"]
    return "Changes a small thing in the game: see its page.", ["gameplay"]


def files_of(repo):
    out = subprocess.run(["git", "-C", repo, "ls-files", "-z"], capture_output=True, check=True).stdout.decode()
    return [f for f in out.split("\0") if f]


def number(text):
    text = text.strip()
    if text.startswith("ceil("): return math.ceil(1000.0 / 60.0 - 1)        # Asphalt's only formula
    total = 0
    for sign, value in re.findall(r"([+-]?)\s*(\w+)", text):
        value = 1 if value == "vblank" else int(value, 0)
        total += -value if sign == "-" else value
    return total


def encode(text):
    out = b""
    for part in re.split(r" \. ", re.sub(r"\s*#.*", "", text)):
        part = part.strip()
        if m := re.fullmatch(r"\(?nop(?: \*(\d+))?\)?", part): out += b"\x00\xbf" * int(m[1] or 1); continue
        if m := re.fullmatch(r"([0-9A-F ]+?) ?r", part): out += bytes.fromhex(m[1].replace(" ", "")); continue
        name, args = re.fullmatch(r"(\w+)\((.*)\)", part).groups()
        if name == "uint8": out += number(args).to_bytes(1, "little"); continue
        if name == "uint32": out += number(args).to_bytes(4, "little"); continue
        args = [number(a) for a in args.split(",")]
        if name == "t1_mov": out += (0x2000 | args[0] << 8 | args[1]).to_bytes(2, "little")
        elif name == "a1_mov": out += (0xE3A00000 | args[0] << 20 | args[1] << 12 | args[2]).to_bytes(4, "little")
        else: raise ValueError(part)
    return out


def vita_frame_rates(source):
    sections, comment, heads, section = [], "", [], None
    for line in (Path(source) / "VitaGrafixPatchlist/patchlist.txt").read_text().splitlines():
        line = line.strip()
        if not line: heads, section = [], None
        elif line.startswith("#"):
            if not heads: comment = line.strip("# ")
        elif line.startswith("["):
            if section is not None: heads, section = [], None
            heads.append(re.match(r"\[(\w+)(?:, *([\w.]+))?[^\]]*\](.*)", line).groups())
        elif line.startswith("@"):
            section = []
            if line == "@FPS": sections.append((comment, list(heads), section))
        elif section is not None: section.append(line)
    games = {}
    for comment, heads, lines in sections:
        if not lines or any(l.startswith(">") for l in lines): continue
        name = re.sub(r"\s*\[.*?\]", "", comment).strip()
        for title, binary, note in heads:
            version = re.search(r"\d\.\d\d", note) or re.search(r"\d\.\d\d", " ".join(re.findall(r"\[.*?\]", comment)))
            if not version: continue
            text = "[" + (binary or "eboot.bin") + "]\n"
            for line in lines:
                place, code = line.split(" ", 1)
                text += place + " " + " ".join(f"0x{b:02X}" for b in encode(code)) + "\n"
            game = games.setdefault("The Sly Trilogy" if title in ("PCSF00338", "PCSA00095") else name, {})
            game[f"{title} {version[0]}"] = game.get(f"{title} {version[0]}", "") + text
    return [{
        "id": "vita60-" + re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-"), "system": "vita", "kind": "patchfile",
        "name": "60 FPS", "game": name, "titleIds": sorted({k.split()[0] for k in texts}), "author": "Electry and contributors (VitaGrafix)",
        "summary": "Lifts the game's frame rate limit to 60. It needs more power: try it once the game is fluid without.",
        "page": "https://github.com/Electry/VitaGrafixPatchlist", "tags": ["60 fps", "performance"], "patchTexts": texts,
    } for name, texts in sorted(games.items())]


def main(source, target):
    mods = {}
    for repo, author in COLLECTIONS:
        folder = Path(source) / repo.split("/")[1]
        commit = subprocess.run(["git", "-C", folder, "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip()
        for path in files_of(folder):
            parts = path.split("/")
            if not path.endswith(".pchtxt") or len(parts) < 4: continue
            title = re.search(r"01[0-9A-Fa-f]{14}", parts[1])
            if not title: continue
            head = (folder / path).read_text("utf-8", "replace")[:200].lower()
            if "@nsobid" not in head: continue
            inner = [p for p in parts[2:-1] if p.lower() != "exefs"]
            if inner and re.fullmatch(r"v?\d+(\.\d+)+", inner[-1]): inner.pop()     # a folder per game version
            if inner and re.fullmatch(r"v?\d+(\.\d+)+", inner[0]): inner.pop(0)
            if not inner: continue
            name = inner[-1].replace("PCHTXT", "").strip()
            if SKIP.search("/".join(inner)): continue
            name = re.sub(r"^\[(.*?) V[\d.]+\]$", r"\1", name)
            name = re.sub(r"^(60) ?fps$", "60 FPS", name, flags=re.I)
            if name.lower() in ("fps", "fps unlocked"): name = "Unlocked frame rate"
            game = re.sub(r"^(.*), The - ", r"The \1: ", parts[0]).replace("  ", " ")
            key = (title.group().upper(), name.lower())
            entry = mods.setdefault(key, {"game": game, "name": name, "author": author, "repo": repo, "commit": commit, "files": [], "folder": "/".join(parts[:-1 if parts[-2].lower() != "exefs" else -2])})
            if entry["repo"] == repo: entry["files"].append(path)
    result = []
    for (title, _), m in sorted(mods.items(), key=lambda i: (i[1]["game"].lower(), i[1]["name"].lower())):
        summary, tags = describe(m["name"])
        names = [Path(f).name for f in m["files"]]
        if len(set(names)) != len(names):                      # the same file name from several folders
            names = ["-".join(Path(f).parts[-3:]).replace(" ", "_") for f in m["files"]]
        result.append({
            "id": "nx-" + title.lower() + "-" + re.sub(r"[^a-z0-9]+", "-", m["name"].lower()).strip("-"),
            "system": "switch", "name": m["name"], "game": m["game"], "titleIds": [title],
            "author": m["author"], "summary": summary, "kind": "files", "tags": tags,
            "version": m["commit"][:7],
            "page": f"https://github.com/{m['repo']}/tree/{m['commit']}/" + quote(m["folder"]),
            "files": {n: f"https://raw.githubusercontent.com/{m['repo']}/{m['commit']}/" + quote(f) for n, f in zip(names, m["files"])},
            "gameVersions": sorted({v for n in m["files"] for v in re.findall(r"\d+(?:\.\d+)+", Path(n).name)}),
        })
    print(len(result), "Switch mods for", len({r["titleIds"][0] for r in result}), "games")
    vita = vita_frame_rates(source)
    print(len(vita), "PS Vita games,", sum(len(v["patchTexts"]) for v in vita), "versions")
    result += vita
    assert len({r["id"] for r in result}) == len(result)
    Path(target).write_text(json.dumps({"version": 1, "mods": result}, ensure_ascii=False, indent=1) + "\n")


main(*sys.argv[1:])
