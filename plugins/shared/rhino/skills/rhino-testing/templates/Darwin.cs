using System.Collections.Generic;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class RhinoProcess {
    private static readonly string[] s_registration = ["License Manager", "keypairs"];
    private static string AlertLog => Path.Join(s_home.Value.FullName, "alerts.log");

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
    private static partial void Pump(RhinoCore core, Task tests) {
        CFRunLoop loop = CFRunLoop.Main;
        tests.ConfigureAwait(false).GetAwaiter().UnsafeOnCompleted(() => DispatchQueue.MainQueue.DispatchAsync(loop.Stop));
        while (!tests.IsCompleted)
            Assert.True(
                loop.RunInMode(CFRunLoop.ModeDefault, double.PositiveInfinity, returnAfterSourceHandled: false) is not CFRunLoopExitReason.Finished || tests.IsCompleted,
                "The Core Foundation run loop lost its event sources before the test run completed.");
    }

    static partial void EndProcess(int status) => Exit(status);

    // --- [PROFILE]

    private static void Prepare(string application) => Resolver.Initialize(Path.TrimEndingDirectorySeparator(application));

    private static string[] Seed(DirectoryInfo profile) {
        string owner = Environment.GetEnvironmentVariable("HOST_APPLICATION_SUPPORT") ?? Path.Join(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Library", "Application Support");
        DirectoryInfo vendor = new(Path.Join(owner, "McNeel"));
        DirectoryInfo release = new(Path.Join(vendor.FullName, "Rhinoceros", new Version(SdkBuild.Major, 0).ToString()));
        DirectoryInfo library = profile.CreateSubdirectory("Library");
        string support = library.CreateSubdirectory("Application Support").FullName;
        EnumerationOptions folder = new() { AttributesToSkip = FileAttributes.ReparsePoint, IgnoreInaccessible = false };
        EnumerationOptions tree = new() { AttributesToSkip = FileAttributes.ReparsePoint, IgnoreInaccessible = false, RecurseSubdirectories = true };
        IEnumerable<FileInfo> registration = vendor.Exists ? vendor.EnumerateFiles("RegInfo.json", folder) : [];
        IEnumerable<FileInfo> licenses = release.Exists ? s_registration.SelectMany(name => release.EnumerateDirectories(name, folder))
            .SelectMany(source => source.EnumerateFiles("*", tree)) : [];
        foreach (FileInfo source in registration.Concat(licenses)) {
            FileInfo copy = new(Path.Join(support, Path.GetRelativePath(owner, source.FullName)));
            copy.Directory?.Create();
            source.CopyTo(copy.FullName);
        }

        Redirect("HOME", profile.FullName);
        Redirect("CFFIXED_USER_HOME", profile.FullName);
        Redirect("TMPDIR", profile.CreateSubdirectory("tmp").FullName);
        Install(Path.Combine(library.CreateSubdirectory("Preferences").FullName, AppDomain.CurrentDomain.FriendlyName), AlertLog);
        return [];

        static void Redirect(string name, string path) {
            Assert.Equal(0, SetNative(name, path, overwrite: 1));
            Environment.SetEnvironmentVariable(name, path);
        }
    }

    internal static string[] TakeRefusals() {
        if (!s_home.IsValueCreated || !File.Exists(AlertLog))
            return [];
        string taken = Path.ChangeExtension(AlertLog, "taken");
        File.Move(AlertLog, taken, overwrite: true);
        return File.ReadAllLines(taken);
    }

    // --- [DOCUMENTS]

    private static RhinoDoc Untitled() {
        NSDocument window = NSDocumentController.SharedDocumentController.OpenUntitledDocument(displayDocument: false, out NSError? error) as NSDocument
            ?? throw new InvalidOperationException($"AppKit could not open an untitled Rhino document: {error?.LocalizedDescription}.");
        try {
            return RhinoDoc.FromRuntimeSerialNumber(Serial(window)) is { IsHeadless: false } doc
                ? doc
                : throw new InvalidOperationException("The untitled AppKit document has no live viewed Rhino document.");
        } catch {
            window.Close();
            throw;
        }
    }

    private static void Close(RhinoDoc doc) {
        uint serial = doc.RuntimeSerialNumber;
        NSDocument window = NSDocumentController.SharedDocumentController.Documents.OfType<NSDocument>().Single(held => Serial(held) == serial);
        doc.Modified = false;
        window.Close();
        Assert.Null(RhinoDoc.FromRuntimeSerialNumber(serial));
    }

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
