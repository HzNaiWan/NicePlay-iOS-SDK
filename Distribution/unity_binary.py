"""Package a managed runtime with the actual Android and iOS release binaries."""
from __future__ import annotations

import gzip
import hashlib
import json
import os
import re
import shutil
import tarfile
import tempfile
import xml.etree.ElementTree as ET
import zipfile
from io import BytesIO
from pathlib import Path

from binary import (ROOT, UNITY, VERSION, OUTPUT, XC, SDK, PODSPEC, require, text, write,
                    copy_file, digest, sums, slices, run, verify_versions, PRIVACY)

MAVEN = ROOT / "niceplay-android/build/4.0/repository/com/niceplay"
ARCHIVE = f"com.niceplay.sdk-{VERSION}.tgz"
CORE = ("NicePlaySDK.cs", "NicePlayModels.cs", "NicePlayOps.cs", "Internal/NicePlayJson.cs", "Internal/NicePlayBridge.cs")
GLUE = ("Runtime/Internal/NativeAdapters.cs", "Runtime/NicePlaySettings.cs",
        "Runtime/NicePlay.Runtime.asmdef", "Editor/NicePlay.Editor.asmdef",
        "Editor/NicePlaySettingsEditor.cs", "Editor/NicePlayAndroidPostProcess.cs",
        "Editor/NicePlayIOSPostProcess.cs", "Editor/NicePlayDependencies.xml")
DLL = "NicePlay.Core.dll"
ADJUST_BRIDGE = (b"privacy.requestConsent", b"analytics.handleDeepLink", b"analytics.attributionChanged", b"analytics.lastDeepLink",
                 b"analytics.attribution", b"analytics.deepLink")
FEATURE_BRIDGE = (b"features.setFloating", b"features.openWeb", b"features.share", b"qr.create",
                  b"qr.poll", b"qr.confirm", b"qr.pick", b"ads.showBanner", b"ads.hideBanner",
                  b"ads.loadAppOpen", b"ads.showAppOpen")
IOS_PRIVACY_BRIDGE = (b"privacy.requestTrackingAuthorization", b"analytics.prepareFirebaseForStartup",
                      b"analytics.firebaseDidConfigure")


def editor(unity: Path, cwd: Path, *args):
    run(cwd, str(unity), "-batchmode", "-nographics", "-quit", "-logFile", "-", *args)


def compile_managed(unity: Path, work: Path):
    # Fresh editor project, with no game settings or Editor scripts. All native
    # bindings compile in the host's NicePlay.Runtime asmdef for its actual platform.
    project = work / "Compile"
    editor(unity, work, "-createProject", str(project))
    core = project / "Assets/Core"
    for file in CORE:
        copy_file(UNITY / "Runtime" / file, core / file)
    write(core / "NicePlay.Core.asmdef", json.dumps({"name": "NicePlay.Core"}))
    write(core / "Friend.cs", '[assembly: System.Runtime.CompilerServices.InternalsVisibleTo("NicePlay.Runtime")]\n')
    editor(unity, work, "-projectPath", str(project))
    dll = project / "Library/ScriptAssemblies" / DLL
    require(dll.is_file() and dll.read_bytes().startswith(b"MZ"), "Missing managed SDK assembly")
    return dll


def verify_import(unity: Path, work: Path, tgz: Path):
    project = work / "Consumer"
    editor(unity, work, "-createProject", str(project))
    manifest = project / "Packages/manifest.json"
    data = json.loads(text(manifest))
    data["dependencies"]["com.niceplay.sdk"] = tgz.as_uri()
    write(manifest, json.dumps(data))
    copy_file(UNITY / "Samples~/Demo/NicePlayDemo.cs", project / "Assets/NicePlayDemo.cs")
    editor(unity, work, "-projectPath", str(project))
    for name in ("NicePlay.Runtime", "NicePlay.Editor", "Assembly-CSharp"):
        require((project / f"Library/ScriptAssemblies/{name}.dll").is_file(), f"Import missing {name}")


def plugin_meta(name: str, managed=False):
    guid = hashlib.sha256(("niceplay-4/" + name).encode("ascii")).hexdigest()[:32]
    return f"""fileFormatVersion: 2
guid: {guid}
PluginImporter:
  externalObjects: {{}}
  serializedVersion: 2
  isPreloaded: 0
  isOverridable: 0
  isExplicitlyReferenced: 0
  validateReferences: 1
  platformData:
  - first:
      Any:
    second:
      enabled: {int(managed)}
      settings: {{}}
  - first:
      Android: Android
    second:
      enabled: 1
      settings: {{}}
"""


def prep_pods(spec: Path, xml: Path):
    pins = dict(re.findall(r"s\.dependency '([^']+)', '([\w.-]+)'", text(spec)))
    tree = ET.parse(xml)
    nodes = tree.findall("./iosPods/iosPod")
    require(pins and set(pins) == {n.attrib["name"] for n in nodes},
            "CocoaPods pins missing or SDK and EDM4U dependencies differ")
    for node in nodes:
        node.set("version", pins[node.attrib["name"]])
    tree.write(xml, encoding="utf-8", xml_declaration=True)


def check_android(aar: Path, jar: Path):
    with zipfile.ZipFile(aar) as bundle:
        with zipfile.ZipFile(BytesIO(bundle.read("classes.jar"))) as compiled:
            bridge = "com/niceplay/sdk/bridge/NicePlayBridge.class"
            require(bridge in compiled.namelist(), "Android bridge missing from AAR")
            code = compiled.read(bridge)
            require(b"analytics.setConsent" in code and b"legacyStorageBaseUrl" not in code,
                    "Android bridge does not implement the first release contract")
            code += b"".join(compiled.read(n) for n in compiled.namelist()
                             if n.startswith(bridge[:-6] + "$") and n.endswith(".class"))
            require(all(key in code for key in ADJUST_BRIDGE + FEATURE_BRIDGE + (b"analytics.adid",)),
                    "Android bridge lacks the required native bridge commands")
        # Older builds use the same SDK version but leave Google's pre-Application initializer active.
        require("AndroidManifest.xml" in bundle.namelist(), "Android manifest missing from AAR")
        app = ET.fromstring(bundle.read("AndroidManifest.xml"))
        ns = "{http://schemas.android.com/apk/res/android}"
        providers = [node for node in app.findall("./application/provider")
                     if node.get(ns + "name") == "com.google.android.gms.ads.MobileAdsInitProvider"]
        require(len(providers) == 1 and providers[0].get(ns + "enabled") == "false"
                and providers[0].get(ns + "authorities") == "${applicationId}.mobileadsinitprovider",
                "Android AAR must disable the AdMob startup provider")
        links = [data for activity in app.findall("./application/activity")
                 if activity.get(ns + "name") == "com.niceplay.sdk.auth.NpAuthActivity"
                 for data in activity.findall("./intent-filter/data")]
        require(len(links) == 1 and links[0].get(ns + "scheme") == "https"
                and links[0].get(ns + "host") == "${niceplayTiktokHost}"
                and links[0].get(ns + "pathPrefix") == "${niceplayTiktokPath}",
                "Android AAR must preserve TikTok placeholders for the Unity launcher")
    with zipfile.ZipFile(jar) as core:
        require("com/niceplay/sdk/core/NpClient.class" in core.namelist(), "Missing Android core JAR")
        order = "com/niceplay/sdk/core/NpOrder.class"
        require(order in core.namelist() and b"adjustClientVersion" in core.read(order),
                "Android core lacks the Adjust purchase version")


def stage(directory: Path, dll: Path, ios: Path, maven: Path):
    require(text(ios / "SHA256SUMS") == sums(ios), "iOS checksums failed")
    require(f"s.version = '{VERSION}'" in text(ios / PODSPEC.name), "iOS delivery version mismatch")
    libs = slices(ios / XC)
    copy_file(libs["device"] / PRIVACY, directory / "Native~" / PRIVACY)
    aar = maven / f"niceplay-sdk/{VERSION}/niceplay-sdk-{VERSION}.aar"
    jar = maven / f"niceplay-core/{VERSION}/niceplay-core-{VERSION}.jar"
    check_android(aar, jar)
    for file in GLUE + ("package.json",):
        for suffix in ("", ".meta"):
            copy_file(UNITY / (file + suffix), directory / (file + suffix))
    for folder in ("Editor", "Runtime", "Runtime/Internal", "Plugins", "Plugins/Android"):
        copy_file(UNITY / (folder + ".meta"), directory / (folder + ".meta"))
    demo = "Samples~/Demo/NicePlayDemo.cs"
    copy_file(UNITY / demo, directory / demo)
    prep_pods(ios / PODSPEC.name, directory / "Editor/NicePlayDependencies.xml")
    for variant, source in libs.items():
        code = (source / SDK).read_bytes()
        require(all(key in code for key in ADJUST_BRIDGE + FEATURE_BRIDGE + IOS_PRIVACY_BRIDGE + (b"adjustClientVersion",)),
                f"iOS {variant} lacks the required native bridge commands")
        copy_file(source / SDK, directory / f"Native~/{variant}/libNicePlaySDK.a")
    for source, name in ((dll, f"Runtime/{DLL}"), (aar, "Plugins/Android/niceplay-sdk.aar"),
                         (jar, "Plugins/Android/niceplay-core.jar")):
        copy_file(source, directory / name)
        write(directory / (name + ".meta"), plugin_meta(name, source == dll))


def archive(directory: Path, target: Path):
    # Exclude the host's uid, absolute paths and build time from package metadata.
    with target.open("xb") as stream, gzip.GzipFile(fileobj=stream, filename="", mode="wb", mtime=0) as gz:
        with tarfile.open(mode="w", fileobj=gz) as output:
            for file in sorted(directory.rglob("*")):
                if file.is_dir():
                    continue
                relative = file.relative_to(directory).as_posix()
                require(file.is_file() and not file.is_symlink(), f"Unexpected path: {relative}")
                require(file.suffix != ".swift" and
                        (file.suffix != ".cs" or relative in GLUE or relative == "Samples~/Demo/NicePlayDemo.cs"),
                        f"Unexpected implementation source: {relative}")
                info = tarfile.TarInfo("package/" + relative)
                info.size = file.stat().st_size
                with file.open("rb") as content:
                    output.addfile(info, content)


def build_unity():
    verify_versions()
    unity = Path(os.environ.get("UNITY_EDITOR", "")).resolve()
    require(unity.is_file(), "Set UNITY_EDITOR to the Unity executable")
    target = UNITY / "dist" / ARCHIVE
    target.parent.mkdir(parents=True, exist_ok=True)
    require(not target.exists(), f"Output already exists. Archive it first: {target}")
    require((OUTPUT / "SHA256SUMS").is_file() and MAVEN.is_dir(), "Build iOS and Android first")
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        dll = compile_managed(unity, work)
        stage(work / "package", dll, OUTPUT, MAVEN)
        archive(work / "package", work / ARCHIVE)
        verify_import(unity, work, work / ARCHIVE)
        shutil.move(str(work / ARCHIVE), target)
    write(target.with_name(ARCHIVE + ".sha256"), f"{digest(target)}  {ARCHIVE}\n")
    print(target)


if __name__ == "__main__":
    build_unity()
