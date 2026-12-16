"""Assemble the 4.0 CP distributions from clean, disposable build and consumer projects."""

from __future__ import annotations

import argparse
import hashlib
import json
import plistlib
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

IOS = Path(__file__).resolve().parents[1]
ROOT = IOS.parent
UNITY = ROOT / "niceplay-unity"
VERSION = json.loads((UNITY / "package.json").read_text(encoding="utf-8"))["version"]
SDK = "NicePlaySDK"
XC = SDK + ".xcframework"
OUTPUT = IOS / "dist" / f"{SDK}-{VERSION}"
PODSPEC = ROOT / "NicePlaySDK.podspec"
MODULES = ("NicePlayCore", SDK)
PRIVACY = "PrivacyInfo.xcprivacy"
PRIVACY_PATH = IOS / "Sources" / SDK / PRIVACY


def check_privacy(file: Path, *, core=False):
    require(file.is_file() and not file.is_symlink(), f"Missing SDK privacy manifest: {file.name}")
    obj = plistlib.loads(file.read_bytes())
    reasons = {"UserDefaults": "CA92.1", "FileTimestamp": "C617.1"}
    if not core:
        reasons["SystemBootTime"] = "35F9.1"
    rows = obj.get("NSPrivacyAccessedAPITypes", [])
    expected = {"NSPrivacyAccessedAPICategory" + key: [value] for key, value in reasons.items()}
    require(len(rows) == len(expected) and
            {row["NSPrivacyAccessedAPIType"]: row["NSPrivacyAccessedAPITypeReasons"] for row in rows} == expected,
            "Check required reason API declarations")
    if not core:
        require(obj == plistlib.loads(PRIVACY_PATH.read_bytes()), "SDK privacy manifest differs from source")
    return obj


def run(directory: Path, *command: str):
    subprocess.run(command, check=True, cwd=directory)


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def write(file: Path, content: str):
    file.parent.mkdir(parents=True, exist_ok=True)
    file.write_text(content, encoding="utf-8")


def text(file: Path) -> str:
    return file.read_text(encoding="utf-8")


def digest(file: Path):
    return hashlib.sha256(file.read_bytes()).hexdigest()


def copy_file(source: Path, target: Path):
    require(source.is_file() and not source.is_symlink(), f"Expected regular file: {source}")
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source, target)


def verify_versions():
    require(re.fullmatch(r"\d+\.\d+\.\d+(?:-[\w.-]+)?", VERSION), "Bad version")
    require(f'let npSDKVersion = "{VERSION}"' in text(IOS / "Sources/NicePlayCore/NPClient.swift"),
            "iOS and Unity versions differ")
    require(f"s.version = '{VERSION}'" in text(PODSPEC), "CocoaPods and Unity versions differ")


def verify_demo(demo: Path):
    # A developer may have configured their local demo for a sandbox. Do not ship
    # those values to another CP or print them to a build log.
    config = text(demo / "Sources/DemoApp.swift")
    for name, value in {"baseURL": "http://127.0.0.1:8081", "appId": "10001",
                        "appKey": "replace-with-app-key", "googleClientID": ""}.items():
        expected = f'static let {name} = "{value}"'
        require(expected in map(str.strip, config.splitlines()), f"Reset DemoConfig.{name} before packaging")
    project = text(demo / "project.yml")
    for key, value in {"DEVELOPMENT_TEAM": '""', "FacebookAppID": '"0000000000000000"',
                       "FacebookClientToken": '"00000000000000000000000000000000"',
                       "TikTokClientKey": '"aw0000000000000000"',
                       "GADApplicationIdentifier": "ca-app-pub-3940256099942544~1458002511"}.items():
        require(f"{key}: {value}" in map(str.strip, project.splitlines()), f"Reset {key} before packaging")


def swift_dependencies():
    # One set of declarations for the SDK's source package, XcodeGen and binary package.
    manifest = text(IOS / "Package.swift")
    urls = re.findall(r'\.package\(url: "([^"]+)", from: "([^"]+)"\)', manifest)
    products = re.findall(r'\.product\(name: "([^"]+)", package: "([^"]+)"\)', manifest)
    packages = {Path(url).stem: {"url": url, "from": version} for url, version in urls}
    require(len(urls) == manifest.count(".package(") and
            len(products) == manifest.count(".product(") and
            set(packages) == {p for _, p in products} and products,
            "Unsupported dependency declaration in Package.swift")
    return packages, [{"package": package, "product": name} for name, package in products]


def project_spec(swiftpm: bool):
    packages, products = swift_dependencies() if swiftpm else ({}, [])
    target = {
        "type": "framework", "platform": "iOS", "deploymentTarget": "15.0",
        "sources": ["Sources", {"path": PRIVACY, "buildPhase": "resources"}], "dependencies": products,
        "settings": {"base": {
            "PRODUCT_BUNDLE_IDENTIFIER": "com.niceplay.sdk",
            "MACH_O_TYPE": "staticlib", "SWIFT_VERSION": "5.0",
            "BUILD_LIBRARY_FOR_DISTRIBUTION": "YES", "DEFINES_MODULE": "YES",
            "GENERATE_INFOPLIST_FILE": "YES", "SKIP_INSTALL": "NO",
            "ONLY_ACTIVE_ARCH": "NO", "DEBUG_INFORMATION_FORMAT": "dwarf",
            "SWIFT_SERIALIZE_DEBUGGING_OPTIONS": "NO",
            "MARKETING_VERSION": VERSION.split("-")[0], "CURRENT_PROJECT_VERSION": "1",
        }},
        "scheme": {"gatherCoverageData": False},
    }
    return {"name": SDK, "packages": packages, "targets": {SDK: target}}


# Keep the TikTok Swift ABI the same in the static framework and the host app.
POD_SETTINGS = """
post_install do |installer|
  installer.pods_project.targets.each do |target|
    target.build_configurations.each do |config|
      config.build_settings['BUILD_LIBRARY_FOR_DISTRIBUTION'] = 'NO' if target.name.start_with?('TikTokOpen')
      config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '15.0'
    end
  end
end
"""


def podfile(target: str, binary: bool):
    if binary:
        entries = "  pod 'NicePlaySDK', :path => '..'"
    else:
        entries = "\n".join(f"  pod '{name}', '{constraint}'" for name, constraint in
                            re.findall(r"s\.dependency '([^']+)', '([^']+)'", text(PODSPEC)))
        require(entries, "Missing pod dependencies")
    return f"""platform :ios, '15.0'
use_frameworks! :linkage => :static
target '{target}' do
{entries}
end
{POD_SETTINGS}"""


def binary_package(pins: dict):
    # The binary target has no dependencies of its own. The companion target adds
    # the exact SwiftPM products used by the archive to the host's link graph.
    packages, products = swift_dependencies()
    dependencies = ",\n".join(
        f'        .package(url: "{p["url"]}", exact: "{pins[identity.lower()]}")'
        for identity, p in packages.items())
    links = ",\n".join(
        f'            .product(name: "{p["product"]}", package: "{p["package"]}")'
        for p in products)
    return f"""// swift-tools-version:5.9
import PackageDescription
let package = Package(
    name: "NicePlay",
    platforms: [.iOS(.v15)],
    products: [.library(name: "NicePlaySDK", targets: ["NicePlaySDK", "NicePlayDependencies"])],
    dependencies: [
{dependencies}
    ],
    targets: [
        .binaryTarget(name: "NicePlaySDK", path: "SPM/NicePlaySDK.xcframework"),
        .target(name: "NicePlayDependencies", dependencies: [
            "NicePlaySDK",
{links}
        ], path: "Link", resources: [.process("PrivacyInfo.xcprivacy")])
    ]
)
"""


def pin_pods(lock: str):
    versions = dict(re.findall(r"^  - ([\w.-]+)(?:/[^ (\n]+)? \(([\w.-]+)\)", lock, re.M))
    spec = text(PODSPEC)
    for name, constraint in re.findall(r"s\.dependency '([^']+)', '([^']+)'", spec):
        spec = spec.replace(f"s.dependency '{name}', '{constraint}'",
                            f"s.dependency '{name}', '{versions[name]}'")
    return spec


def compile_framework(work: Path, out: Path, swiftpm: bool):
    project = work / ("spm" if swiftpm else "pods")
    check_privacy(PRIVACY_PATH)
    check_privacy(IOS / "Sources/NicePlayCore" / PRIVACY, core=True)
    copy_file(PRIVACY_PATH, project / PRIVACY)
    # The companion target also carries a resource bundle for hosts that link static code.
    copy_file(PRIVACY_PATH, out / "Link" / PRIVACY)
    for module in MODULES:
        for file in (IOS / "Sources" / module).glob("*.swift"):
            if file.name != "NPPreview.swift":
                copy_file(file, project / "Sources" / module / file.name)
    write(project / "project.yml", json.dumps(project_spec(swiftpm), indent=2))
    run(project, "xcodegen", "generate")
    if swiftpm:
        selector = ["-project", SDK + ".xcodeproj"]
    else:
        write(project / "Podfile", podfile(SDK, False))
        run(project, "pod", "install")
        selector = ["-workspace", SDK + ".xcworkspace"]
    create = ["xcodebuild", "-create-xcframework"]
    for dest, platform in (("iOS", "device"), ("iOS Simulator", "sim")):
        archive = project / f"{platform}.xcarchive"
        run(project, "xcodebuild", "archive", *selector, "-scheme", SDK,
            "-configuration", "Release", "-destination", f"generic/platform={dest}",
            "-archivePath", str(archive), "CODE_SIGNING_ALLOWED=NO")
        framework = archive / "Products/Library/Frameworks/NicePlaySDK.framework"
        check_privacy(framework / PRIVACY)
        # Fail the assembly if the engine ABI was stripped by the Release build.
        symbols = subprocess.check_output(["xcrun", "nm", "-gU", str(framework / SDK)], text=True)
        for name in ("set_callbacks", "init", "invoke", "query"):
            require(f"_np_bridge_{name}" in symbols, f"Missing iOS bridge: {name}")
        create += ["-framework", str(framework)]
    target = (out / "SPM" if swiftpm else out) / XC
    target.parent.mkdir(parents=True, exist_ok=True)
    run(project, *create, "-output", str(target))
    slices(target)
    if swiftpm:
        lock = project / f"{SDK}.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        pins = {item["identity"].lower(): item["state"]["version"] for item in json.loads(text(lock))["pins"]}
        write(out / "Package.swift", binary_package(pins))
        write(out / "Link/Dependencies.swift", "@_exported import NicePlaySDK\n")
        copy_file(lock, out / "SPM/Package.resolved")
    else:
        write(out / PODSPEC.name, pin_pods(text(project / "Podfile.lock")))
        copy_file(project / "Podfile.lock", out / "Podfile.lock")


def slices(xcframework: Path):
    info = plistlib.loads((xcframework / "Info.plist").read_bytes())
    found = {}
    for lib in info["AvailableLibraries"]:
        identifier = lib["LibraryIdentifier"]
        require(re.fullmatch(r"ios-[\w-]+", identifier) and lib["SupportedPlatform"] == "ios"
                and lib["LibraryPath"] == "NicePlaySDK.framework", "Unexpected XCFramework slice")
        variant = lib.get("SupportedPlatformVariant", "device")
        require(variant in ("device", "simulator") and variant not in found, "Ambiguous platform")
        platform = xcframework / identifier / lib["LibraryPath"]
        require("arm64" in lib["SupportedArchitectures"] and (platform / SDK).is_file() and
                any((platform / "Modules").rglob("*.swiftinterface")), f"Missing interface or arm64: {variant}")
        check_privacy(platform / PRIVACY)
        found[variant] = platform
    require(set(found) == {"device", "simulator"}, "Both device and simulator required")
    return found


def check_contents(out: Path) -> dict:
    files = {}
    # WindowsPath compares case-insensitively. The manifest must be identical
    # when a macOS archive is verified by the Unity packager on Windows.
    for file in sorted(out.rglob("*"), key=lambda p: p.relative_to(out).parts):
        require(not file.is_symlink(), f"Unexpected symlink: {file}")
        if not file.is_file():
            continue
        name = file.relative_to(out).as_posix()
        if file.suffix.lower() == ".swift":
            require(name in {"Package.swift", "Link/Dependencies.swift", "Demo/Sources/DemoApp.swift"},
                    f"Unapproved Swift source: {name}")
        require(file.suffix.lower() not in {".p8", ".p12", ".mobileprovision", ".key", ".pem"},
                f"Private material: {name}")
        if name != "SHA256SUMS":
            files[name] = digest(file)
    return files


def sums(out: Path):
    return "".join(f"{value}  {path}\n" for path, value in check_contents(out).items())


def pod_demo_spec(spec: str):
    # XcodeGen must not also resolve the Swift package when CocoaPods does the linking.
    spec, packages = re.subn(r"(?ms)^packages:\n.*?^targets:", "targets:", spec)
    spec, dependencies = re.subn(r"(?ms)^    dependencies:\n.*?^    settings:", "    settings:", spec)
    require(packages == 1 and dependencies == 1 and "package: NicePlay" not in spec,
            "Unexpected SwiftPM dependency layout in Demo/project.yml")
    return spec


def verify_consumer(work: Path, out: Path, swiftpm: bool, ops_example=None):
    # Build the demo using only the clean CP files. Never export DerivedData or Pods.
    consumer = work / ("demo-spm" if swiftpm else "demo-pods")
    shutil.copytree(out, consumer)
    demo = consumer / "Demo"
    if ops_example is not None:
        copy_file(ops_example, demo / "Sources/OpsExample.swift")
    run(demo, "xcodegen", "generate", "--spec", "project.yml" if swiftpm else "project.cocoapods.yml")
    if swiftpm:
        selector = ["-project", "NicePlayDemo.xcodeproj"]
    else:
        copy_file(demo / "Podfile.example", demo / "Podfile")
        run(demo, "pod", "install")
        selector = ["-workspace", "NicePlayDemo.xcworkspace"]
    for destination in ("iOS Simulator", "iOS"):
        run(demo, "xcodebuild", *selector, "-scheme", "NicePlayDemo", "-configuration", "Release",
            "-destination", f"generic/platform={destination}", "CODE_SIGNING_ALLOWED=NO", "build")


def build_ios(spm_only: bool = False):
    verify_versions()
    target = OUTPUT.with_name(f"{SDK}-SPM-{VERSION}") if spm_only else OUTPUT
    modes = (True,) if spm_only else (False, True)
    target.parent.mkdir(parents=True, exist_ok=True)
    require(not target.exists(), f"Output already exists. Archive it first: {target}")
    with tempfile.TemporaryDirectory(dir=target.parent) as tmp:
        work = Path(tmp)
        out = work / "package"
        for swiftpm in modes:
            compile_framework(work, out, swiftpm)
        for file in ("project.yml", "Sources/Demo.entitlements", "Sources/DemoApp.swift"):
            copy_file(IOS / "Demo" / file, out / "Demo" / file)
        verify_demo(out / "Demo")
        if not spm_only:
            write(out / "Demo/Podfile.example", podfile("NicePlayDemo", True))
            write(out / "Demo/project.cocoapods.yml", pod_demo_spec(text(out / "Demo/project.yml")))
        write(out / "SHA256SUMS", sums(out))
        for swiftpm in modes:
            verify_consumer(work, out, swiftpm)
        out.rename(target)
    print(target)
    return target


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--spm-only", action="store_true", help="Build a standalone SwiftPM distribution without Pods")
    build_ios(parser.parse_args().spm_only)
