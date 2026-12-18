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
    private readonly RhinoLease _lease;
    private readonly TemporaryFolder _home;

    internal ScratchProfile(string hostKind) {
        _lease = new(RhinoPlatform.Option("RhinoApplication"), hostKind);
        try {
            _home = TemporaryFolder.Replacing(Path.Combine(Path.GetTempPath(), $"{AppDomain.CurrentDomain.FriendlyName}.rhino"));
            RhinoLease.SeedProfile(_home.Root.CreateSubdirectory(Path.Combine("Library", "Application Support")), RhinoPlatform.SdkBuild.Major);
            string preferences = Path.Combine(_home.Root.CreateSubdirectory(Path.Combine("Library", "Preferences")).FullName, AppDomain.CurrentDomain.FriendlyName);
            Seq("HOME", "CFFIXED_USER_HOME").Iter(variable => {
                _ = Set(variable, Home, overwrite: 1) < 0
                    ? throw new Win32Exception(Marshal.GetLastPInvokeError(), $"Could not set {variable} for the Rhino {hostKind} profile.")
                    : unit;
                Environment.SetEnvironmentVariable(variable, Home);
            });
            Environment.CurrentDirectory = Home;
            _ = Install(preferences, Alerts(Home)) ? unit : throw new InvalidOperationException($"Could not install the Rhino {hostKind} host hooks.");
        } catch {
            _lease.Dispose();
            throw;
        }
    }

    private string Home => _home.Root.FullName;

    internal static string Alerts(string home) => Path.Combine(home, "alerts.log");

    public void Dispose() {
        _home.Dispose();
        _lease.Dispose();
    }

    [LibraryImport("libc", EntryPoint = "setenv", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial int Set(string name, string value, int overwrite);

    [LibraryImport("librasm-background.dylib", EntryPoint = "background_install", StringMarshalling = StringMarshalling.Utf8)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]
    [return: MarshalAs(UnmanagedType.U1)]
    private static partial bool Install(string preferences, string alerts);
}

internal static partial class RhinoPlatform {
    internal static partial string? AlertLog => Environment.GetEnvironmentVariable("CFFIXED_USER_HOME") is { } home ? ScratchProfile.Alerts(home) : null;

    internal static partial void Prepare(string application)
        => Resolver.Initialize(Directory.Exists(application) ? application : throw new DirectoryNotFoundException($"Rhino application bundle '{application}' is missing."));

    internal static partial IDisposable? Reserve(string hostKind) => new ScratchProfile(hostKind);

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
