using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using AppKit;
using Foundation;
using ObjCRuntime;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Runtime.InProcess;
using RhinoInside;

namespace Rasm.RhinoCommon.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class RhinoPlatform {
    private static readonly Atom<Option<string>> s_alertLog = Atom(Option<string>.None);

    internal static partial Option<string> AlertLog => s_alertLog.Value;

    internal static partial Action? Prepare(string application) {
        string bundle = Path.TrimEndingDirectorySeparator(Path.GetFullPath(application));
        Resolver.Initialize(Directory.Exists(bundle) ? bundle : throw new DirectoryNotFoundException($"Rhino application bundle '{bundle}' is missing."));
        return null;
    }

    internal static partial HostProfile Profile(DirectoryInfo home, string hostKind) {
        string alerts = Path.Join(home.FullName, "alerts.log");
        string temporary = home.CreateSubdirectory("tmp").FullName;
        Seq<(string Name, string Value)> variables = [("HOME", home.FullName), ("CFFIXED_USER_HOME", home.FullName), ("TMPDIR", temporary)];
        Seq<IO<Unit>> reset = variables.Bind(static item =>
            Update(item.Name, Environment.GetEnvironmentVariable(item.Name), Marshal.PtrToStringUTF8(GetNative(item.Name)))).Strict();
        IO<Unit> activate =
            from preferences in IO.lift(() => {
                DirectoryInfo library = home.CreateSubdirectory("Library");
                RhinoProfile.Seed(library.CreateSubdirectory("Application Support"), SdkBuild.Major);
                return Path.Join(library.CreateSubdirectory("Preferences").FullName, AppDomain.CurrentDomain.FriendlyName);
            })
            from redirected in Calls.Each(variables.Bind(static item => Update(item.Name, item.Value, item.Value)))
            from installed in IO.lift(() => Install(preferences, alerts) ? unit : throw new InvalidOperationException($"Could not install the Rhino {hostKind} host hooks."))
            from published in IO.lift(() => ignore(s_alertLog.Swap(_ => Some(alerts))))
            select unit;
        return new([], activate, Calls.Each(reset.Add(IO.lift(static () => ignore(s_alertLog.Swap(static _ => None))))).Map(unit));

        static Seq<IO<Unit>> Update(string name, string? managed, string? native)
            => Seq(IO.lift(() => Environment.SetEnvironmentVariable(name, managed)), IO.lift(() =>
                (native is null ? Unset(name) : Set(name, native, overwrite: 1)) is 0
                    ? unit
                    : throw new Win32Exception(Marshal.GetLastPInvokeError(), $"Could not set {name} for the Rhino host profile.")));
    }

    internal static partial void RequestWindowedLicense() {
        SetLicenseProgress(1);
        try {
            _ = RhinoApp.RefreshRhinoLicense() ? unit : throw new InvalidOperationException($"The embedded Rhino host could not refresh its {RhinoApp.NodeType} license.");
        } finally {
            SetLicenseProgress(0);
        }
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    internal static partial void Pump(RhinoCore core, Task work, string hostKind)
        => MainRunLoop.Pump(work);

    internal static partial void EndHostedProcess(int status) => Exit(status);

    internal static partial RhinoDoc? Untitled()
        => IO.lift(static () => NSDocumentController.SharedDocumentController.OpenUntitledDocument(displayDocument: false, out NSError? error) as NSDocument
                ?? throw new InvalidOperationException($"AppKit could not open an untitled Rhino document. {error?.LocalizedDescription}"))
            .Using(static window => IO.lift(() => Serial(window).Bind(serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial)))
                    .Filter(static doc => !doc.IsHeadless && !doc.IsClosing)
                    .IfNone(static () => throw new InvalidOperationException("The untitled AppKit document has no live viewed Rhino document."))),
                static (window, outcome) => when(outcome.IsFail, IO.lift(window.Close)))
            .Run();

    internal static partial void Close(uint serial, string hostKind)
        => _ = Optional(RhinoDoc.FromRuntimeSerialNumber(serial))
            .Filter(static live => !live.IsClosing)
            .Iter(live => CloseViewed(live, hostKind));

    private static void CloseViewed(RhinoDoc live, string hostKind) {
        uint serial = live.RuntimeSerialNumber;
        NSDocument window = NSDocumentController.SharedDocumentController.Documents.SingleOrDefault(document => Serial(document).Exists(value => value == serial))
            ?? throw new InvalidOperationException($"No AppKit document matches the Rhino {hostKind} document {serial}.");
        bool modified = live.Modified;
        _ = IO.lift(() => {
            live.Modified = false;
            window.Close();
            return RhinoDoc.FromRuntimeSerialNumber(serial) is { IsClosing: false }
                ? throw new InvalidOperationException($"AppKit did not close the Rhino {hostKind} document {serial}.")
                : unit;
        }).IfFail(closing => IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))
                .Filter(remaining => modified && !remaining.IsClosing)
                .Iter(_ => window.UpdateChangeCount(NSDocumentChangeType.Done)))
            .MapFail(restoring => closing + restoring)
            .Bind(_ => IO.fail<Unit>(closing))).Run();
    }

    private static Option<uint> Serial(NSDocument document) {
        NativeHandle type = Class.GetHandle("MRDocument");
        Selector selector = new("runtimeSerialNumber");
        try {
            return type != NativeHandle.Zero && document.IsKindOfClass(new Class(type)) && document.RespondsToSelector(selector)
                ? Some(ReadDocumentSerial(document.Handle, selector.Handle)).Filter(static serial => serial != 0)
                : None;
        } finally {
            GC.KeepAlive(document);
        }
    }

    [LibraryImport(Constants.ObjectiveCLibrary, EntryPoint = "objc_msgSend")]
    private static partial uint ReadDocumentSerial(nint document, nint selector);

    [LibraryImport("libc", EntryPoint = "_exit")]
    private static partial void Exit(int status);

    [LibraryImport("librasm-background.dylib", EntryPoint = "background_license_progress_set")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]
    private static partial void SetLicenseProgress(int active);

    [LibraryImport("libc", EntryPoint = "getenv", StringMarshalling = StringMarshalling.Utf8)]
    private static partial nint GetNative(string name);

    [LibraryImport("libc", EntryPoint = "setenv", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial int Set(string name, string value, int overwrite);

    [LibraryImport("libc", EntryPoint = "unsetenv", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial int Unset(string name);

    [LibraryImport("librasm-background.dylib", EntryPoint = "background_install", StringMarshalling = StringMarshalling.Utf8)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]
    [return: MarshalAs(UnmanagedType.U1)]
    private static partial bool Install(string preferences, string alerts);
}
