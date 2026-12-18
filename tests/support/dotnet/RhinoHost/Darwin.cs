using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using AppKit;
using CoreFoundation;
using Foundation;
using Rhino;
using Rhino.Runtime.InProcess;
using RhinoInside;

namespace Rasm.RhinoCommon.Host;

internal sealed partial class ScratchProfile : IDisposable {
    private readonly FileStream _owner;
    private readonly TemporaryFolder _home;

    internal ScratchProfile(int major, string hostKind) {
        string home = Path.Combine(Path.GetTempPath(), $"{AppDomain.CurrentDomain.FriendlyName}.rhino");
        try {
            _owner = new(home + ".lock",
                new FileStreamOptions { Mode = FileMode.OpenOrCreate, Access = FileAccess.ReadWrite, Share = FileShare.None, Options = FileOptions.DeleteOnClose });
        } catch (IOException error) {
            throw new IOException($"Another {hostKind} run of {AppDomain.CurrentDomain.FriendlyName} holds its Rhino profile at '{home}'.", error);
        }

        _home = TemporaryFolder.Replacing(home);
        try {
            RhinoLease.SeedProfile(_home.Root.CreateSubdirectory(Path.Combine("Library", "Application Support")), major);
            Preferences = Path.Combine(_home.Root.CreateSubdirectory(Path.Combine("Library", "Preferences")).FullName, AppDomain.CurrentDomain.FriendlyName);
            Seq("HOME", "CFFIXED_USER_HOME").Iter(variable => {
                _ = Set(variable, Home, overwrite: 1) < 0
                    ? throw new Win32Exception(Marshal.GetLastPInvokeError(), $"Could not set {variable} for the Rhino {hostKind} profile.")
                    : unit;
                Environment.SetEnvironmentVariable(variable, Home);
            });
        } catch {
            Dispose();
            throw;
        }
    }

    internal string Home => _home.Root.FullName;

    internal string Preferences { get; }

    public void Dispose() {
        _home.Dispose();
        _owner.Dispose();
    }

    [LibraryImport("libc", EntryPoint = "setenv", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial int Set(string name, string value, int overwrite);
}

internal static partial class RhinoPlatform {
    private static string Alerts(string home) => Path.Combine(home, "alerts.log");

    internal static partial string? AlertLog => Environment.GetEnvironmentVariable("CFFIXED_USER_HOME") is { } home ? Alerts(home) : null;

    internal static partial IDisposable? Prepare(string application, string hostKind) {
        string directory = Environment.CurrentDirectory;
        ScratchProfile profile = Directory.Exists(application)
            ? new(SdkBuild.Major, hostKind)
            : throw new DirectoryNotFoundException($"Rhino application bundle '{application}' is missing.");
        try {
            Environment.CurrentDirectory = profile.Home;
            _ = Install(profile.Preferences, Alerts(profile.Home)) ? unit : throw new InvalidOperationException("Could not install the Rhino background host hooks.");
            Resolver.Initialize(application);
            return profile;
        } catch {
            Environment.CurrentDirectory = directory;
            profile.Dispose();
            throw;
        }
    }

    internal static partial IDisposable? Reserve(string hostKind) => new RhinoLease(Option("RhinoApplication"), hostKind);

    [LibraryImport("librasm-background.dylib", EntryPoint = "background_install", StringMarshalling = StringMarshalling.Utf8)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]
    [return: MarshalAs(UnmanagedType.U1)]
    private static partial bool Install(string preferences, string alerts);

    [LibraryImport("librasm-background.dylib", EntryPoint = "background_license_progress_set")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]
    private static partial void SetLicenseProgress(int active);

    internal static partial void RequestWindowedLicense() {
        SetLicenseProgress(1);
        try {
            _ = RhinoApp.RefreshRhinoLicense() ? unit : throw new InvalidOperationException($"The embedded Rhino host could not refresh its {RhinoApp.NodeType} license.");
        } finally {
            SetLicenseProgress(0);
        }
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    internal static partial void Pump(RhinoCore core, Task work, string hostKind) {
        CFRunLoop loop = CFRunLoop.Main;
        work.ConfigureAwait(false).GetAwaiter().UnsafeOnCompleted(() => DispatchQueue.MainQueue.DispatchAsync(loop.Stop));
        IO<Next<Unit, Unit>> events = IO.lift(() => loop.RunInMode(CFRunLoop.ModeDefault, double.PositiveInfinity, returnAfterSourceHandled: false) switch {
            CFRunLoopExitReason.Finished when !work.IsCompleted =>
                throw new InvalidOperationException($"The Rhino Core Foundation run loop lost its event sources before the {hostKind} run completed."),
            _ => Next.Loop<Unit, Unit>(unit),
        });
        _ = Monad.recur(unit, _ => work.IsCompleted
            ? IO.pure(Next.Done<Unit, Unit>(unit))
            : events).As().Run();
    }

    internal static partial void EndHostedProcess(int status) => Exit(status);

    [LibraryImport("libc", EntryPoint = "_exit")]
    private static partial void Exit(int status);

    internal static partial RhinoDoc? Untitled() {
        NSDocument window = NSDocumentController.SharedDocumentController.OpenUntitledDocument(displayDocument: false, out NSError error) as NSDocument
            ?? throw new InvalidOperationException($"AppKit could not open an untitled Rhino document: {error}.");
        using NSString key = new("runtimeSerialNumber");
        if (window.ValueForKey(key) is NSNumber serial && RhinoDoc.FromRuntimeSerialNumber(serial.UInt32Value) is { } doc)
            return doc;

        window.Close();
        throw new InvalidOperationException("The untitled AppKit document has no corresponding Rhino document.");
    }

    internal static partial void Close(RhinoDoc doc, string hostKind) {
        using NSString key = new("runtimeSerialNumber");
        NSDocument window = NSDocumentController.SharedDocumentController.Documents.OfType<NSDocument>().Single(document =>
            document.ValueForKey(key) is NSNumber serial && serial.UInt32Value == doc.RuntimeSerialNumber);
        window.Close();
    }
}
