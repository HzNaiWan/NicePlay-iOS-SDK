"""0.3.x package format checks, independent of the binary distribution's build gates."""
import io
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import binary as b
import source_delivery as s


@unittest.skipUnless(b.VERSION.startswith("0.3."), "0.3.x source package format")
class SourceDeliveryTests(unittest.TestCase):
    def test_source_zip_matches_archive_layout_and_excludes_local_files(self):
        source = s.ios_files()
        self.assertIn("niceplay-ios/Package.swift", source)
        for module in b.MODULES:
            self.assertIn("niceplay-ios/Sources/" + module + "/" + b.PRIVACY, source)
        self.assertIn(b"niceplay-ios/Sources/NicePlaySDK/PrivacyInfo.xcprivacy", source[b.PODSPEC.name])
        self.assertNotIn(b"Link/PrivacyInfo.xcprivacy", source[b.PODSPEC.name])
        self.assertIn("niceplay-ios/Demo/Sources/DemoApp.swift", source)
        self.assertIn("niceplay-ios/Sources/NicePlaySDK/NPAdjustRuntime.swift", source)
        self.assertIn("niceplay-ios/Tests/NicePlayCoreTests/AdjustTests.swift", source)
        self.assertNotIn("niceplay-ios/Tests/NicePlayCoreTests/LiveServerTests.swift", source)
        spec = source[b.PODSPEC.name].decode()
        self.assertIn(s.POD_SOURCE, spec)
        self.assertNotIn("vendored_frameworks", spec)
        self.assertIn("vendored_frameworks", b.text(b.PODSPEC))
        self.assertFalse(any(".local/" in path or ".build/" in path or "/dist/" in path for path in source))
        self.assertEqual(s.pack_ios(source), s.pack_ios(source))

    def test_upm_keeps_the_source_runtime_without_linking_a_second_copy(self):
        native = {"Plugins/Android/niceplay-sdk.aar": b"fixture", "Plugins/Android/niceplay-core.jar": b"fixture"}
        with patch.object(s, "android_files", return_value=native.copy()):
            files = s.unity_files(s.ios_files())
        self.assertIn("Runtime/Internal/NativeAdapters.cs", files)
        self.assertIn("Runtime/NicePlaySDK.cs", files)
        self.assertIn("Runtime/NicePlayOps.cs", files)
        self.assertIn("Runtime/NicePlayOps.cs.meta", files)
        self.assertIn("Samples~/Demo/NicePlayDemo.cs", files)
        self.assertTrue(files[s.IOS_EDITOR].startswith(b"#define NICEPLAY_SOURCE_DISTRIBUTION\n"))
        self.assertNotIn(s.SWIFT_ENTRY + "NPPreview.swift", files)
        self.assertNotIn(s.SWIFT_ENTRY + b.PRIVACY, files)
        self.assertEqual(files["Native~/" + b.PRIVACY].decode(), b.text(b.PRIVACY_PATH))
        self.assertEqual(files[s.IOS_EDITOR].count(b"AddPrivacyBundle(project, path, package.resolvedPath)"), 2)
        self.assertIn(b"NicePlaySDKPrivacy.bundle", files[s.IOS_EDITOR])
        for file in ("NPAuthProviders.swift", "NicePlayBridge.swift", "NPAdjustRuntime.swift"):
            self.assertIn(s.SWIFT_ENTRY + file, files)
            self.assertIn(b"enabled: 0", files[s.SWIFT_ENTRY + file + ".meta"])
        self.assertFalse(any(name.endswith((".a", ".dll", ".asset", ".zip")) for name in files))
        archive = s.pack_unity(files)
        self.assertEqual(archive, s.pack_unity(files))
        with tarfile.open(fileobj=io.BytesIO(archive), mode="r:gz") as package:
            self.assertIn("package/package.json", package.getnames())
            self.assertTrue(all(item.isfile() and item.uid == item.gid == 0 for item in package))

    def test_secrets_and_local_paths_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            file = Path(tmp) / "settings.swift"
            for value in ('let appKey = "' + "z" * 26 + '"', "file:///Users/someone/SDK", "https://a:b@example.com"):
                file.write_text(value)
                with self.assertRaisesRegex(ValueError, "credentials"):
                    s.checked_text(file)

    def test_repeated_delivery_never_overwrites_a_different_build(self):
        with tempfile.TemporaryDirectory() as tmp, patch("builtins.print"):
            dest = Path(tmp) / "example.zip"
            s.deliver(dest, b"one")
            s.deliver(dest, b"one")
            with self.assertRaisesRegex(ValueError, "previous output"):
                s.deliver(dest, b"two")
            self.assertEqual(b"one", dest.read_bytes())
