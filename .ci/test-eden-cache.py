"""Run with python3 .ci/test-eden-cache.py on any host."""
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch
from eden import cache
import unittest


class CacheTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.entry, self.app, self.dst = [self.root / name for name in ("cache", "app", "dst")]
        for name in cache.FILES:
            path = self.app / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(name)
        cache.save(self.entry, self.app, "test")

    def test_reuse_only_expected_files(self):
        (self.entry / "Info.plist").write_text("must not ship")
        with patch.object(cache, "validate") as check:
            cache.restore(self.entry, self.dst, "test")
            check.assert_called_once()
        self.assertEqual(cache.manifest(self.app), cache.manifest(self.dst))
        self.assertFalse((self.dst / "Info.plist").exists())

    def test_miss_before_copy(self):
        with self.assertRaises(ValueError):
            cache.restore(self.entry, self.dst, "changed")
        lib = self.entry / cache.FILES[0]
        lib.write_bytes(b"damaged")
        with self.assertRaises(ValueError):
            cache.restore(self.entry, self.dst, "test")
        lib.unlink()
        with self.assertRaises(ValueError):
            cache.restore(self.entry, self.dst, "test")
        self.assertFalse(self.dst.exists())

    def test_bad_architecture(self):
        with patch.object(cache.subprocess, "run"), patch.object(cache.subprocess, "check_output", return_value="platform IOSSIMULATOR"):
            with self.assertRaises(ValueError):
                cache.restore(self.entry, self.dst, "test")
        self.assertFalse(self.dst.exists())

    def test_failed_save_preserves_good_entry(self):
        (self.app / cache.FILES[0]).unlink()
        with self.assertRaises(FileNotFoundError):
            cache.save(self.entry, self.app, "broken")
        with patch.object(cache, "validate"):
            cache.restore(self.entry, self.dst, "test")

    def test_revision_flags_and_toolchain(self):
        (self.root / "eden").mkdir()
        path = self.root / "build-eden.sh"
        path.write_text("revision1")
        key = cache.key(self.root, "Xcode", "sdk")
        self.assertNotEqual(key, cache.key(self.root, "Xcode2", "sdk"))
        self.assertNotEqual(key, cache.key(self.root, "Xcode", "sdk2"))
        path.write_text("revision2")
        self.assertNotEqual(key, cache.key(self.root, "Xcode", "sdk"))
        path.write_text("revision1")
        (self.root / "eden" / "Presenter.m").write_text("new")
        self.assertNotEqual(key, cache.key(self.root, "Xcode", "sdk"))


if __name__ == "__main__":
    unittest.main()
