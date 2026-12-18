"""Bootstrap a cold Eden cache from the already verified #548 test IPA.

Optional and only for that exact frontend, core, build recipe and SDK. Once
the Actions artifact expires or any input changes the source build takes over.
"""
from pathlib import Path
import os
import subprocess
import tempfile
import zipfile

from eden import cache

EXPECTED = "acddbe494a5de4647e7d227db1f9b20c815a40d65dd0eaca2f295af7a1e7a697"
IPA_DIGEST = "f71e0f6cc969b70d519c694f555a9e1a10cdf0ba770183d9da21a1476d764836"


def extract(ipa, root):
    if cache.digest(ipa) != IPA_DIGEST:
        raise ValueError("Unexpected IPA digest")
    (root / "Frameworks").mkdir(parents=True)
    with zipfile.ZipFile(ipa) as z:
        for file in cache.FILES:
            (root / file).write_bytes(z.read("Payload/Vita3K.app/" + file))


def main():
    dest = Path(os.environ["CMAKE_CHECKS_SEED"]).parent / "hinoki-eden-v1"
    if dest.exists():
        return
    fingerprint = cache.key(Path(__file__).resolve().parent,
                            subprocess.check_output(["xcodebuild", "-version"], text=True),
                            subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-build-version"], text=True))
    if fingerprint != EXPECTED:
        return
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        artifact = root / "artifact.zip"
        with artifact.open("wb") as f:
            subprocess.run(["gh", "api", "repos/oledz-i/Hinoki/actions/artifacts/17257634483/zip"],
                           stdout=f, check=True, timeout=65)
        ipa = root / "seed.ipa"
        with zipfile.ZipFile(artifact) as z:
            ipa.write_bytes(z.read("Hinoki-1.0.0-f1f0c33.ipa"))
        extract(ipa, root)
        cache.validate(root)
        cache.save(dest, root, fingerprint)
        print("Seeded Eden cache with verified build #548")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, zipfile.BadZipFile, subprocess.SubprocessError) as e:
        print("No matching bootstrap artifact. Compiling from source.", e)
