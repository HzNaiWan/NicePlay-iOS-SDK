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
  if ($name -eq "NicePlay.Check") {
    $testAssembly = [Reflection.Assembly]::Load($stream.ToArray())
    $testAssembly.GetType("NicePlay.Check").GetMethod("Run").Invoke($null, @())
    Write-Host "Runtime app/environment isolation and consent calls ok"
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
}

$runtimeChecks = @'
using System;
using NicePlay.Internal;
namespace NicePlay {
public class Check : IBridge {
    private static int inits;
    private static string method, payload;
    public void Init(string json) { inits++; }
    public string Query(string name, string args) { return "{}"; }
    public void Invoke(int id, string name, string args) { method = name; payload = args; }
    private static void Reject(Action action, int code) {
        try { action(); }
        catch (NicePlayException e) { if (e.Code == code) return; throw; }
        throw new Exception("Expected NicePlayException " + code);
    }
    public static void Run() {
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
$checked = Build-NicePlayCheck "NicePlay.Check" ($files + @($stubs, $runtimeChecks)) $base
