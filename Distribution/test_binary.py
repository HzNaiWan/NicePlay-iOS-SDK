"""Offline packaging tests. Fixtures are never shipped or presented as SDK builds."""
import json
import plistlib
import re
import tarfile
import tempfile
import unittest
import xml.etree.ElementTree as ET
import zipfile
from io import BytesIO
from pathlib import Path
from unittest.mock import patch

import binary as b
import unity_binary as u


class ContractTests(unittest.TestCase):
    def test_manifest_preserves_case_sensitive_component_order_on_all_hosts(self):
        with tempfile.TemporaryDirectory() as tmp:
            package = Path(tmp)
            for name in ("Demo/project.yml", "Demo/Sources/DemoApp.swift", "Demo/Podfile.example",
                         "Link/Dependencies.swift", "Demo.txt"):
                b.write(package / name, name)
            names = [row.split("  ", 1)[1] for row in b.sums(package).splitlines()]
            self.assertEqual(names, ["Demo/Podfile.example", "Demo/Sources/DemoApp.swift",
                                     "Demo/project.yml", "Demo.txt", "Link/Dependencies.swift"])

    def test_pod_demo_uses_only_one_package_manager(self):
        source = b.text(b.IOS / "Demo/project.yml")
        pods = b.pod_demo_spec(source)
        self.assertNotIn("packages:", pods)
        self.assertNotIn("package: NicePlay", pods)
        self.assertIn("PRODUCT_BUNDLE_IDENTIFIER", pods)
        with self.assertRaises(ValueError):
            b.pod_demo_spec(pods)

    def test_spm_only_keeps_combined_output_and_still_tests_consumer(self):
        with tempfile.TemporaryDirectory() as tmp:
            combined = Path(tmp) / "combined"
            combined.mkdir()
            with patch.object(b, "OUTPUT", combined), patch.object(b, "compile_framework") as compile_sdk, \
                    patch.object(b, "verify_consumer") as verify:
                output = b.build_ios(spm_only=True)
                self.assertEqual(output.name, f"NicePlaySDK-SPM-{b.VERSION}")
                self.assertTrue((output / "SHA256SUMS").is_file())
                self.assertFalse((output / "Demo/Podfile.example").exists())
                self.assertFalse(list(combined.iterdir()))
                for step in (compile_sdk, verify):
                    step.assert_called_once()
                    self.assertIs(step.call_args.args[-1], True)
                with self.assertRaisesRegex(ValueError, "already exists"):
                    b.build_ios(spm_only=True)

    def test_demo_is_unconfigured(self):
        b.verify_demo(b.IOS / "Demo")
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            original = b.text(b.IOS / "Demo/Sources/DemoApp.swift")
            b.write(path / "Sources/DemoApp.swift", original.replace("replace-with-app-key", "private-demo"))
            with self.assertRaisesRegex(ValueError, "DemoConfig.appKey"):
                b.verify_demo(path)

    def test_version_and_module(self):
        b.verify_versions()
        self.assertIn("s.vendored_frameworks = 'NicePlaySDK.xcframework'", b.text(b.PODSPEC))
        self.assertNotIn("s.source_files", b.text(b.PODSPEC))
        self.assertEqual("NicePlay.Runtime",
                         json.loads(b.text(b.UNITY / "Runtime/NicePlay.Runtime.asmdef"))["name"])

    def test_binary_package_preserves_dependencies(self):
        packages, products = b.swift_dependencies()
        self.assertIn({"package": "facebook-ios-sdk", "product": "FacebookLogin"}, products)
        product = b.binary_package({k.lower(): p["from"] for k, p in packages.items()})
        self.assertNotIn("Sources/NicePlay", product)
        self.assertIn('.binaryTarget(name: "NicePlaySDK", path: "SPM/NicePlaySDK.xcframework")', product)
        self.assertEqual(len(products), product.count(".product("))
        self.assertEqual(len(packages), product.count("exact: "))
        self.assertFalse(b.project_spec(False)["packages"])
        self.assertTrue(b.project_spec(True)["targets"]["NicePlaySDK"]["dependencies"])
        with self.assertRaises(KeyError):
            b.binary_package({})

    def test_pod_versions_fail_closed(self):
        self.assertIn("pod 'NicePlaySDK', :path => '..'", b.podfile("Demo", True))
        for consuming_binary in (True, False):
            self.assertIn("config.build_settings['BUILD_LIBRARY_FOR_DISTRIBUTION'] = 'NO' "
                          "if target.name.start_with?('TikTokOpen')", b.podfile("Demo", consuming_binary))
        with self.assertRaises(KeyError):
            b.pin_pods("PODS:\n  - Adjust (5.0.0)\n")

    def test_ios_bridge_exports_match_native_bindings(self):
        swift = b.text(b.IOS / "Sources/NicePlaySDK/NicePlayBridge.swift")
        cs = b.text(b.UNITY / "Runtime/Internal/NativeAdapters.cs")
        native = set(re.findall(r'@_cdecl\("(np_bridge_\w+)"\)', swift))
        self.assertEqual(4, len(native))
        self.assertEqual(native, set(re.findall(r'extern \w+ (np_bridge_\w+)\(', cs)))
        self.assertIn("RuntimeInitializeLoadType.SubsystemRegistration", cs)
        managed = b.text(b.UNITY / "Runtime/NicePlaySDK.cs")
        self.assertIn("if (Application.isEditor) created = new SimulatedBridge(options.editorGuestPayEnabled);", managed)
        for file in u.CORE:
            self.assertNotIn("#if UNITY_", b.text(b.UNITY / "Runtime" / file))

    def test_edm_android_dependencies(self):
        xml = ET.parse(b.UNITY / "Editor/NicePlayDependencies.xml")
        actual = {node.attrib["spec"] for node in xml.findall("./androidPackages/androidPackage")}
        gradle = b.text(b.ROOT / "niceplay-android/niceplay-sdk/build.gradle.kts")
        expected = set(re.findall(r'implementation\("([^"]+)"\)', gradle))
        self.assertGreater(len(expected), 5)
        self.assertEqual(set(), expected - actual)

    def test_consent_and_fresh_install_contract(self):
        swift = b.text(b.IOS / "Sources/NicePlaySDK/NicePlayBridge.swift")
        managed = b.text(b.UNITY / "Runtime/NicePlaySDK.cs")
        android = b.text(b.ROOT / "niceplay-android/niceplay-sdk/src/main/kotlin/com/niceplay/sdk/bridge/NicePlayBridge.kt")
        for source in (swift, managed, android):
            for key in ("privacy.requestConsent", "analytics.setConsent", "firebase", "adjust", "analytics.adid", "analytics.attribution",
                        "analytics.lastDeepLink", "analytics.handleDeepLink", "analytics.attributionChanged", "analytics.deepLink"):
                self.assertIn(f'"{key}"', source)
        for source in (swift, android, b.text(b.UNITY / "Runtime/NicePlayModels.cs"), b.text(b.UNITY / "Runtime/NicePlaySettings.cs")):
            self.assertNotIn("legacyStorageBaseUrl", source)
            self.assertNotIn("adjustPurchaseEventToken", source)
        self.assertNotIn("identifierForVendor", b.text(b.IOS / "Sources/NicePlaySDK/NPInternal.swift"))
        for key in ("FacebookAutoLogAppEventsEnabled", "FacebookAdvertiserIDCollectionEnabled"):
            self.assertIn(f"{key}: false", b.text(b.IOS / "Demo/project.yml"))
            self.assertIn(f'SetBoolean("{key}", false)', b.text(b.UNITY / "Editor/NicePlayIOSPostProcess.cs"))

    def test_ios_only_consent_bridge_and_optional_firebase(self):
        swift = b.text(b.IOS / "Sources/NicePlaySDK/NicePlayBridge.swift")
        managed = b.text(b.UNITY / "Runtime/NicePlaySDK.cs")
        for key in u.IOS_PRIVACY_BRIDGE + (b"diagnostics",):
            for source in (swift, managed):
                self.assertIn(f'"{key.decode()}"', source)
        self.assertIn('diagnostics: granted(args["diagnostics"])', swift)
        self.assertNotIn("firebase", b.text(b.UNITY / "Editor/NicePlayDependencies.xml").lower())
        editor = b.text(b.UNITY / "Editor/NicePlayIOSPostProcess.cs")
        demo = b.text(b.IOS / "Demo/project.yml")
        self.assertIn("root.SetBoolean(key, false)", editor)
        for key in ("FIREBASE_ANALYTICS_COLLECTION_ENABLED", "FirebaseCrashlyticsCollectionEnabled",
                    "GOOGLE_ANALYTICS_DEFAULT_ALLOW_ANALYTICS_STORAGE", "GOOGLE_ANALYTICS_DEFAULT_ALLOW_AD_STORAGE",
                    "GOOGLE_ANALYTICS_DEFAULT_ALLOW_AD_USER_DATA", "GOOGLE_ANALYTICS_DEFAULT_ALLOW_AD_PERSONALIZATION_SIGNALS",
                    "GOOGLE_ANALYTICS_IDFV_COLLECTION_ENABLED", "FirebaseAutomaticScreenReportingEnabled",
                    "GOOGLE_ANALYTICS_REGISTRATION_WITH_AD_NETWORK_ENABLED"):
            self.assertIn(f'"{key}"', editor)
            self.assertIn(f"{key}: false", demo)

    def test_optional_admob_ios_export_and_startup(self):
        editor = b.text(b.UNITY / "Editor/NicePlayIOSPostProcess.cs")
        self.assertIn('root.SetBoolean("GADDelayAppMeasurementInit", true)', editor)
        self.assertIn('!string.IsNullOrWhiteSpace(settings.admobAppIdIOS)', editor)
        self.assertIn('GADDelayAppMeasurementInit: true', b.text(b.IOS / "Demo/project.yml"))
        bridge = b.text(b.IOS / "Sources/NicePlaySDK/NicePlayBridge.swift")
        self.assertIn('"adsEnabled": config.ads.enabled && NPStartupPolicy.hasAdMobAppID', bridge)
        ads = b.text(b.IOS / "Sources/NicePlaySDK/NPAds.swift")
        self.assertLess(ads.index('NPStartupPolicy.hasAdMobAppID'), ads.index('MobileAds.shared'))
        privacy = b.text(b.IOS / "Sources/NicePlaySDK/NPPrivacy.swift")
        for method in ("requestConsent", "showPrivacyOptions"):
            body = privacy.split("public func " + method + "(", 1)[1].split("\n    }", 1)[0]
            self.assertIn("guard !presentingTracking, !presentingConsent, NPStartupPolicy.hasAdMobAppID", body)
        self.assertIn("umpUpdated = previouslyUpdated", body)


class DistributionTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.ios = self.root / "ios"
        self.xc = self.ios / b.XC
        self.maven = self.root / "maven"
        self.dll = self.root / u.DLL
        self.dll.write_bytes(b"MZfixture")
        self.output = self.root / "package"
        pins = re.findall(r"s\.dependency '([^']+)'", b.text(b.PODSPEC))
        lock = "PODS:\n" + "".join(f"  - {name} (1.2.3)\n" for name in pins)
        b.write(self.ios / b.PODSPEC.name, b.pin_pods(lock))
        self.libraries = []
        for key in ("ios-arm64", "ios-arm64_x86_64-simulator"):
            lib = {"LibraryIdentifier": key, "LibraryPath": "NicePlaySDK.framework",
                   "SupportedPlatform": "ios", "SupportedArchitectures": ["arm64"]}
            if "simulator" in key:
                lib["SupportedPlatformVariant"] = "simulator"
            self.libraries.append(lib)
            framework = self.xc / key / lib["LibraryPath"]
            b.write(framework / b.SDK, key + " adjustClientVersion " +
                    b" ".join(u.ADJUST_BRIDGE + u.FEATURE_BRIDGE + u.IOS_PRIVACY_BRIDGE).decode())
            b.copy_file(b.PRIVACY_PATH, framework / b.PRIVACY)
            b.write(framework / "Modules/NicePlaySDK.swiftmodule/arm64.swiftinterface", "// binary interface")
        (self.xc / "Info.plist").write_bytes(plistlib.dumps({"AvailableLibraries": self.libraries}))
        b.write(self.ios / "SHA256SUMS", b.sums(self.ios))
        jar = self.maven / f"niceplay-core/{b.VERSION}/niceplay-core-{b.VERSION}.jar"
        self.aar = self.maven / f"niceplay-sdk/{b.VERSION}/niceplay-sdk-{b.VERSION}.aar"
        jar.parent.mkdir(parents=True)
        self.aar.parent.mkdir(parents=True)
        with zipfile.ZipFile(jar, "w") as f:
            f.writestr("com/niceplay/sdk/core/NpClient.class", b"")
            f.writestr("com/niceplay/sdk/core/NpOrder.class", b"adjustClientVersion")
        classes = BytesIO()
        with zipfile.ZipFile(classes, "w") as f:
            f.writestr("com/niceplay/sdk/bridge/NicePlayBridge.class", b"analytics.setConsent privacy.requestConsent analytics.adid")
            f.writestr("com/niceplay/sdk/bridge/NicePlayBridge$1.class", b" ".join(u.ADJUST_BRIDGE + u.FEATURE_BRIDGE))
        with zipfile.ZipFile(self.aar, "w") as f:
            f.writestr("classes.jar", classes.getvalue())
            f.writestr("AndroidManifest.xml", '''<manifest xmlns:android="http://schemas.android.com/apk/res/android">
                <application><provider android:name="com.google.android.gms.ads.MobileAdsInitProvider"
                android:enabled="false" android:authorities="${applicationId}.mobileadsinitprovider"/>
                <activity android:name="com.niceplay.sdk.auth.NpAuthActivity">
                <intent-filter><data android:scheme="https" android:host="${niceplayTiktokHost}"
                android:pathPrefix="${niceplayTiktokPath}"/></intent-filter></activity>
                </application></manifest>''')

    def stage(self):
        u.stage(self.output, self.dll, self.ios, self.maven)

    def test_isolated_package(self):
        self.stage()
        a, c = self.root / "one.tgz", self.root / "two.tgz"
        u.archive(self.output, a)
        u.archive(self.output, c)
        self.assertEqual(a.read_bytes(), c.read_bytes())
        with tarfile.open(a) as f:
            names = f.getnames()
            for name in ("Runtime/NicePlay.Core.dll", "Native~/PrivacyInfo.xcprivacy", "Native~/device/libNicePlaySDK.a",
                         "Native~/simulator/libNicePlaySDK.a", "Plugins/Android/niceplay-sdk.aar",
                         "Plugins/Android/niceplay-core.jar", "Samples~/Demo/NicePlayDemo.cs"):
                self.assertIn("package/" + name, names)
            self.assertFalse(any(n.endswith((".swift", ".pdb", *u.CORE)) for n in names))
            pods = ET.fromstring(f.extractfile("package/Editor/NicePlayDependencies.xml").read())
            self.assertEqual({"1.2.3"}, {n.attrib["version"] for n in pods.findall("./iosPods/iosPod")})
            self.assertTrue(all(n.startswith("package/") for n in names))

    def test_android_aar_must_block_auto_start_without_admob_id(self):
        with zipfile.ZipFile(self.aar) as archive:
            classes = archive.read("classes.jar")
            manifest = archive.read("AndroidManifest.xml")
        for invalid in (b"<manifest><application/></manifest>", manifest.replace(b"false", b"true"),
                        manifest.replace(b"mobileadsinitprovider", b"other")):
            with zipfile.ZipFile(self.aar, "w") as archive:
                archive.writestr("classes.jar", classes)
                archive.writestr("AndroidManifest.xml", invalid)
            with self.assertRaisesRegex(ValueError, "AdMob startup provider"):
                u.check_android(self.aar, self.maven / f"niceplay-core/{b.VERSION}/niceplay-core-{b.VERSION}.jar")

    def test_unity_rejects_pre_resolved_tiktok_redirects(self):
        with zipfile.ZipFile(self.aar) as archive:
            classes = archive.read("classes.jar")
            manifest = archive.read("AndroidManifest.xml")
        for key, value in [(b"${niceplayTiktokHost}", b"tiktok.invalid"),
                           (b"${niceplayTiktokPath}", b"/niceplay/tiktok")]:
            with zipfile.ZipFile(self.aar, "w") as archive:
                archive.writestr("classes.jar", classes)
                archive.writestr("AndroidManifest.xml", manifest.replace(key, value))
            with self.assertRaisesRegex(ValueError, "TikTok placeholders"):
                u.check_android(self.aar, self.maven / f"niceplay-core/{b.VERSION}/niceplay-core-{b.VERSION}.jar")

    def test_privacy_in_each_slice_is_independent_of_vendor_bundles(self):
        for platform in b.slices(self.xc).values():
            manifest = platform / b.PRIVACY
            b.copy_file(manifest, platform / "Dependency.bundle" / b.PRIVACY)
            manifest.unlink()
            with self.assertRaisesRegex(ValueError, "Missing SDK privacy manifest"):
                b.slices(self.xc)
            b.copy_file(b.IOS / "Sources/NicePlayCore" / b.PRIVACY, manifest)
            with self.assertRaisesRegex(ValueError, "required reason"):
                b.slices(self.xc)
            b.copy_file(b.PRIVACY_PATH, manifest)

    def test_missing_simulator(self):
        (self.xc / "Info.plist").write_bytes(plistlib.dumps({"AvailableLibraries": self.libraries[:1]}))
        with self.assertRaisesRegex(ValueError, "device and simulator"):
            b.slices(self.xc)

    def test_source_rejected(self):
        self.stage()
        b.write(self.output / "Runtime/Private.cs", "")
        with self.assertRaisesRegex(ValueError, "implementation source"):
            u.archive(self.output, self.root / "fail.tgz")
        b.write(self.ios / "SDK.swift", "")
        with self.assertRaisesRegex(ValueError, "Swift source"):
            b.sums(self.ios)

    def test_checksum_mismatch(self):
        b.write(self.ios / b.PODSPEC.name, "wrong")
        with self.assertRaisesRegex(ValueError, "checksums"):
            self.stage()

    def test_android_bridge_missing(self):
        buf = BytesIO()
        with zipfile.ZipFile(buf, "w") as f:
            f.writestr("other.class", "")
        with zipfile.ZipFile(self.aar, "w") as f:
            f.writestr("classes.jar", buf.getvalue())
        with self.assertRaisesRegex(ValueError, "bridge missing"):
            self.stage()

    def test_stale_android_bridge_rejected(self):
        buf = BytesIO()
        with zipfile.ZipFile(buf, "w") as f:
            f.writestr("com/niceplay/sdk/bridge/NicePlayBridge.class", b"old-bridge")
        with zipfile.ZipFile(self.aar, "w") as f:
            f.writestr("classes.jar", buf.getvalue())
        with self.assertRaisesRegex(ValueError, "first release contract"):
            self.stage()

    def test_pre_adjust_binary_rejected(self):
        framework = self.xc / "ios-arm64/NicePlaySDK.framework"
        b.write(framework / b.SDK, "analytics.setConsent legacyStorageBaseUrl")
        b.write(self.ios / "SHA256SUMS", b.sums(self.ios))
        with self.assertRaisesRegex(ValueError, "lacks the required native bridge commands"):
            self.stage()

    def test_old_ios_analytics_only_binary_rejected(self):
        framework = self.xc / "ios-arm64/NicePlaySDK.framework"
        b.write(framework / b.SDK, "adjustClientVersion " + b" ".join(u.ADJUST_BRIDGE).decode())
        b.write(self.ios / "SHA256SUMS", b.sums(self.ios))
        with self.assertRaisesRegex(ValueError, "lacks the required native bridge commands"):
            self.stage()

    def test_old_ios_without_explicit_tracking_request_rejected(self):
        framework = self.xc / "ios-arm64/NicePlaySDK.framework"
        b.write(framework / b.SDK, "adjustClientVersion " + b" ".join(u.ADJUST_BRIDGE + u.FEATURE_BRIDGE).decode())
        b.write(self.ios / "SHA256SUMS", b.sums(self.ios))
        with self.assertRaisesRegex(ValueError, "lacks the required native bridge commands"):
            self.stage()
