"""Content-addressed Eden products in the existing iOS build cache.

ios.yml restores the CMake seed directory before the build and saves it even
on failure. Only store a complete, verified module there. Never copy an
unrestricted tree into the app or execute a restored file during validation.
"""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

FILES = (
    "Frameworks/libHinokiEden.dylib",
    "Frameworks/libMoltenVK.dylib",
    "Eden-License.txt",
    "MoltenVK-Provenance.txt",
)


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def key(source, xcode, sdk):
    # build-eden.sh pins the git revision, MoltenVK URL, flags and iOS target.
    inputs = [source / "build-eden.sh", *sorted((source / "eden").glob("*"))]
    versions = {p.name: digest(p) for p in inputs if p.is_file()}
    return hashlib.sha256(json.dumps([xcode, sdk, versions], sort_keys=True).encode()).hexdigest()


def manifest(root):
    sums = {}
    for name in FILES:
        p = root / name
        if p.is_symlink() or not p.is_file() or not p.stat().st_size:
            raise ValueError("invalid Eden product " + name)
        sums[name] = digest(p)
    return sums


def validate(root):
    for name in FILES[:2]:
        p = root / name
        subprocess.run(["lipo", str(p), "-verify_arch", "arm64"], check=True)
        info = subprocess.check_output(["xcrun", "vtool", "-show-build", str(p)], text=True)
        if not any(line.split() == ["platform", "IOS"] for line in info.splitlines()):
            raise ValueError("expected iPhoneOS " + name)
    symbols = subprocess.check_output(["nm", "-gU", str(root / FILES[0])], text=True)
    if not any(line.endswith(" _hinoki_eden_controller") for line in symbols.splitlines()):
        raise ValueError("missing Eden entry point")


def copy_files(src, dst):
    (dst / "Frameworks").mkdir(parents=True, exist_ok=True)
    for name in FILES:
        shutil.copy2(src / name, dst / name)


def restore(cache, app, fingerprint):
    # Check every file before writing any destination.
    record = json.loads((cache / "manifest.json").read_text())
    if record["key"] != fingerprint or record["files"] != manifest(cache):
        raise ValueError("Eden cache outdated or damaged")
    validate(cache)
    copy_files(cache, app)


def save(cache, app, fingerprint):
    with tempfile.TemporaryDirectory(dir=cache.parent) as tmp:
        staged = Path(tmp) / "module"
        copy_files(app, staged)
        (staged / "manifest.json").write_text(json.dumps(
            {"key": fingerprint, "files": manifest(staged)}))
        if cache.exists():
            cache.rename(Path(tmp) / "old")
        staged.rename(cache)


if __name__ == "__main__":
    mode, folder = sys.argv[1:]
    app = Path(folder)
    if mode == "check":
        manifest(app)
        validate(app)
        sys.exit(0)
    seed = os.getenv("CMAKE_CHECKS_SEED")
    if not seed:
        sys.exit(1 if mode == "restore" else 0)
    cache = Path(seed).parent / "hinoki-eden-v1"
    try:
        fingerprint = key(Path(__file__).resolve().parents[1],
                          subprocess.check_output(["xcodebuild", "-version"], text=True),
                          subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-build-version"], text=True))
        if mode == "restore":
            restore(cache, app, fingerprint)
        elif mode == "save":
            save(cache, app, fingerprint)
        else:
            raise ValueError("unknown cache action")
        print("Eden cache", mode, fingerprint[:16])
    except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as error:
        print("Eden cache unavailable:", error)
        sys.exit(1)
