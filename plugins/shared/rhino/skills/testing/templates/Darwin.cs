using System.Collections.Immutable;
using System.ComponentModel;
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

    private static readonly ImmutableArray<string> Variables = [Root, "HOME", "CFFIXED_USER_HOME", "RHINO_TEST_PREFERENCES", "RHINO_TEST_ALERTS"];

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
            Resolver.Initialize(application);
            return null;
        }

        ScratchProfile profile = new(SdkBuild.Major);
        try {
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
            int major = SdkBuild.Major;
            NSRunningApplication[] interactive = NSRunningApplication.GetRunningApplications(string.Create(CultureInfo.InvariantCulture, $"com.mcneel.rhinoceros.{major}"));
            return interactive.Length is 0
                ? lease
                : throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"Interactive Rhino {major} is running (PID {string.Join(", ", interactive.Select(static app => app.ProcessIdentifier))}); the test host cannot share its Cloud Zoo lease."));
        } catch {
            lease.Dispose();
            throw;
        }
    }

    static unsafe partial void RequestWindowedLicense() {
        nint background = NativeLibrary.Load(Path.Combine(AppContext.BaseDirectory, "libbackground.dylib"));
        try {
            var progress = (delegate* unmanaged<int, void>)NativeLibrary.GetExport(background, "rhino_test_set_license_progress");
            progress(1);
            try {
                if (!RhinoApp.RefreshRhinoLicense())
                    throw new InvalidOperationException($"The embedded Rhino host could not refresh its {RhinoApp.NodeType} license.");
            } finally {
                progress(0);
            }
        } finally {
            NativeLibrary.Free(background);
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
