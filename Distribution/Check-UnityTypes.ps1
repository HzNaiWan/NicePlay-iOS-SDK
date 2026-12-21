#requires -Version 7.2
param([string]$PackagePath)
# Offline SDK/adapter compilation with minimal stand-ins for UnityEngine.
# This does not validate the engine, Editor integration, IL2CPP or player builds.
if (-not (Test-Path (Join-Path $PSHOME 'ref'))) { throw 'PowerShell with Roslyn reference assemblies required.' }
$root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path

$ErrorActionPreference='Stop'
$package = if ($PackagePath) { (Resolve-Path -LiteralPath $PackagePath).Path } else { Join-Path $root 'niceplay-unity' }
if ($PackagePath) {
    $privacy = Join-Path $package 'Native~/PrivacyInfo.xcprivacy'
    $expected = Join-Path $root 'niceplay-ios/Sources/NicePlaySDK/PrivacyInfo.xcprivacy'
    if ((Get-Content -Raw -LiteralPath $privacy).Replace("`r`n","`n") -cne (Get-Content -Raw -LiteralPath $expected).Replace("`r`n","`n")) {
        throw 'UPM privacy manifest differs from the NicePlay SDK manifest.'
    }
}
Add-Type -Path (Join-Path $PSHOME 'Microsoft.CodeAnalysis.dll')
Add-Type -Path (Join-Path $PSHOME 'Microsoft.CodeAnalysis.CSharp.dll')
$base = [Microsoft.CodeAnalysis.MetadataReference[]]@(Get-ChildItem -Path "$PSHOME/ref" -Filter '*.dll' | ForEach-Object { [Microsoft.CodeAnalysis.MetadataReference]::CreateFromFile($_.FullName) })
function Build-NicePlayCheck($name, [string[]]$sources, [Microsoft.CodeAnalysis.MetadataReference[]]$refs){
  $trees = [Microsoft.CodeAnalysis.SyntaxTree[]]@($sources | ForEach-Object { [Microsoft.CodeAnalysis.CSharp.CSharpSyntaxTree]::ParseText($_) })
  $options = [Microsoft.CodeAnalysis.CSharp.CSharpCompilationOptions]::new([Microsoft.CodeAnalysis.OutputKind]::DynamicallyLinkedLibrary)
  $assembly = [Microsoft.CodeAnalysis.CSharp.CSharpCompilation]::Create($name, $trees, $refs, $options)
  $stream=[IO.MemoryStream]::new()
  $status=$assembly.Emit($stream)
  if(-not $status.Success) {throw ($status.Diagnostics -join [Environment]::NewLine)}
  if ($name -like "NicePlay.Check.*") {
    $testAssembly = [Reflection.Assembly]::Load($stream.ToArray())
    $testAssembly.GetType("NicePlay.Check").GetMethod("Run").Invoke($null, @())
    Write-Host "$name checks passed"
  }
  Write-Host "$name ok $($stream.Length) bytes"
  $ref = [Microsoft.CodeAnalysis.MetadataReference]::CreateFromImage($stream.ToArray())
  return $ref
}
$stubs=@'
using System;
namespace UnityEngine {
public class Object {}
public class ScriptableObject:Object {}
public class MonoBehaviour:Object { protected static void DontDestroyOnLoad(Object o){} }
public class GameObject:Object {public GameObject(string name){} public HideFlags hideFlags; public T AddComponent<T>() {return default(T);} }
public enum HideFlags {HideAndDontSave}
public static class Resources {public static Object Load(string key){return null;} public static T Load<T>(string key){return default(T);} }
public static class Debug {public static void Log(object o){} public static void LogWarning(object o){} public static void LogException(Exception e){} }
public static class Application {public static bool isEditor;}
public static class JsonUtility {
    public static T FromJson<T>(string data){
        if (typeof(T).Name != "BoolValue") return default(T);
        var value = Activator.CreateInstance(typeof(T));
        typeof(T).GetField("value").SetValue(value, data == "{\"value\":true}");
        return (T)value;
    }
    public static string ToJson(object obj){return "{}";}
}
public struct Vector2 {}
public struct Vector3 { public Vector3(float x,float y,float z){} }
public struct Rect { public float yMax; public Rect(float x,float y,float width,float height){yMax=y+height;} }
public struct Matrix4x4 { public static Matrix4x4 Scale(Vector3 v)=>default; }
public static class Screen { public static int width,height; public static Rect safeArea; }
public static class Mathf { public static float Max(float a,float b)=>Math.Max(a,b); }
public static class GUI { public static bool enabled; public static Matrix4x4 matrix; }
public static class GUILayout {
    public static void Label(string text){} public static object Height(float h)=>null;
    public static bool Button(string text, object height)=>false;
    public static bool Toggle(bool value,string text)=>value;
    public static void BeginArea(Rect r){} public static void EndArea(){}
    public static Vector2 BeginScrollView(Vector2 v,params object[] args)=>v;
    public static void EndScrollView(){}
}
public class TooltipAttribute:Attribute {public TooltipAttribute(string name){}}
public class HeaderAttribute:Attribute {public HeaderAttribute(string name){}}
public enum RuntimeInitializeLoadType {SubsystemRegistration}
public class RuntimeInitializeOnLoadMethodAttribute:Attribute {public RuntimeInitializeOnLoadMethodAttribute(RuntimeInitializeLoadType type){}}
public class AndroidJavaProxy {public AndroidJavaProxy(string key){}}
public class AndroidJavaObject:IDisposable {public void Dispose(){}}
public class AndroidJavaClass:AndroidJavaObject {
    public AndroidJavaClass(string key){}
    public T GetStatic<T>(string key){return default(T);}
    public void CallStatic(string name, params object[] args){}
    public T CallStatic<T>(string name, params object[] args){return default(T);}
}
namespace Scripting {public class PreserveAttribute:Attribute{}}
}
namespace AOT {public class MonoPInvokeCallbackAttribute:Attribute {public MonoPInvokeCallbackAttribute(Type t){}}}
'@
$unity = Build-NicePlayCheck "UnityEngine" @($stubs) $base
$files = @("NicePlaySDK.cs","NicePlayModels.cs","NicePlayOps.cs","Internal/NicePlayBridge.cs","Internal/NicePlayJson.cs") | ForEach-Object { Get-Content -LiteralPath (Join-Path $package "Runtime/$_") -Raw }
$files += '[assembly: System.Runtime.CompilerServices.InternalsVisibleTo("NicePlay.Runtime")]'
$core=Build-NicePlayCheck "NicePlay.Core" $files ($base+@($unity))
foreach ($platform in @("UNITY_EDITOR","UNITY_ANDROID","UNITY_IOS")){
  Write-Host "Compiling $platform"
  $hostfiles=@("NicePlaySettings.cs","Internal/NativeAdapters.cs") | ForEach-Object { "#define $platform" + [Environment]::NewLine + (Get-Content -LiteralPath (Join-Path $package "Runtime/$_") -Raw) }
  $hostref=Build-NicePlayCheck "NicePlay.Runtime" $hostfiles ($base+@($unity,$core))
  # The 0.3.x compatibility UPM compiles all Runtime files in one source assembly.
  $sourceRef=Build-NicePlayCheck "NicePlay.SourceRuntime.$platform" ($files+$hostfiles) ($base+@($unity))
  $demo = "#define $platform" + [Environment]::NewLine + (Get-Content -LiteralPath (Join-Path $package "Samples~/Demo/NicePlayDemo.cs") -Raw)
  $opsSample = Get-Content -Raw -LiteralPath (Join-Path $root 'docs/5.0/examples/OpsExample.cs')
  $opsRef = Build-NicePlayCheck "NicePlay.OpsExample.$platform" @($opsSample) ($base+@($unity,$sourceRef))
  $sampleRef = Build-NicePlayCheck "NicePlay.Demo.$platform" @($demo) ($base+@($unity,$sourceRef))
}

$runtimeChecks = @'
using System;
using NicePlay.Internal;
namespace NicePlay {
#if UNITY_IOS
public class Check : IIOSBridge {
#else
public class Check : IBridge {
#endif
    private static int lastId;
    private static int inits;
    private static string method, payload;
    public void Init(string json) { inits++; }
    public string Query(string name, string args) {
        if (name == "analytics.adid") return "{\"value\":\"synthetic\"}";
        if (name == "privacy.preferences") return "{\"firebase\":true,\"adjust\":false,\"diagnostics\":true,\"ops\":false}";
        if (name == "analytics.lastDeepLink") return "{\"url\":\"https://promo.example.org/one\"}";
        return "{}";
    }
    public void Invoke(int id, string name, string args) { lastId = id; method = name; payload = args; }
    private static void Reply(string expectedMethod, string expectedPayload, string result) {
        if (method != expectedMethod || payload != expectedPayload) throw new Exception("Unexpected call to " + method + " with " + payload);
        Dispatcher.Result(lastId, 0, result);
        var update = typeof(Dispatcher).GetMethod("Update", System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic);
        update.Invoke(new Dispatcher(), null);
        method = null;
    }
    private static void CheckTracking() {
        method = null;
#if UNITY_IOS
        foreach (bool value in new[] {false, true}) {
            string response = value ? "{\"value\":true}" : "{\"value\":false}";
            var prepare = NicePlaySDK.Analytics.PrepareFirebaseForStartupAsync();
            Reply("analytics.prepareFirebaseForStartup", "{}", response);
            if (!prepare.IsCompleted || prepare.Result != value) throw new Exception("Firebase startup result lost");
            var tracking = NicePlaySDK.Privacy.RequestTrackingAuthorizationAsync();
            Reply("privacy.requestTrackingAuthorization", "{}", response);
            if (!tracking.IsCompleted || tracking.Result != value) throw new Exception("Tracking authorization result lost");
        }
        var ready = NicePlaySDK.Analytics.FirebaseDidConfigureAsync();
        Reply("analytics.firebaseDidConfigure", "{}", "{}");
        if (!ready.IsCompletedSuccessfully) throw new Exception("Firebase configuration notification failed");
#else
        var prepare = NicePlaySDK.Analytics.PrepareFirebaseForStartupAsync();
        var tracking = NicePlaySDK.Privacy.RequestTrackingAuthorizationAsync();
        var ready = NicePlaySDK.Analytics.FirebaseDidConfigureAsync();
        if (method != null || !prepare.IsCompleted || prepare.Result || !tracking.IsCompleted || tracking.Result || !ready.IsCompletedSuccessfully)
            throw new Exception("iOS-only command sent to non-iOS bridge");
#endif
    }
    private static void Reject(Action action, int code) {
        try { action(); }
        catch (NicePlayException e) { if (e.Code == code) return; throw; }
        throw new Exception("Expected NicePlayException " + code);
    }
    private static void CheckGuestPayments() {
        var update = typeof(Dispatcher).GetMethod("Update", System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic);
        var dispatcher = new Dispatcher();
        foreach (bool allowed in new[] { false, true }) {
            var bridge = allowed ? new SimulatedBridge(true) : new SimulatedBridge();
            bridge.Init("{}");
            string Invoke(string command, int expected = 0) {
                int? code = null;
                string json = null;
                var id = Dispatcher.Register((result, payload) => { code = result; json = payload; });
                bridge.Invoke(id, command, "{}");
                update.Invoke(dispatcher, null);
                if (code != expected) throw new Exception(command + " expected " + expected + ", got " + code);
                return json;
            }
            string config = Invoke("start");
            if (config != bridge.Query("initConfig", null) || !config.Contains("\"guestPayEnabled\":" + (allowed ? "true" : "false")))
                throw new Exception("Editor config and guest payment policy disagree");
            Invoke("pay.purchase", NicePlayException.NotLoggedIn);
            Invoke("loginGuest");
            foreach (var command in new[] {"pay.purchase", "pay.purchaseWithMyCard"})
                Invoke(command, allowed ? 0 : 2212);
            Invoke("pay.recoverPurchases");
            Invoke("pay.restorePurchases");
            Invoke("pay.pendingDeliveries");
            Invoke("pay.confirmDelivered");
            Invoke("bind");
            Invoke("pay.purchase");
            Invoke("pay.purchaseWithMyCard");
            Invoke("logout");
            Invoke("pay.purchase", NicePlayException.NotLoggedIn);
        }
    }
    public static void Run() {
        CheckGuestPayments();
        var settings = new NicePlaySettings { debug = true };
        if (settings.ToOptions().requireExplicitConsent || settings.ToOptions().language != "")
            throw new Exception("Incorrect defaults for SDK language or privacy policy");
        settings.language = " zh-Hant ";
        settings.requireExplicitConsent = true;
        if (!settings.ToOptions().requireExplicitConsent || settings.ToOptions().language != "zh-Hant")
            throw new Exception("SDK language or privacy policy not forwarded");
        if (settings.ToOptions().editorGuestPayEnabled ||
            !Attribute.IsDefined(typeof(NicePlayOptions).GetField("editorGuestPayEnabled"), typeof(NonSerializedAttribute)))
            throw new Exception("The editor guest switch must default to off and stay out of native initialization");
#if UNITY_EDITOR
        settings.editorGuestPayEnabled = true;
        if (!settings.ToOptions().editorGuestPayEnabled) throw new Exception("Editor simulation setting was ignored");
#endif
        if (settings.ToOptions().adjustSandbox) throw new Exception("Debug must not select Adjust sandbox");
        settings.debug = false;
        settings.adjustSandbox = true;
        if (!settings.ToOptions().adjustSandbox) throw new Exception("Explicit sandbox was ignored");
        Reject(() => NicePlaySDK.Analytics.SetConsent(true, true), NicePlayException.NotInitialized);
        Reject(() => NicePlaySDK.Analytics.PrepareFirebaseForStartupAsync().GetAwaiter().GetResult(), NicePlayException.NotInitialized);
        Reject(() => NicePlaySDK.Privacy.RequestTrackingAuthorizationAsync().GetAwaiter().GetResult(), NicePlayException.NotInitialized);
        Reject(() => NicePlaySDK.Analytics.FirebaseDidConfigureAsync(), NicePlayException.NotInitialized);
        Reject(() => NicePlaySDK.Analytics.SetConsentAsync(true, true, true).GetAwaiter().GetResult(), NicePlayException.NotInitialized);
        var options = new NicePlayOptions { appId = "game", baseUrl = "https://example.com/api", appKey = "fixture" };
        Reject(() => NicePlaySDK.Init(options), NicePlayException.NotInitialized);
        Dispatcher.CreateNativeBridge = () => new Check();
        NicePlaySDK.Init(options);
        options.baseUrl += "///";
        NicePlaySDK.Init(options);
        options.baseUrl = "https://test.example.com/api";
        Reject(() => NicePlaySDK.Init(options), NicePlayException.BadRequest);
        options.baseUrl = "https://example.com/api";
        options.appId = "other";
        Reject(() => NicePlaySDK.Init(options), NicePlayException.BadRequest);
        if (inits != 1) throw new Exception("Native SDK initialized more than once");
        _ = NicePlaySDK.Pay.PurchaseAsync(new NicePlayPurchase("coins"));
        if (method != "pay.purchase" || payload.Contains("guestPayEnabled") || payload.Contains("editorGuestPayEnabled"))
            throw new Exception("Native purchase must not override the game policy");
        if (NicePlaySDK.Analytics.Adid != "synthetic" || NicePlaySDK.Analytics.LastDeepLink != "https://promo.example.org/one")
            throw new Exception("Adjust bridge query mismatch");
        _ = NicePlaySDK.Analytics.HandleDeepLinkAsync("https://promo.example.org/one");
        if (method != "analytics.handleDeepLink" || payload != "{\"url\":\"https://promo.example.org/one\"}")
            throw new Exception("Adjust deep link payload mismatch");
        _ = NicePlaySDK.Features.SetFloatingAsync(true);
        if (method != "features.setFloating" || payload != "{\"visible\":true}") throw new Exception("Floating mismatch");
        _ = NicePlaySDK.Features.OpenActivityAsync();
        if (method != "features.openWeb" || payload != "{\"page\":\"activity\"}") throw new Exception("Activity mismatch");
        _ = NicePlaySDK.Features.OpenSupportAsync();
        if (method != "privacy.openSupport" || payload != "{}") throw new Exception("Support mismatch");
        method = payload = "";
        NicePlaySDK.Privacy.OpenSupport();
        if (method != "privacy.openSupport" || payload != "{}") throw new Exception("Privacy support mismatch");
        _ = NicePlaySDK.Features.ShareLinkAsync("https://example.test/");
        if (method != "features.share" || !payload.Contains("\"type\":\"link\"")) throw new Exception("Share mismatch");
        _ = NicePlaySDK.Features.ShareImageAsync("image.png");
        if (!payload.Contains("\"type\":\"image\"")) throw new Exception("Image mismatch");
        _ = NicePlaySDK.Features.ShareVideoAsync("movie.mp4");
        if (!payload.Contains("\"type\":\"video\"")) throw new Exception("Video mismatch");
        _ = NicePlaySDK.QrLogin.CreateAsync();
        if (method != "qr.create" || payload != "{}") throw new Exception("QR creation mismatch");
        _ = NicePlaySDK.QrLogin.PollAsync();
        if (method != "qr.poll" || payload != "{}") throw new Exception("QR poll mismatch");
        _ = NicePlaySDK.QrLogin.ConfirmAsync("sample");
        if (method != "qr.confirm" || payload != "{\"qrText\":\"sample\"}") throw new Exception("QR confirmation mismatch");
        _ = NicePlaySDK.QrLogin.PickAndConfirmAsync();
        if (method != "qr.pick") throw new Exception("QR picker mismatch");
        _ = NicePlaySDK.Ads.ShowBannerAsync(true);
        if (method != "ads.showBanner" || payload != "{\"top\":true}") throw new Exception("Banner mismatch");
        _ = NicePlaySDK.Ads.HideBannerAsync();
        if (method != "ads.hideBanner") throw new Exception("Banner close mismatch");
        _ = NicePlaySDK.Ads.LoadAppOpenAsync();
        if (method != "ads.loadAppOpen") throw new Exception("App open preload mismatch");
        _ = NicePlaySDK.Ads.ShowAppOpenAsync("home");
        if (method != "ads.showAppOpen" || payload != "{\"placement\":\"home\"}") throw new Exception("App open mismatch");
        _ = NicePlaySDK.Privacy.RequestConsentAsync();
        if (method != "privacy.requestConsent") throw new Exception("Consent refresh not bridged");
        _ = NicePlaySDK.SetLanguageAsync("zh-Hant");
        Reply("setLanguage", "{\"language\":\"zh-Hant\"}", "{}");
        _ = NicePlaySDK.SetLanguageAsync(null);
        Reply("setLanguage", "{\"language\":\"\"}", "{}");
        _ = NicePlaySDK.Privacy.ShowPreferencesAsync();
        Reply("privacy.showPreferences", "{}", "{}");
        var prefs = NicePlaySDK.Privacy.Preferences;
        if (!prefs.firebase || prefs.adjust || !prefs.diagnostics || prefs.ops)
            throw new Exception("SDK preferences mapped incorrectly");
        prefs.diagnostics = false;
        _ = NicePlaySDK.Privacy.SetPreferencesAsync(prefs);
        Reply("privacy.setPreferences", "{\"firebase\":true,\"adjust\":false,\"diagnostics\":false,\"ops\":false}", "{}");
        foreach (bool firebase in new[] {false, true})
        foreach (bool adjust in new[] {false, true}) {
            NicePlaySDK.Analytics.SetConsent(firebase, adjust);
            string expected = "{\"firebase\":" + (firebase ? "true" : "false") + ",\"adjust\":" + (adjust ? "true" : "false") + "}";
            Reply("analytics.setConsent", expected, "{}");
            foreach (bool diagnostics in new[] {false, true}) {
                string three = expected.TrimEnd('}') + ",\"diagnostics\":" + (diagnostics ? "true" : "false") + "}";
                NicePlaySDK.Analytics.SetConsent(firebase, adjust, diagnostics);
                Reply("analytics.setConsent", three, "{}");
                var sent = NicePlaySDK.Analytics.SetConsentAsync(firebase, adjust, diagnostics);
                if (sent.IsCompleted) throw new Exception("Consent completed before the native callback");
                Reply("analytics.setConsent", three, "{}");
                if (!sent.IsCompletedSuccessfully) throw new Exception("Consent callback failed");
            }
        }
        CheckTracking();
    }
}
}
'@
foreach ($platform in @("UNITY_EDITOR","UNITY_ANDROID","UNITY_IOS")) {
  $define = "#define $platform" + [Environment]::NewLine
  $settings = $define + (Get-Content -LiteralPath (Join-Path $package "Runtime/NicePlaySettings.cs") -Raw)
  $checked = Build-NicePlayCheck "NicePlay.Check.$platform" ($files + @($stubs, $settings, ($define + $runtimeChecks))) $base
}

# Exercise the real export hook on a temporary Android manifest. No Gradle/Editor process is involved.
$androidExportCheck = @'
using System;
using System.IO;
using System.Xml;
namespace UnityEngine { }
namespace UnityEditor.Android {
    public interface IPostGenerateGradleAndroidProject {
        int callbackOrder { get; }
        void OnPostGenerateGradleAndroidProject(string path);
    }
}
namespace UnityEditor.Build {
    public class BuildFailedException : Exception { public BuildFailedException(string message) : base(message) {} }
}
namespace NicePlay.Editor {
    internal class NicePlaySettingsEditor {
        public string admobAppIdAndroid, tiktokHostAndroid = "", tiktokPathAndroid = "";
        internal static readonly NicePlaySettingsEditor instance = new NicePlaySettingsEditor();
        public static NicePlaySettingsEditor Find() { return instance; }
    }
}
namespace NicePlay {
    public class Check {
        public static void Run() {
            const string ns = "http://schemas.android.com/apk/res/android";
            const string key = "com.google.android.gms.ads.APPLICATION_ID";
            const string id = "ca-app-pub-3940256099942544~3347511713";
            var root = Path.Combine(Path.GetTempPath(), "niceplay-export-" + Guid.NewGuid().ToString("N"));
            var library = Path.Combine(root, "unityLibrary");
            var launcher = Directory.CreateDirectory(Path.Combine(root, "launcher")).FullName;
            var dir = Directory.CreateDirectory(Path.Combine(library, "src", "main"));
            var gradle = Path.Combine(launcher, "build.gradle");
            var libraryGradle = Path.Combine(library, "build.gradle");
            var xml = Path.Combine(dir.FullName, "AndroidManifest.xml");
            try {
                File.WriteAllText(xml, "<manifest xmlns:android=\"" + ns + "\"><application/></manifest>");
                const string originalGradle = "android.defaultConfig.manifestPlaceholders += [otherPlugin: 'keep']\n";
                File.WriteAllText(gradle, originalGradle);
                File.WriteAllText(libraryGradle, "// library");
                var hook = new Editor.NicePlayAndroidPostProcess();
                foreach (var value in new[] { null, "", " \t", " " + id + " ", id, null, "\n" }) {
                    var original = File.ReadAllText(xml);
                    Editor.NicePlaySettingsEditor.instance.admobAppIdAndroid = value;
                    hook.OnPostGenerateGradleAndroidProject(library);
                    if (string.IsNullOrWhiteSpace(value)) {
                        if (original != File.ReadAllText(xml)) throw new Exception("Empty AdMob setting changed the manifest");
                        continue;
                    }
                    var parsed = new XmlDocument();
                    parsed.Load(xml);
                    var entries = parsed.SelectNodes("/manifest/application/meta-data");
                    var entry = entries[0] as XmlElement;
                    if (entries.Count != 1 || entry.GetAttribute("name", ns) != key || entry.GetAttribute("value", ns) != id)
                        throw new Exception("Expected one trimmed AdMob app ID");
                }
                var settings = Editor.NicePlaySettingsEditor.instance;
                var defaults = File.ReadAllText(gradle);
                if (!defaults.Contains("niceplayTiktokHost: 'tiktok.invalid'") || !defaults.Contains("niceplayTiktokPath: '/niceplay/tiktok'"))
                    throw new Exception("TikTok defaults missing in launcher");
                settings.tiktokHostAndroid = " Login.Example.org ";
                settings.tiktokPathAndroid = "/integration/tiktok";
                hook.OnPostGenerateGradleAndroidProject(library);
                var custom = File.ReadAllText(gradle);
                hook.OnPostGenerateGradleAndroidProject(library);
                if (!custom.StartsWith(originalGradle) || custom.Contains("tiktok.invalid") ||
                    !custom.Contains("niceplayTiktokHost: 'login.example.org'") || !custom.Contains("niceplayTiktokPath: '/integration/tiktok'") ||
                    custom != File.ReadAllText(gradle) || File.ReadAllText(libraryGradle) != "// library")
                    throw new Exception("Custom TikTok launcher placeholders not applied idempotently");
                settings.tiktokHostAndroid = "https://login.example.org";
                try {
                    hook.OnPostGenerateGradleAndroidProject(library);
                    throw new Exception("Accepted a URL instead of a TikTok host");
                } catch (UnityEditor.Build.BuildFailedException) {}
                settings.tiktokHostAndroid = null;
                settings.tiktokPathAndroid = null;
                hook.OnPostGenerateGradleAndroidProject(library);
                if (defaults != File.ReadAllText(gradle)) throw new Exception("Clearing TikTok settings retained previous channel");
            } finally {
                File.Delete(xml);
                File.Delete(gradle);
                File.Delete(libraryGradle);
                Directory.Delete(dir.FullName);
                Directory.Delete(Path.Combine(library, "src"));
                Directory.Delete(library);
                Directory.Delete(launcher);
                Directory.Delete(root);
            }
        }
    }
}
'@
$androidHook = '#define UNITY_ANDROID' + [Environment]::NewLine + (Get-Content -LiteralPath (Join-Path $package 'Editor/NicePlayAndroidPostProcess.cs') -Raw)
$checked = Build-NicePlayCheck 'NicePlay.Check.ExportAndroid' @($androidHook, $androidExportCheck) $base
Write-Host 'Optional AdMob and TikTok launcher export ok'

# Execute the real iOS export callback. Replace Xcode objects with an in-memory
# plist and inert project writer, keeping file selection and copy on disk.
$iosExportCheck = @'
using System;
using System.IO;
using UnityEditor;
using UnityEditor.iOS.Xcode;
using NicePlay.Editor;
namespace UnityEngine { public static class Application { public static string productName = "Fixture"; } }
namespace UnityEditor {
    public enum BuildTarget { iOS }
    public enum iOSSdkVersion { DeviceSDK, SimulatorSDK }
    public static class PlayerSettings { public static class iOS { public static iOSSdkVersion sdkVersion; } }
    namespace Callbacks { public class PostProcessBuildAttribute : Attribute { public PostProcessBuildAttribute(int priority) {} } }
    namespace Build { public class BuildFailedException : Exception { public BuildFailedException(string message) : base(message) {} } }
    namespace PackageManager {
        public class PackageInfo {
            public static PackageInfo package = new PackageInfo();
            public static PackageInfo FindForAssembly(System.Reflection.Assembly assembly) => package;
            public string resolvedPath;
        }
    }
    namespace iOS.Xcode {
        public enum PBXSourceTree { Source }
        public class PBXProject {
            public static string GetPBXProjectPath(string path) => path;
            public string GetUnityMainTargetGuid() => "app";
            public string GetUnityFrameworkTargetGuid() => "framework";
            public void ReadFromFile(string path) {}
            public void WriteToFile(string path) {}
            public static readonly System.Collections.Generic.HashSet<string> files = new System.Collections.Generic.HashSet<string>();
            public static bool accelerates, swift;
            public string FindFileGuidByProjectPath(string path) => files.Contains(path) ? path : null;
            public void AddFrameworkToProject(string target, string name, bool weak) {
                if (target != "framework" || name != "Accelerate.framework" || weak) throw new Exception("Invalid framework");
                accelerates = true;
            }
            public string AddFile(string a, string b, PBXSourceTree tree) => a;
            public void AddFileToBuild(string target, string guid) {
                string expected = guid.EndsWith(".bundle", StringComparison.Ordinal) ? "app" : "framework";
                if (target != expected || !files.Add(guid)) throw new Exception("Wrong or duplicate target for " + guid);
            }
            public void UpdateBuildProperty(string target, string key, string[] add, string[] remove) {}
            public void SetBuildProperty(string target, string key, string value) {
                if (target == "framework" && key == "SWIFT_VERSION" && value == "5.0") swift = true;
            }
        }
        public class ProjectCapabilityManager {
            public ProjectCapabilityManager(string path, string file, string name, string guid) {}
            public void AddSignInWithApple() {}
            public void WriteToFile() {}
        }
        public class PlistDocument {
            public static PlistElementDict original, written;
            public PlistElementDict root = new PlistElementDict();
            public void ReadFromFile(string path) { root = original; }
            public void WriteToFile(string path) {
                if (path.EndsWith("NicePlaySDKPrivacy.bundle/Info.plist".Replace('/', Path.DirectorySeparatorChar))) {
                    if (!Equals(root.values["CFBundlePackageType"], "BNDL") ||
                        !Equals(root.values["CFBundleIdentifier"], "com.niceplay.sdk.privacy"))
                        throw new Exception("Invalid NicePlay privacy bundle metadata");
                    File.WriteAllText(path, "BNDL");
                } else written = root;
            }
        }
        public class PlistElementDict {
            public readonly System.Collections.Generic.Dictionary<string,object> values = new System.Collections.Generic.Dictionary<string,object>();
            public void SetBoolean(string k,bool v) { values[k] = v; }
            public void SetString(string k,string v) { values[k] = v; }
            public PlistElementDict this[string key] => null;
            public PlistElementDict AsArray() => this;
            public PlistElementDict CreateArray(string key) => this;
            public PlistElementDict AddDict() => this;
            public void AddString(string s) {}
        }
    }
}
namespace NicePlay.Editor {
    public class NicePlaySettingsEditor {
        public string admobAppIdIOS, trackingUsageDescription, googleClientIdIOS, facebookAppIdIOS, facebookClientTokenIOS, facebookDisplayNameIOS, tiktokClientKeyIOS;
        public bool signInWithApple;
        public static NicePlaySettingsEditor settings = new NicePlaySettingsEditor();
        public static NicePlaySettingsEditor Find() => settings;
    }
}
namespace NicePlay {
    public static class Check {
        public static void Run() {
            var keys = new[] {
                "FIREBASE_ANALYTICS_COLLECTION_ENABLED", "FirebaseCrashlyticsCollectionEnabled",
                "GOOGLE_ANALYTICS_DEFAULT_ALLOW_ANALYTICS_STORAGE", "GOOGLE_ANALYTICS_DEFAULT_ALLOW_AD_STORAGE",
                "GOOGLE_ANALYTICS_DEFAULT_ALLOW_AD_USER_DATA", "GOOGLE_ANALYTICS_DEFAULT_ALLOW_AD_PERSONALIZATION_SIGNALS",
                "GOOGLE_ANALYTICS_IDFV_COLLECTION_ENABLED", "FirebaseAutomaticScreenReportingEnabled",
                "GOOGLE_ANALYTICS_REGISTRATION_WITH_AD_NETWORK_ENABLED"
            };
            string folder = Path.Combine(Path.GetTempPath(), "np-export-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(folder);
            try {
                const string privacyName = "PrivacyInfo.xcprivacy";
                const string privacyBundle = "Libraries/NicePlay/NicePlaySDKPrivacy.bundle";
                var pkg = @"__UPM_ROOT__";
                if (pkg.Length == 0) {
                    pkg = folder;
                    Directory.CreateDirectory(Path.Combine(pkg, "Native~"));
                    File.WriteAllText(Path.Combine(pkg, "Native~", privacyName), "fixture");
                }
                UnityEditor.PackageManager.PackageInfo.package.resolvedPath = pkg;
                var metadata = File.ReadAllText(Path.Combine(pkg, "Native~", privacyName));
                File.WriteAllText(Path.Combine(folder, privacyName), "host");
                var other = Directory.CreateDirectory(Path.Combine(folder, "OtherSDK.bundle"));
                File.WriteAllText(Path.Combine(other.FullName, privacyName), "other");
                foreach (var slice in new[] { "device", "simulator" }) {
                    bool device = slice == "device";
                    PlayerSettings.iOS.sdkVersion = device ? iOSSdkVersion.DeviceSDK : iOSSdkVersion.SimulatorSDK;
#if !NICEPLAY_SOURCE_DISTRIBUTION
                    var source = Directory.CreateDirectory(Path.Combine(folder, "Native~", slice));
                    File.WriteAllText(Path.Combine(source.FullName, "libNicePlaySDK.a"), slice);
#endif
                    NicePlaySettingsEditor.settings.trackingUsageDescription = device ? "  " : "  purpose  ";
                    var plist = PlistDocument.original = new PlistElementDict();
                    PlistDocument.written = null;
                    if (device) {
                        plist.SetString("NSUserTrackingUsageDescription", "existing");
                        foreach (var key in keys) plist.SetBoolean(key, true);
                    }
                    PBXProject.swift = PBXProject.accelerates = false;
                    NicePlayIOSPostProcess.OnPostProcessBuild(BuildTarget.iOS, folder);
                    NicePlayIOSPostProcess.OnPostProcessBuild(BuildTarget.iOS, folder);
                    var bundle = Path.Combine(folder, privacyBundle);
                    if (!PBXProject.files.Contains(privacyBundle) || !PBXProject.swift ||
                        File.ReadAllText(Path.Combine(bundle, privacyName)) != metadata ||
                        File.ReadAllText(Path.Combine(bundle, "Info.plist")) != "BNDL" ||
                        File.ReadAllText(Path.Combine(folder, privacyName)) != "host" ||
                        File.ReadAllText(Path.Combine(other.FullName, privacyName)) != "other")
                        throw new Exception("Incorrect privacy bundle or overwritten host resources");
                    var result = PlistDocument.written.values;
                    foreach (var key in keys)
                        if (!Equals(result[key], false)) throw new Exception("Unsafe export default for " + key);
                    if (!Equals(result["GADDelayAppMeasurementInit"], true) ||
                        !Equals(result["NSUserTrackingUsageDescription"], device ? "existing" : "purpose"))
                        throw new Exception("Unexpected ad or tracking setup");
#if NICEPLAY_SOURCE_DISTRIBUTION
                    var sources = Directory.GetFiles(Path.Combine(pkg, "Plugins/iOS/NicePlay"), "*.swift");
                    if (sources.Length < 5 || !PBXProject.accelerates || PBXProject.files.Count != sources.Length + 1)
                        throw new Exception("Incorrect Swift source targets");
                    foreach (var file in sources) {
                        var relative = "Libraries/NicePlay/" + Path.GetFileName(file);
                        if (!PBXProject.files.Contains(relative) || File.ReadAllText(file) != File.ReadAllText(Path.Combine(folder, relative)))
                            throw new Exception("Missing Swift file " + relative);
                    }
#else
                    if (PBXProject.files.Count != 3 || File.ReadAllText(Path.Combine(folder, "Libraries", "NicePlay", "libNicePlaySDK.a")) != slice)
                        throw new Exception("Wrong archive for " + slice);
#endif
                }
            }
            finally { Directory.Delete(folder, true); }
        }
    }
}
'@
$iosHook = '#define UNITY_IOS' + [Environment]::NewLine + (Get-Content -LiteralPath (Join-Path $package 'Editor/NicePlayIOSPostProcess.cs') -Raw)
$inputRoot = ''
if ($PackagePath) {
    if ($iosHook -notmatch '(?m)^#define NICEPLAY_SOURCE_DISTRIBUTION\s*$') { throw 'Expected extracted Swift source UPM.' }
    $iosExportCheck = '#define NICEPLAY_SOURCE_DISTRIBUTION' + [Environment]::NewLine + $iosExportCheck
    $inputRoot = $package.Replace('"', '""')
}
$iosExportCheck = $iosExportCheck.Replace('__UPM_ROOT__', $inputRoot)
$checked = Build-NicePlayCheck 'NicePlay.Check.ExportIOS' @($iosHook, $iosExportCheck) $base
