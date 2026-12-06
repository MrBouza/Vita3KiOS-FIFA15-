#!/usr/bin/env python3
"""Adds the game ports of the NeoVitaDB catalog (github.com/robin994/NeoVitaDB-Catalog, GPL-3.0) to
dist/recomp-store.json: only ports that need the player's own game files, that aren't listed yet, and
whose data folder is known (from the entry or from the project's README, read with --readmes).

usage: import_neovitadb.py <NeoVitaDB-Catalog checkout> <data folders json: {"owner_repo": "ux0:data/x"}>"""
import glob, json, pathlib, re, shutil, sys

EXCLUDED = re.compile(r"(^|/)(re3|revc|relcs)([-_]|$)|minecraft", re.I)
PATH = re.compile(r"(?:ux0|ur0|uma0):\s*/?\s*data/([A-Za-z0-9_.\-]+)", re.I)

def kind_of(needs):
    n = needs.lower()
    if "android" in n or "mobile" in n or "ios" in n:
        return "Android port"
    if any(k in n for k in ("n64", "snes", "gamecube", "wii", "ps1", "ps2", "gbc", "nds", "xbox", "mame")):
        return "Decompilation"
    return "Native port"

def main():
    catalog = pathlib.Path(sys.argv[1])
    folders = json.loads(pathlib.Path(sys.argv[2]).read_text())
    hinoki = pathlib.Path(__file__).resolve().parents[2]
    store_path = hinoki / "dist/recomp-store.json"
    icons_out = hinoki / "dist/recomp-icons"
    store = json.loads(store_path.read_text())
    have = {p["repo"].lower() for p in store["projects"]}
    added = []
    for f in sorted(glob.glob(str(catalog / "apps/vita/*.json"))):
        if f.endswith("_template.json"):
            continue
        p = json.loads(pathlib.Path(f).read_text())
        req = p.get("requirements", "") or ""
        m = re.search(r"Game Data Files:\s*([^\n]+)", req)
        repo = p.get("repo") or ""
        if p.get("category") != "port" or not m or not repo or repo.lower() in have or EXCLUDED.search(repo):
            continue
        found = PATH.search(req + " " + (p.get("description") or ""))
        data = ("ux0:data/" + found.group(1)) if found else folders.get(repo.replace("/", "_"))
        if not data:
            continue
        needs = m.group(1).strip()
        plugins = [x.strip("- ").strip() for x in req.splitlines() if x.strip().startswith("-") and "Game Data" not in x]
        desc = re.sub(r"\s+", " ", (p.get("description") or "").encode("latin-1", "ignore").decode("utf-8", "ignore")).strip()
        entry = {
            "id": "nvdb-" + re.sub(r"[^a-z0-9]+", "-", repo.lower()).strip("-"),
            "name": p["name"].strip(),
            "game": p["name"].strip(),
            "kind": kind_of(needs),
            "repo": repo,
            "author": p.get("author") or repo.split("/")[0],
            "summary": desc[:600],
            "requires": f"Your own copy of the game ({needs} version)." + (f" Also needs: {', '.join(plugins)}." if plugins else ""),
            "asset": r"(?i)\.vpk$",
            "data": data.rstrip("/"),
            "steps": ["Install the port.", "Add your game files to its data folder as the project page describes (Add files, or Unzip an archive into it)."],
        }
        if p.get("titleid"):
            entry["titleId"] = p["titleid"]
        icon = catalog / "icons_vita" / (p.get("icon") or "")
        if p.get("icon") and icon.is_file():
            name = "nvdb-" + re.sub(r"[^A-Za-z0-9._-]", "_", icon.name)
            shutil.copyfile(icon, icons_out / name)
            entry["icon"] = "recomp-icons/" + name
        added.append(entry)
        have.add(repo.lower())
    store["projects"] += added
    store["projects"] = [p for p in store["projects"] if p.get("curated")] + sorted([p for p in store["projects"] if not p.get("curated")], key=lambda e: e["name"].lower())
    store["credits"] = ("Port list and descriptions from Vista (github.com/aks796/Vista, GPL-2.0), made from es0tericsnake's "
                        "Vita Ports list, and from the NeoVitaDB catalog (github.com/robin994/NeoVitaDB-Catalog, GPL-3.0).")
    store_path.write_text(json.dumps(store, indent=1, ensure_ascii=False) + "\n")
    print(f"added {len(added)}; {len(store['projects'])} in all")

if __name__ == "__main__":
    main()
