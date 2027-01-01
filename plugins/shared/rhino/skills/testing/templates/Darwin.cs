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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class RhinoProcess {
    private static string? s_alertLog;

    // --- [LIFECYCLE]

    static partial void RequestWindowedLicense() {
        SetLicenseProgress(1);
        try {
            Assert.True(RhinoApp.RefreshRhinoLicense(), $"The embedded Rhino host could not refresh its {RhinoApp.NodeType} license.");
        } finally {
            SetLicenseProgress(0);
        }
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static void Pump(RhinoCore core, Task tests) {
        CFRunLoop loop = CFRunLoop.Main;
        tests.GetAwaiter().UnsafeOnCompleted(() => DispatchQueue.MainQueue.DispatchAsync(loop.Stop));
        while (!tests.IsCompleted)
            Assert.True(
                loop.RunInMode(CFRunLoop.ModeDefault, double.PositiveInfinity, returnAfterSourceHandled: false) is not CFRunLoopExitReason.Finished || tests.IsCompleted,
                "The Core Foundation run loop lost its event sources before the test run completed.");
    }

    static partial void EndProcess(int status) => Exit(status);

    // --- [PROFILE]

    private static int Run(string application, string[] args) {
        Resolver.Initialize(application);
        string launchDirectory = Environment.CurrentDirectory;
        DirectoryInfo? profile = null;
        try {
            return RunTests(args, () => Seed(profile = Directory.CreateTempSubdirectory()));
        } finally {
            try {
                Environment.CurrentDirectory = launchDirectory;
            } finally {
                profile?.Delete(recursive: true);
            }
        }
    }

    private static void Seed(DirectoryInfo profile) {
        string home = profile.FullName;
        string owner = Environment.GetEnvironmentVariable("HOST_APPLICATION_SUPPORT")
            ?? Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData, Environment.SpecialFolderOption.DoNotVerify);
        string vendor = Path.Combine(owner, "McNeel");
        string release = Path.Combine(vendor, "Rhinoceros", new Version(SdkBuild.Major, 0).ToString());
        DirectoryInfo library = profile.CreateSubdirectory("Library");
        string support = library.CreateSubdirectory("Application Support").FullName;
        string Destination(string path) => Path.Combine(support, Path.GetRelativePath(owner, path));
        string registration = Path.Combine(vendor, "RegInfo.json");
        if (File.Exists(registration))
            FileSystem.CopyFile(registration, Destination(registration));
        Array.ForEach(["License Manager", "keypairs"], name => {
            string source = Path.Combine(release, name);
            if (Directory.Exists(source))
                FileSystem.CopyDirectory(source, Destination(source));
        });
        Array.ForEach(["HOME", "CFFIXED_USER_HOME"], name => {
            Assert.Equal(0, SetNative(name, home, overwrite: 1));
            Environment.SetEnvironmentVariable(name, home);
        });
        Environment.CurrentDirectory = home;
        string alerts = Path.Combine(home, "alerts.log");
        Install(Path.Combine(library.CreateSubdirectory("Preferences").FullName, AppDomain.CurrentDomain.FriendlyName), alerts);
        Volatile.Write(ref s_alertLog, alerts);
    }

    internal static string[] TakeRefusals() {
        if (Volatile.Read(ref s_alertLog) is not { } alerts || !File.Exists(alerts))
            return [];
        string taken = Path.ChangeExtension(alerts, "taken");
        File.Move(alerts, taken, overwrite: true);
        return File.ReadAllLines(taken);
    }

    // --- [DOCUMENTS]

    private static RhinoDoc Untitled()
        => NSDocumentController.SharedDocumentController.OpenUntitledDocument(displayDocument: false, out NSError error) is NSDocument window
        && RhinoDoc.FromRuntimeSerialNumber(Serial(window)) is { } doc
            ? doc
            : throw new InvalidOperationException($"AppKit could not open an untitled Rhino document: {error}.");

    private static void Close(RhinoDoc doc)
        => NSDocumentController.SharedDocumentController.Documents.OfType<NSDocument>().Single(window => Serial(window) == doc.RuntimeSerialNumber).Close();

    private static uint Serial(NSDocument window) {
        using NSString key = new("runtimeSerialNumber");
        return ((NSNumber)window.ValueForKey(key)).UInt32Value;
    }

    // --- [NATIVE_METHODS]

    [LibraryImport("libc", EntryPoint = "setenv", StringMarshalling = StringMarshalling.Utf8)]
    private static partial int SetNative(string name, string value, int overwrite);

    [LibraryImport("libc", EntryPoint = "_exit")]
    private static partial void Exit(int status);

    [LibraryImport("libbackground.dylib", EntryPoint = "rhino_test_install", StringMarshalling = StringMarshalling.Utf8)]
    private static partial void Install(string preferences, string alerts);

    [LibraryImport("libbackground.dylib", EntryPoint = "rhino_test_license_progress_set")]
    private static partial void SetLicenseProgress(int active);
}
