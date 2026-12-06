#!/usr/bin/env python3
"""Rebuilds dist/recomp-store.json from Vista's port catalog (github.com/aks796/Vista, data/store/ports.json,
itself made from es0tericsnake's "Vita Ports" list), keeping Hinoki's own entries (curated: true), which win
over Vista's for the same repo. Copies the icons of the listed ports into dist/recomp-icons/.

usage: import_vista.py <path to a Vista checkout>"""
import json, pathlib, re, shutil, sys

# Not listed: ports taken down at the rights holder's request, or that ship the game itself
EXCLUDED = re.compile(r"(^|/)(re3|revc|relcs|reVC|reLCS)([-_]|$)|minecraftpe", re.I)
CATEGORY = {"android": "Android port", "decomp": "Decompilation", "native": "Native port"}

def main():
    vista = pathlib.Path(sys.argv[1])
    hinoki = pathlib.Path(__file__).resolve().parents[2]
    store_path = hinoki / "dist/recomp-store.json"
    icons_out = hinoki / "dist/recomp-icons"
    store = json.loads(store_path.read_text())
    ports = json.loads((vista / "data/store/ports.json").read_text())["ports"]
    by_repo = {p["repo"].lower(): p for p in ports}

    curated = [p for p in store["projects"] if p.get("curated")]
    taken = {p["repo"].lower() for p in curated}
    icons_out.mkdir(exist_ok=True)
    for old in icons_out.glob("*.png"):
        old.unlink()

    def icon_for(repo):
        p = by_repo.get(repo.lower())
        if not p or not p.get("icon"):
            return None
        source = vista / "data/store" / p["icon"]
        if not source.is_file():
            return None
        name = re.sub(r"[^A-Za-z0-9._-]", "_", source.name)
        shutil.copyfile(source, icons_out / name)
        return "recomp-icons/" + name

    for p in curated:
        icon = icon_for(p["repo"])
        if icon:
            p["icon"] = icon
        v = by_repo.get(p["repo"].lower())
        if v and v.get("downloads"):
            p["downloads"] = v["downloads"]

    generated = []
    for p in ports:
        repo = p["repo"]
        if repo.lower() in taken or EXCLUDED.search(repo):
            continue
        vpks = [a for a in p.get("assets", []) if a["name"].lower().endswith(".vpk")]
        if p.get("kind") != "vpk" or not vpks:
            continue
        first = vpks[0]
        asset = r"(?i)\.vpk$" if len(vpks) == 1 else "^" + re.escape(first["name"]) + "$"
        free = bool(p.get("free"))
        name = (p.get("title") or p.get("name") or repo.split("/")[1]).strip()
        entry = {
            "id": re.sub(r"[^a-z0-9]+", "-", repo.lower()).strip("-"),
            "name": name,
            "game": name,
            "kind": CATEGORY.get(p.get("category"), "Port"),
            "repo": repo,
            "author": p.get("author") or repo.split("/")[0],
            "summary": p.get("summary") or p.get("description") or "",
            "requires": p.get("needs") or ("Nothing else: everything it needs is included." if free else "Your own copy of the game: see the project page."),
            "asset": asset,
            "data": (p.get("data_folder") or "").rstrip("/"),
        }
        if free:
            entry["free"] = True
        if p.get("needs_size"):
            entry["size"] = p["needs_size"]
        if first.get("title_id"):
            entry["titleId"] = first["title_id"]
        if p.get("downloads"):
            entry["downloads"] = p["downloads"]
        icon = icon_for(repo)
        if icon:
            entry["icon"] = icon
        generated.append(entry)

    store["version"] = 4
    store["credits"] = "Port list and descriptions from Vista (github.com/aks796/Vista, GPL-2.0), made from es0tericsnake's Vita Ports list on GitHub."
    store["projects"] = curated + sorted(generated, key=lambda e: e["name"].lower())
    store_path.write_text(json.dumps(store, indent=1, ensure_ascii=False) + "\n")
    print(f"{len(curated)} curated + {len(generated)} from Vista; {len(list(icons_out.glob('*.png')))} icons")

if __name__ == "__main__":
    main()
