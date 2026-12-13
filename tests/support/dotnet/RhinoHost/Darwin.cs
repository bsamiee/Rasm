using System.ComponentModel;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using AppKit;
using CoreFoundation;
using Foundation;
using Rhino;
using Rhino.Runtime.InProcess;
using RhinoInside;

namespace Rasm.Rhino.Host;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed partial class ScratchProfile : IDisposable {

    // --- [PROFILE]

    internal const string Root = "RASM_RHINO_SCRATCH";
    internal const string Preferences = "RASM_RHINO_PREFERENCES";
    internal const string Alerts = "RASM_RHINO_ALERTS";

    private static readonly ImmutableArray<string> s_variables = [Root, "HOME", "CFFIXED_USER_HOME", Preferences, Alerts];

    private readonly DirectoryInfo _home;

    internal ScratchProfile(int major, string scratchPrefix, string hostKind) {
        _home = Directory.CreateTempSubdirectory(scratchPrefix);
        try
        {
            string owner = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
            DirectoryInfo data = _home.CreateSubdirectory(Path.Combine("Library", "Application Support"));
            string release = string.Create(CultureInfo.InvariantCulture, $"{major}.0");
            string mcNeel = Path.Combine("McNeel", "Rhinoceros", release);
            string[] seeds = [Path.Combine("McNeel", "RegInfo.json"), Path.Combine(mcNeel, "License Manager"), Path.Combine(mcNeel, "keypairs")];
            toSeq(seeds.Select(seed => Path.Combine(owner, seed))
                .SelectMany(static source => File.Exists(source) ? [source] : Directory.Exists(source) ? Directory.EnumerateFiles(source, "*", SearchOption.AllDirectories) : [])).Iter(file => {
                    FileInfo target = new(Path.Combine(data.FullName, Path.GetRelativePath(owner, file)));
                    target.Directory?.Create();
                    File.Copy(file, target.FullName);
                });

            string preferences = Path.Combine(_home.CreateSubdirectory(Path.Combine("Library", "Preferences")).FullName, AppDomain.CurrentDomain.FriendlyName);
            SetVariables([_home.FullName, _home.FullName, _home.FullName, preferences, Path.Combine(_home.FullName, "alerts.log")], hostKind);
        } catch
        {
            Dispose();
            throw;
        }
    }

    public void Dispose() {
        try
        {
            _home.Delete(recursive: true);
        } catch (DirectoryNotFoundException)
        {
        }
    }

    private static void SetVariables(string[] values, string hostKind)
        => toSeq(s_variables.Zip(values)).Iter(variable => {
            _ = Set(variable.First, variable.Second, overwrite: 1) < 0
                ? throw new Win32Exception(Marshal.GetLastPInvokeError(), $"Could not set {variable.First} for the Rhino {hostKind} profile.")
                : unit;
            Environment.SetEnvironmentVariable(variable.First, variable.Second);
        });

    // --- [INTEROP]

    [LibraryImport("libc", EntryPoint = "setenv", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial int Set(string name, string value, int overwrite);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static partial class RhinoPlatform {

    // --- [LIFETIME]

    internal static partial string? AlertLog => Environment.GetEnvironmentVariable(ScratchProfile.Alerts);

    internal static partial IDisposable? Prepare(string application, string scratchPrefix, string hostKind) {
        if (!Directory.Exists(application))
            throw new DirectoryNotFoundException($"Rhino application bundle '{application}' is missing.");

        ScratchProfile? profile = Environment.GetEnvironmentVariable(ScratchProfile.Root) is null ? new(SdkBuild.Major, scratchPrefix, hostKind) : null;
        try
        {
            Environment.CurrentDirectory = Required(ScratchProfile.Root);
            InstallBackground();
            Resolver.Initialize(application);
            return profile;
        } catch
        {
            profile?.Dispose();
            throw;
        }
    }

    internal static partial IDisposable? Reserve(string hostKind) => new RhinoLease(Option("RhinoApplication"), hostKind);

    private static void InstallBackground() {
        if (!Install(Required(ScratchProfile.Preferences), Required(ScratchProfile.Alerts)))
            throw new InvalidOperationException("Could not install the Rhino background host hooks.");
    }

    private static string Required(string variable)
        => Environment.GetEnvironmentVariable(variable) ?? throw new InvalidOperationException($"{variable} is unset for the background library.");

    [LibraryImport("librasm-background.dylib", EntryPoint = "rasm_background_install", StringMarshalling = StringMarshalling.Utf8)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]
    [return: MarshalAs(UnmanagedType.U1)]
    private static partial bool Install(string preferences, string alerts);

    [LibraryImport("librasm-background.dylib", EntryPoint = "rasm_background_license_progress_set")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]
    private static partial void SetLicenseProgress(int active);

    internal static partial void RequestWindowedLicense() {
        SetLicenseProgress(1);
        try
        {
            if (!RhinoApp.RefreshRhinoLicense())
                throw new InvalidOperationException($"The embedded Rhino host could not refresh its {RhinoApp.NodeType} license.");
        } finally
        {
            SetLicenseProgress(0);
        }
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    internal static partial void Pump(RhinoCore core, Task work, string hostKind) {
        if (work.IsCompleted)
            return;

        CFRunLoop loop = CFRunLoop.Main;
        work.ConfigureAwait(false).GetAwaiter().UnsafeOnCompleted(() => DispatchQueue.MainQueue.DispatchAsync(loop.Stop));
        _ = Monad.recur(unit, _ => work.IsCompleted
            ? IO.pure(Next.Done<Unit, Unit>(unit))
            : IO.lift(() => loop.RunInMode(CFRunLoop.ModeDefault, double.PositiveInfinity, returnAfterSourceHandled: false) switch {
                CFRunLoopExitReason.Finished when !work.IsCompleted =>
                    throw new InvalidOperationException($"The Rhino Core Foundation run loop lost its event sources before the {hostKind} run completed."),
                _ => Next.Loop<Unit, Unit>(unit),
            })).As().Run();
    }

    internal static partial void EndHostedProcess(int status) => Exit(status);

    [LibraryImport("libc", EntryPoint = "_exit")]
    private static partial void Exit(int status);

    // --- [DOCUMENTS]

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
        if (doc.IsHeadless)
        {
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
