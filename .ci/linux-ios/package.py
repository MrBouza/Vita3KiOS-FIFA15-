#!/usr/bin/env python3
"""Turns the built Vita3K.app into an unsigned IPA: the parts of .ci/build-ios.sh that need a Mac, and the
Info.plist entries Xcode adds by itself."""
import argparse
import json
import os
import pathlib
import plistlib
import shutil
import subprocess
import tempfile
import zipfile

parser = argparse.ArgumentParser()
for name in ("repo", "app", "sdk", "out", "core"):
    parser.add_argument(f"--{name}", type=pathlib.Path, required=True)
args = parser.parse_args()


def git(*command):
    return subprocess.check_output(["git", "-C", args.repo, *command], text=True).strip()


sdk = json.loads((args.sdk / "SDKSettings.json").read_text())["Version"]
commit, commit_full = git("rev-parse", "--short", "HEAD"), git("rev-parse", "HEAD")
build_number = git("rev-list", "--count", "HEAD")

staging = pathlib.Path(tempfile.mkdtemp())
app = staging / "Payload" / "Vita3K.app"
shutil.copytree(args.app, app, symlinks=True)


def xcode_keys(plist):
    plist.setdefault("MinimumOSVersion", "15.0")
    plist.update(CFBundleSupportedPlatforms=["iPhoneOS"], UIDeviceFamily=[1, 2], DTPlatformName="iphoneos",
                 DTPlatformVersion=sdk, DTSDKName=f"iphoneos{sdk}", CFBundleVersion=build_number)


def edit(path, change):
    plist = plistlib.loads(path.read_bytes())
    change(plist)
    path.write_bytes(plistlib.dumps(plist, fmt=plistlib.FMT_BINARY))
    return plist


def app_keys(plist):
    xcode_keys(plist)
    if os.environ.get("VITA3KIOS_VERSION"):
        plist["CFBundleShortVersionString"] = os.environ["VITA3KIOS_VERSION"]
    plist.update(V3KCommit=commit, V3KCommitFull=commit_full, V3KRelease=False)
    plist["CFBundleIcons"] = {"CFBundlePrimaryIcon": {"CFBundleIconFiles": ["AppIcon60x60"]}}
    plist["CFBundleIcons~ipad"] = {"CFBundlePrimaryIcon": {"CFBundleIconFiles": ["AppIcon83.5x83.5", "AppIcon76x76"]}}


info = edit(app / "Info.plist", app_keys)
version = info["CFBundleShortVersionString"]


def helper_keys(plist):
    xcode_keys(plist)
    plist["CFBundleShortVersionString"] = version


helper = edit(app / "PlugIns/V3KRamHelper.appex/Info.plist", helper_keys)

from PIL import Image  # noqa: E402

icon = Image.open(args.repo / "dist/image/hinoki-icon-1024.png").convert("RGB")
for size, name in ((120, "AppIcon60x60@2x.png"), (180, "AppIcon60x60@3x.png"), (152, "AppIcon76x76@2x~ipad.png"),
                   (167, "AppIcon83.5x83.5@2x~ipad.png")):
    icon.resize((size, size), Image.LANCZOS).save(app / name)

if args.core.is_file():
    (app / "Frameworks").mkdir(exist_ok=True)
    shutil.copy(args.core, app / "Frameworks" / "libazahar_hinoki.dylib")
    print("Added the 3DS core")
else:
    print("No 3DS core: 3DS games won't run in this build (./hinoki-linux core <IPA> adds one)")

for plist, name, identifier in ((info, "Vita3K", "org.vita3k.ios"), (helper, "V3KRamHelper", "org.vita3k.ios.RamHelper")):
    assert plist["CFBundleExecutable"] == name and plist["CFBundleIdentifier"] == identifier, plist

# Mach-O files have to be marked executable; everything else is plain
executables = {app / "Vita3K", app / "PlugIns/V3KRamHelper.appex/V3KRamHelper"}
for path in executables:
    assert path.read_bytes()[:4] == b"\xcf\xfa\xed\xfe", f"{path} isn't an iOS program"
args.out.mkdir(exist_ok=True)
ipa = args.out / f"Hinoki-{version}-{commit}-linux.ipa"
with zipfile.ZipFile(ipa, "w", zipfile.ZIP_DEFLATED) as archive:
    for path in sorted(staging.rglob("*")):
        if path.is_dir():
            continue
        entry = zipfile.ZipInfo.from_file(path, path.relative_to(staging).as_posix())
        entry.compress_type = zipfile.ZIP_DEFLATED
        entry.external_attr = (0o100755 if path in executables or path.suffix == ".dylib" else 0o100644) << 16
        archive.writestr(entry, path.read_bytes())
shutil.rmtree(staging)
print(f"IPA: {ipa} ({ipa.stat().st_size >> 20} MB), version {version} ({build_number}), commit {commit}")
