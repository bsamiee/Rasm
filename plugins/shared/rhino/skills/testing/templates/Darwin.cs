using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using CoreFoundation;
using Foundation;
using Microsoft.VisualBasic.FileIO;
using Rhino;
using Rhino.Runtime.InProcess;
using RhinoInside;
using Xunit;

[assembly: SupportedOSPlatform("macos")]

namespace Tests;

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class RhinoProcess {

    // --- [PROFILE]

    private static string? s_alertLog;

    private static partial DirectoryInfo? CreateProfile() => Directory.CreateTempSubdirectory();

    private static partial void Prepare(string application) => Resolver.Initialize(application);

    static partial void Seed(DirectoryInfo profile) {
        string owner = Environment.GetEnvironmentVariable("HOST_APPLICATION_SUPPORT")
            ?? Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData, Environment.SpecialFolderOption.DoNotVerify);
        string vendor = Path.Combine(owner, "McNeel");
        string release = Path.Combine(vendor, "Rhinoceros", new Version(SdkBuild.Major, 0).ToString());
        DirectoryInfo library = profile.CreateSubdirectory("Library");
        string support = library.CreateSubdirectory("Application Support").FullName;
        string destination = Path.Combine(support, Path.GetRelativePath(owner, release));
        string registration = Path.Combine(vendor, "RegInfo.json");
        if (File.Exists(registration))
            FileSystem.CopyFile(registration, Path.Combine(support, Path.GetRelativePath(owner, registration)));
        Array.ForEach(["License Manager", "keypairs"], name => {
            string source = Path.Combine(release, name);
            if (Directory.Exists(source))
                FileSystem.CopyDirectory(source, Path.Combine(destination, name));
        });
        Array.ForEach(["HOME", "CFFIXED_USER_HOME"], name => {
            Assert.Equal(0, SetNative(name, profile.FullName, overwrite: 1));
            Environment.SetEnvironmentVariable(name, profile.FullName);
        });
        Environment.CurrentDirectory = profile.FullName;
        string alerts = Path.Combine(profile.FullName, "alerts.log");
        Install(Path.Combine(library.CreateSubdirectory("Preferences").FullName, AppDomain.CurrentDomain.FriendlyName), alerts);
        Volatile.Write(ref s_alertLog, alerts);
    }

    internal static partial string[] TakeRefusals() {
        if (Volatile.Read(ref s_alertLog) is not { } alerts || !File.Exists(alerts))
            return [];
        string taken = Path.ChangeExtension(alerts, "taken");
        File.Move(alerts, taken, overwrite: true);
        return File.ReadAllLines(taken);
    }

    // --- [LICENSE]

    static partial void RequestWindowedLicense() {
        SetLicenseProgress(1);
        try {
            Assert.True(RhinoApp.RefreshRhinoLicense(), $"The embedded Rhino host could not refresh its {RhinoApp.NodeType} license.");
        } finally {
            SetLicenseProgress(0);
        }
    }

    // --- [RUN_LOOP]

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static partial void Pump(RhinoCore core, Task tests) {
        CFRunLoop loop = CFRunLoop.Main;
        tests.GetAwaiter().UnsafeOnCompleted(() => DispatchQueue.MainQueue.DispatchAsync(loop.Stop));
        while (!tests.IsCompleted)
            Assert.True(
                loop.RunInMode(CFRunLoop.ModeDefault, double.PositiveInfinity, returnAfterSourceHandled: false) is not CFRunLoopExitReason.Finished || tests.IsCompleted,
                "The Core Foundation run loop lost its event sources before the test run completed.");
    }

    static partial void EndProcess(int status) => Exit(status);

    // --- [DOCUMENTS]

    private static partial RhinoDoc Untitled()
        => NSDocumentController.SharedDocumentController.OpenUntitledDocument(displayDocument: false, out NSError error) is NSDocument window
        && RhinoDoc.FromRuntimeSerialNumber(Serial(window)) is { } doc
            ? doc
            : throw new InvalidOperationException($"AppKit could not open an untitled Rhino document: {error}.");

    private static partial void Close(RhinoDoc doc)
        => NSDocumentController.SharedDocumentController.Documents.OfType<NSDocument>().Single(window => Serial(window) == doc.RuntimeSerialNumber).Close();

    private static uint Serial(NSDocument window) {
        using NSString key = new("runtimeSerialNumber");
        return ((NSNumber)window.ValueForKey(key)).UInt32Value;
    }

    // --- [INTEROP]

    [LibraryImport("libc", EntryPoint = "setenv", StringMarshalling = StringMarshalling.Utf8)]
    private static partial int SetNative(string name, string value, int overwrite);

    [LibraryImport("libc", EntryPoint = "_exit")]
    private static partial void Exit(int status);

    [LibraryImport("libbackground.dylib", EntryPoint = "rhino_test_install", StringMarshalling = StringMarshalling.Utf8)]
    private static partial void Install(string preferences, string alerts);

    [LibraryImport("libbackground.dylib", EntryPoint = "rhino_test_license_progress_set")]
    private static partial void SetLicenseProgress(int active);
}
