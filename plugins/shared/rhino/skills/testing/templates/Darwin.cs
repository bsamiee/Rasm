using System.Collections.Immutable;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using CoreFoundation;
using Foundation;
using Rhino;
using Rhino.Runtime.InProcess;
using RhinoInside;

[assembly: SupportedOSPlatform("macos")]

namespace Tests;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed partial class ScratchProfile : IDisposable {

    // --- [PROFILE]

    internal const string Root = "RHINO_TEST_SCRATCH";
    internal const string Preferences = "RHINO_TEST_PREFERENCES";
    internal const string Alerts = "RHINO_TEST_ALERTS";

    private static readonly ImmutableArray<string> Variables = [Root, "HOME", "CFFIXED_USER_HOME", Preferences, Alerts];

    private readonly DirectoryInfo home = Directory.CreateTempSubdirectory("rhino-test-");

    internal ScratchProfile(int major) {
        try {
            string owner = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
            DirectoryInfo data = home.CreateSubdirectory(Path.Combine("Library", "Application Support"));
            string release = string.Create(CultureInfo.InvariantCulture, $"{major}.0");
            string mcNeel = Path.Combine("McNeel", "Rhinoceros", release);
            string[] seeds = [Path.Combine("McNeel", "RegInfo.json"), Path.Combine(mcNeel, "License Manager"), Path.Combine(mcNeel, "keypairs")];
            foreach (string file in seeds
                         .Select(seed => Path.Combine(owner, seed))
                         .SelectMany(static source => File.Exists(source) ? [source] : Directory.Exists(source) ? Directory.EnumerateFiles(source, "*", SearchOption.AllDirectories) : [])) {
                FileInfo target = new(Path.Combine(data.FullName, Path.GetRelativePath(owner, file)));
                target.Directory?.Create();
                File.Copy(file, target.FullName);
            }
            string preferences = Path.Combine(home.CreateSubdirectory(Path.Combine("Library", "Preferences")).FullName, AppDomain.CurrentDomain.FriendlyName);
            SetVariables([home.FullName, home.FullName, home.FullName, preferences, Path.Combine(home.FullName, "alerts.log")]);
            Environment.CurrentDirectory = home.FullName;
        } catch {
            Dispose();
            throw;
        }
    }

    public void Dispose() => home.Delete(recursive: true);

    private static void SetVariables(string[] values) {
        foreach ((string key, string value) in Variables.Zip(values)) {
            if (Set(key, value, overwrite: 1) < 0)
                throw new Win32Exception(Marshal.GetLastPInvokeError(), $"Could not set {key} for the Rhino test profile.");
            Environment.SetEnvironmentVariable(key, value);
        }
    }

    // --- [INTEROP]

    [LibraryImport("libc", EntryPoint = "setenv", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial int Set(string name, string value, int overwrite);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class RhinoProcess {

    // --- [LIFETIME]

    private static partial IDisposable? Prepare(string application) {
        if (!Directory.Exists(application))
            throw new DirectoryNotFoundException($"Rhino application bundle '{application}' is missing.");

        if (Environment.GetEnvironmentVariable(ScratchProfile.Root) is { } inherited) {
            Environment.CurrentDirectory = inherited;
            InstallBackground();
            Resolver.Initialize(application);
            return null;
        }

        ScratchProfile profile = new(SdkBuild.Major);
        try {
            InstallBackground();
            Resolver.Initialize(application);
            return profile;
        } catch {
            profile.Dispose();
            throw;
        }
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static partial IDisposable? Reserve() {
        FileStream lease = new(Path.Combine(Path.GetTempPath(), "rhino-test-host.lock"), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
        try {
            string executable = Directory.EnumerateFiles(Path.Combine(Option("RhinoApplication"), "Contents", "MacOS")).Single();
            int[] interactive = [.. Process.GetProcessesByName(Path.GetFileName(executable)).Where(process => string.Equals(process.MainModule?.FileName, executable, StringComparison.Ordinal)).Select(static process => process.Id)];
            return interactive.Length is 0
                ? lease
                : throw new InvalidOperationException($"Interactive {executable} is running (PID {string.Join(", ", interactive)}); the test host cannot share its Cloud Zoo lease.");
        } catch {
            lease.Dispose();
            throw;
        }
    }

    private static void InstallBackground() => Install(Required(ScratchProfile.Preferences), Required(ScratchProfile.Alerts));

    private static string Required(string variable) =>
        Environment.GetEnvironmentVariable(variable) ?? throw new InvalidOperationException($"{variable} is unset for the background library.");

    [LibraryImport("libbackground.dylib", EntryPoint = "rhino_test_install", StringMarshalling = StringMarshalling.Utf8)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]
    private static partial void Install(string preferences, string alerts);

    [LibraryImport("libbackground.dylib", EntryPoint = "rhino_test_license_progress_set")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]
    private static partial void SetLicenseProgress(int active);

    static partial void RequestWindowedLicense() {
        SetLicenseProgress(1);
        try {
            if (!RhinoApp.RefreshRhinoLicense())
                throw new InvalidOperationException($"The embedded Rhino host could not refresh its {RhinoApp.NodeType} license.");
        } finally {
            SetLicenseProgress(0);
        }
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static partial void Pump(RhinoCore core, Task tests) {
        if (tests.IsCompleted)
            return;

        CFRunLoop loop = CFRunLoop.Main;
        tests.ConfigureAwait(false).GetAwaiter().UnsafeOnCompleted(() => DispatchQueue.MainQueue.DispatchAsync(loop.Stop));
        while (!tests.IsCompleted) {
            CFRunLoopExitReason reason = loop.RunInMode(CFRunLoop.ModeDefault, double.PositiveInfinity, returnAfterSourceHandled: false);
            if (reason is CFRunLoopExitReason.Finished && !tests.IsCompleted)
                throw new InvalidOperationException("The Rhino Core Foundation run loop lost its event sources before the test run completed.");
        }
    }

    static partial void EndHostedProcess(int status) => Exit(status);

    [LibraryImport("libc", EntryPoint = "_exit")]
    private static partial void Exit(int status);

    // --- [DOCUMENTS]

    public static partial RhinoDoc? Untitled() {
        NSObject? opened = NSDocumentController.SharedDocumentController.OpenUntitledDocument(displayDocument: false, out NSError error);
        if (opened is not NSDocument window)
            throw new InvalidOperationException($"AppKit could not open an untitled Rhino document: {error}.");

        using NSString key = new("runtimeSerialNumber");
        if (window.ValueForKey(key) is NSNumber serial && RhinoDoc.FromRuntimeSerialNumber(serial.UInt32Value) is { } doc)
            return doc;

        window.Close();
        throw new InvalidOperationException("The untitled AppKit document has no corresponding Rhino document.");
    }

    public static partial void Close(RhinoDoc doc) {
        if (doc.IsHeadless) {
            doc.Dispose();
            return;
        }

        doc.Modified = false;
        using NSString key = new("runtimeSerialNumber");
        NSDocument window = NSDocumentController.SharedDocumentController.Documents.OfType<NSDocument>().Single(document =>
            document.ValueForKey(key) is NSNumber serial && serial.UInt32Value == doc.RuntimeSerialNumber);
        window.Close();
    }
}
