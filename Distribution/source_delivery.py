"""Produce the 0.3.x source-format SDKs separately from binary release builds."""
from __future__ import annotations

import argparse
import gzip
import hashlib
import io
import json
import plistlib
import re
import subprocess
import tarfile
import zipfile
from pathlib import Path
from xml.etree import ElementTree

import binary as b
import unity_binary as u

IOS_NAME = f"niceplay-ios-{b.VERSION}-source.zip"
UNITY_NAME = f"com.niceplay.sdk-{b.VERSION}.tgz"
POD_SOURCE = ("s.source_files = 'niceplay-ios/Sources/NicePlayCore/**/*.swift', "
              "'niceplay-ios/Sources/NicePlaySDK/**/*.swift'")
SWIFT_ENTRY = "Plugins/iOS/NicePlay/"
IOS_EDITOR = "Editor/NicePlayIOSPostProcess.cs"


def source_spec() -> str:
    spec = b.text(b.PODSPEC)
    vendor = "s.vendored_frameworks = 'NicePlaySDK.xcframework'"
    b.require(spec.count(vendor) == 1 and "s.source_files" not in spec, "Unexpected root pod layout")
    return ("# Local source pod. Point :path to the directory containing this file.\n"
            + spec.split("\n", 1)[1].replace(vendor, POD_SOURCE)
            .replace("Link/PrivacyInfo.xcprivacy", "niceplay-ios/Sources/NicePlaySDK/PrivacyInfo.xcprivacy")
            .replace("s.frameworks = ", "s.frameworks = 'Accelerate', "))


def checked_text(path: Path) -> bytes:
    b.require(path.is_file() and not path.is_symlink(), f"Expected a regular file: {path.name}")
    value = b.text(path)
    review = value
    if path.parent == b.IOS / "Tests/NicePlayCoreTests":
        # Two intentionally invalid RFC 2606 links exercise the credential rejection rules.
        for fixture in ("https://bad:password@example.com", "https://u:pw@promo.example.org"):
            review = review.replace(fixture, "")
    b.require(not re.search(r"(?i)(?:/Users/|/home/|/private/var/|/tmp/|[a-z]:[\\/]Users[\\/]|"
                            r"-----BEGIN (?:[A-Z ]+ )?PRIVATE KEY-----|https?://[^/\s]+:[^/\s]+@|"
                            r"(?:appKey|serverSecret|password|clientSecret)\s*=\s*"
                            r"""["'](?!replace-with-app-key["'])[a-zA-Z0-9_./+=-]{20,}["'])""", review),
              f"Review personal paths or credentials in {path.name}")
    return value.encode("utf-8")


def tracked_swift() -> list[Path]:
    listing = subprocess.check_output(
        ["git", "ls-files", "-z", "--", "niceplay-ios/Sources", "niceplay-ios/Tests"],
        cwd=b.ROOT)
    files = [b.ROOT / item.decode() for item in listing.split(b"\0") if item.endswith(b".swift")]
    actual = {p for root in ("Sources", "Tests") for p in (b.IOS / root).rglob("*.swift")}
    b.require(set(files) == actual and files, "Swift sources must match the tracked file list")
    return files


def ios_files() -> dict[str, bytes]:
    b.verify_versions()
    b.require(re.fullmatch(r"0\.3\.\d+", b.VERSION), "Source-format delivery is limited to stable 0.3.x versions")
    b.verify_demo(b.IOS / "Demo")
    b.swift_dependencies()
    checked_text(b.PODSPEC)
    entitlements = plistlib.loads((b.IOS / "Demo/Sources/Demo.entitlements").read_bytes())
    b.require(entitlements == {"com.apple.developer.applesignin": ["Default"]}, "Unexpected demo entitlements")
    files = {b.PODSPEC.name: source_spec().encode()}
    selected = [b.IOS / rel for rel in ("Package.swift", "Demo/project.yml", "Demo/Sources/DemoApp.swift",
                                       "Demo/Sources/Demo.entitlements")]
    # Preserve the SDK preview and tests needed by the local Swift package, not live-service test harnesses.
    for module in b.MODULES:
        resource = b.IOS / "Sources" / module / b.PRIVACY
        b.check_privacy(resource, core=module == "NicePlayCore")
        selected.append(resource)
    selected.extend(p for p in tracked_swift() if p.name != "LiveServerTests.swift")
    for path in selected:
        files[path.relative_to(b.ROOT).as_posix()] = checked_text(path)
    b.require("niceplay-ios/Sources/NicePlaySDK/NicePlayBridge.swift" in files, "Missing iOS bridge")
    return files


def android_files() -> dict[str, bytes]:
    aar = u.MAVEN / f"niceplay-sdk/{b.VERSION}/niceplay-sdk-{b.VERSION}.aar"
    jar = u.MAVEN / f"niceplay-core/{b.VERSION}/niceplay-core-{b.VERSION}.jar"
    u.check_android(aar, jar)
    for path in (aar, jar):
        b.require(not path.is_symlink() and b.digest(path) == b.text(Path(str(path) + ".sha256")).strip(),
                  f"Android checksum mismatch: {path.name}")
        with zipfile.ZipFile(path) as package:
            b.require(package.testzip() is None and not any(Path(f).suffix.lower() in
                      {".p8", ".pem", ".jks", ".keystore", ".key", ".p12"} for f in package.namelist()),
                      f"Invalid Android contents: {path.name}")
    with zipfile.ZipFile(jar) as core, zipfile.ZipFile(aar) as sdk:
        with zipfile.ZipFile(io.BytesIO(sdk.read("classes.jar"))) as compiled:
            marker = b.VERSION.encode()
            b.require(marker in core.read("com/niceplay/sdk/core/NpClientKt.class")
                      and marker in compiled.read("com/niceplay/sdk/NicePlay.class"), "Stale Android binaries")
    return {"Plugins/Android/niceplay-sdk.aar": aar.read_bytes(), "Plugins/Android/niceplay-core.jar": jar.read_bytes()}


def unity_files(ios: dict[str, bytes]) -> dict[str, bytes]:
    files = android_files()
    for name in tuple(files):
        files[name + ".meta"] = u.plugin_meta(name).encode()
    sources = set(u.GLUE + u.CORE + ("package.json",))
    for name in sorted(sources):
        path = name if name not in u.CORE else "Runtime/" + name
        for suffix in ("", ".meta"):
            files[path + suffix] = checked_text(b.UNITY / (path + suffix))
    for name in ("Runtime", "Runtime/Internal", "Editor", "Plugins", "Plugins/Android", "Plugins/iOS"):
        files[name + ".meta"] = checked_text(b.UNITY / (name + ".meta"))
    sample = "Samples~/Demo/NicePlayDemo.cs"
    files[sample] = checked_text(b.UNITY / sample)
    package = json.loads(files["package.json"])
    b.require(package["name"] == "com.niceplay.sdk" and package["version"] == b.VERSION, "UPM version mismatch")
    declarations = ElementTree.fromstring(files["Editor/NicePlayDependencies.xml"])
    ios_pods = {node.attrib["name"]: node.attrib["version"] for node in declarations.findall("iosPods/iosPod")}
    b.require(ios_pods == dict(re.findall(r"s\.dependency '([^']+)', '([^']+)'", source_spec())),
              "CocoaPods dependency declarations differ")
    android = {node.attrib["spec"] for node in declarations.findall("androidPackages/androidPackage")}
    expected = set(re.findall(r'implementation\("([^"]+)"\)', b.text(b.ROOT / "niceplay-android/niceplay-sdk/build.gradle.kts")))
    b.require(expected and expected.issubset(android), "Missing Android EDM4U dependency")
    b.require(b"LinkNativeSources(path);" in files[IOS_EDITOR], "Missing iOS source export support")
    files[IOS_EDITOR] = b"#define NICEPLAY_SOURCE_DISTRIBUTION\n" + files[IOS_EDITOR]
    files["Native~/" + b.PRIVACY] = ios["niceplay-ios/Sources/NicePlaySDK/" + b.PRIVACY]
    folder_guid = hashlib.sha256(SWIFT_ENTRY.encode()).hexdigest()[:32]
    files[SWIFT_ENTRY[:-1] + ".meta"] = f"fileFormatVersion: 2\nguid: {folder_guid}\nfolderAsset: yes\n".encode()
    for path, content in ios.items():
        if not path.startswith("niceplay-ios/Sources/") or not path.endswith(".swift") or path.endswith("/NPPreview.swift"):
            continue
        name = SWIFT_ENTRY + Path(path).name
        b.require(name not in files, f"Duplicate Swift basename: {name}")
        files[name] = content
        # The postprocessor adds a single Swift source set to UnityFramework.
        # Disable automatic plugin import to avoid compiling the same symbols twice.
        meta = u.plugin_meta(name).split("  - first:\n      Android:", 1)[0]
        b.require("enabled: 0" in meta and "Android:" not in meta, "Unexpected plugin metadata")
        files[name + ".meta"] = meta.encode()
    for required in ("NPAdjustRuntime.swift", "NPAuthProviders.swift", "NicePlayBridge.swift", "NPClient.swift"):
        b.require(SWIFT_ENTRY + required in files, f"Missing iOS source: {required}")
    return files


def pack_ios(files: dict[str, bytes]) -> bytes:
    output = io.BytesIO()
    with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for name, data in sorted(files.items()):
            info = zipfile.ZipInfo(name)
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            archive.writestr(info, data, compress_type=zipfile.ZIP_DEFLATED)
    with zipfile.ZipFile(output) as archive:
        b.require({f: archive.read(f) for f in archive.namelist()} == files, "iOS ZIP verification failed")
    return output.getvalue()


def pack_unity(files: dict[str, bytes]) -> bytes:
    output = io.BytesIO()
    with gzip.GzipFile(fileobj=output, mode="wb", mtime=0) as stream, tarfile.open(fileobj=stream, mode="w") as archive:
        for name, data in sorted(files.items()):
            info = tarfile.TarInfo("package/" + name)
            info.size = len(data)
            archive.addfile(info, io.BytesIO(data))
    output.seek(0)
    with tarfile.open(fileobj=output, mode="r:gz") as archive:
        b.require(all(m.isfile() and m.name.startswith("package/") for m in archive), "Unexpected UPM entry")
        b.require({m.name[8:]: archive.extractfile(m).read() for m in archive} == files, "UPM verification failed")
    return output.getvalue()


def deliver(target: Path, contents: bytes):
    digest = hashlib.sha256(contents).hexdigest()
    items = [(target, contents), (Path(str(target) + ".sha256"), f"{digest}  {target.name}\n".encode())]
    target.parent.mkdir(parents=True, exist_ok=True)
    for path, data in items:
        b.require(not path.is_symlink() and (not path.exists() or path.read_bytes() == data),
                  f"Refusing to replace a previous output: {path.name}")
    for path, data in items:
        if not path.exists():
            with path.open("xb") as stream:
                stream.write(data)
        b.require(path.read_bytes() == data, f"Output mismatch: {path.name}")
    print(f"{digest}  {target.name}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ios-only", action="store_true", help="Build just the source ZIP without Android artifacts")
    args = parser.parse_args()
    ios = ios_files()
    deliver(b.IOS / "dist/delivery" / b.VERSION / "ios" / IOS_NAME, pack_ios(ios))
    if not args.ios_only:
        deliver(b.UNITY / "dist/delivery" / b.VERSION / "unity" / UNITY_NAME, pack_unity(unity_files(ios)))
        print("Packaged source UPM. Unity Editor import and player builds require separate verification.")
