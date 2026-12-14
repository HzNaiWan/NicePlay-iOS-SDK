#requires -Version 7.2
# Offline SDK/adapter compilation with minimal stand-ins for UnityEngine.
# This does not validate the engine, Editor integration, IL2CPP or player builds.
if (-not (Test-Path (Join-Path $PSHOME 'ref'))) { throw 'PowerShell with Roslyn reference assemblies required.' }
$root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path

$ErrorActionPreference='Stop'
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
    Write-Host "Runtime isolation, consent, guest payment and six feature contracts ok"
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
public static class JsonUtility {public static T FromJson<T>(string data){return default(T);} public static string ToJson(object obj){return "{}";} }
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
$files = @("NicePlaySDK.cs","NicePlayModels.cs","Internal/NicePlayBridge.cs","Internal/NicePlayJson.cs") | ForEach-Object { Get-Content -LiteralPath (Join-Path $root "niceplay-unity/Runtime/$_") -Raw }
$files += '[assembly: System.Runtime.CompilerServices.InternalsVisibleTo("NicePlay.Runtime")]'
$core=Build-NicePlayCheck "NicePlay.Core" $files ($base+@($unity))
foreach ($platform in @("UNITY_EDITOR","UNITY_ANDROID","UNITY_IOS")){
  Write-Host "Compiling $platform"
  $hostfiles=@("NicePlaySettings.cs","Internal/NativeAdapters.cs") | ForEach-Object { "#define $platform" + [Environment]::NewLine + (Get-Content -LiteralPath (Join-Path $root "niceplay-unity/Runtime/$_") -Raw) }
  $hostref=Build-NicePlayCheck "NicePlay.Runtime" $hostfiles ($base+@($unity,$core))
  # The 0.3.x compatibility UPM compiles all Runtime files in one source assembly.
  $sourceRef=Build-NicePlayCheck "NicePlay.SourceRuntime.$platform" ($files+$hostfiles) ($base+@($unity))
}

$runtimeChecks = @'
using System;
using NicePlay.Internal;
namespace NicePlay {
public class Check : IBridge {
    private static int inits;
    private static string method, payload;
    public void Init(string json) { inits++; }
    public string Query(string name, string args) {
        if (name == "analytics.adid") return "{\"value\":\"synthetic\"}";
        if (name == "analytics.lastDeepLink") return "{\"url\":\"https://promo.example.org/one\"}";
        return "{}";
    }
    public void Invoke(int id, string name, string args) { method = name; payload = args; }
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
        if (method != "features.openWeb" || payload != "{\"page\":\"support\"}") throw new Exception("Support mismatch");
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
        foreach (bool firebase in new[] {false, true})
        foreach (bool adjust in new[] {false, true}) {
            NicePlaySDK.Analytics.SetConsent(firebase, adjust);
            string expected = "{\"firebase\":" + (firebase ? "true" : "false") + ",\"adjust\":" + (adjust ? "true" : "false") + "}";
            if (method != "analytics.setConsent" || payload != expected) throw new Exception("Consent payload mismatch");
        }
    }
}
}
'@
foreach ($platform in @("UNITY_EDITOR","UNITY_ANDROID","UNITY_IOS")) {
  $define = "#define $platform" + [Environment]::NewLine
  $settings = $define + (Get-Content -LiteralPath (Join-Path $root "niceplay-unity/Runtime/NicePlaySettings.cs") -Raw)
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
            var dir = Directory.CreateDirectory(Path.Combine(root, "src", "main"));
            var xml = Path.Combine(dir.FullName, "AndroidManifest.xml");
            try {
                File.WriteAllText(xml, "<manifest xmlns:android=\"" + ns + "\"><application/></manifest>");
                var hook = new Editor.NicePlayAndroidPostProcess();
                foreach (var value in new[] { null, "", " \t", " " + id + " ", id, null, "\n" }) {
                    var original = File.ReadAllText(xml);
                    Editor.NicePlaySettingsEditor.instance.admobAppIdAndroid = value;
                    hook.OnPostGenerateGradleAndroidProject(root);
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
            } finally {
                File.Delete(xml);
                Directory.Delete(dir.FullName);
                Directory.Delete(Path.Combine(root, "src"));
                Directory.Delete(root);
            }
        }
    }
}
'@
$androidHook = '#define UNITY_ANDROID' + [Environment]::NewLine + (Get-Content -LiteralPath (Join-Path $root 'niceplay-unity/Editor/NicePlayAndroidPostProcess.cs') -Raw)
$checked = Build-NicePlayCheck 'NicePlay.Check.ExportAndroid' @($androidHook, $androidExportCheck) $base
Write-Host 'Optional AdMob Android manifest export ok'
