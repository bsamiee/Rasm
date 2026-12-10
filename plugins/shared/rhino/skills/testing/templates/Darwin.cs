using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using CoreFoundation;
using Foundation;
using Rhino;
using Rhino.Runtime.InProcess;
using RhinoInside;
using Xunit;

[assembly: SupportedOSPlatform("macos")]

namespace Tests;

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class RhinoProcess {

    // --- [PROFILE]

    private const string Scratch = "RHINO_TEST_SCRATCH";

    private static string Home => Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);

    private static string Alerts => Path.Combine(Home, "alerts.log");

    private static partial DirectoryInfo? CreateProfile() =>
        Environment.GetEnvironmentVariable(Scratch) is null ? Directory.CreateTempSubdirectory("rhino-test-") : null;

    private static partial void Prepare(string application, DirectoryInfo? profile) {
        if (profile is not null)
            Seed(profile);
        Environment.CurrentDirectory = Home;
        Install(Path.Combine(Home, "Library", "Preferences", AppDomain.CurrentDomain.FriendlyName), Alerts);
        Resolver.Initialize(application);
    }

    private static void Seed(DirectoryInfo profile) {
        string owner = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        string release = Path.Combine(owner, "McNeel", "Rhinoceros", $"{SdkBuild.Major}.0");
        string support = profile.CreateSubdirectory(Path.Combine("Library", "Application Support")).FullName;
        profile.CreateSubdirectory(Path.Combine("Library", "Preferences"));
        string[] seeds = [
            .. new[] { Path.Combine(owner, "McNeel", "RegInfo.json") }.Where(File.Exists),
            .. new[] { Path.Combine(release, "License Manager"), Path.Combine(release, "keypairs") }
                .Where(Directory.Exists)
                .SelectMany(static folder => Directory.EnumerateFiles(folder, "*", SearchOption.AllDirectories)),
        ];
        Array.ForEach(seeds, file => {
            string target = Path.Combine(support, Path.GetRelativePath(owner, file));
            Directory.CreateDirectory(Path.Join(target, ".."));
            File.Copy(file, target);
        });
        Array.ForEach([Scratch, "HOME", "CFFIXED_USER_HOME"], name => {
            Assert.Equal(0, SetNative(name, profile.FullName, overwrite: 1));
            Environment.SetEnvironmentVariable(name, profile.FullName);
        });
    }

    internal static partial string[] TakeRefusals() {
        string taken = Path.ChangeExtension(Alerts, "taken");
        if (!File.Exists(Alerts))
            return [];
        File.Move(Alerts, taken, overwrite: true);
        return File.ReadAllLines(taken);
    }

    // --- [LICENSE]

    static partial void Reserve() {
        FileStream lease = new(Path.Combine(Path.GetTempPath(), "rhino-test-host.lock"), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
        GCHandle.Alloc(lease);
        string executable = Directory.EnumerateFiles(Path.Combine(Option("RhinoApplication"), "Contents", "MacOS")).Single();
        Assert.False(
            Process.GetProcessesByName(Path.GetFileName(executable)).Any(process => process.MainModule?.FileName == executable),
            $"Interactive {executable} is running and holds the Cloud Zoo lease this host needs.");
    }

    static partial void RequestWindowedLicense() {
        SetLicenseProgress(1);
        bool refreshed = RhinoApp.RefreshRhinoLicense();
        SetLicenseProgress(0);
        Assert.True(refreshed, $"The embedded Rhino host could not refresh its {RhinoApp.NodeType} license.");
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

    private static partial RhinoDoc Untitled() =>
        NSDocumentController.SharedDocumentController.OpenUntitledDocument(displayDocument: false, out NSError error) is NSDocument window
        && RhinoDoc.FromRuntimeSerialNumber(Serial(window)) is { } doc
            ? doc
            : throw new InvalidOperationException($"AppKit could not open an untitled Rhino document: {error}.");

    private static partial void Close(RhinoDoc doc) =>
        NSDocumentController.SharedDocumentController.Documents.OfType<NSDocument>().Single(window => Serial(window) == doc.RuntimeSerialNumber).Close();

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
