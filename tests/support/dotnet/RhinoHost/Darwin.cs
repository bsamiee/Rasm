using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using AppKit;
using Foundation;
using ObjCRuntime;
using Rasm.Traversals;
using Rhino;
using Rhino.Runtime.InProcess;
using RhinoInside;

namespace Rasm.RhinoCommon.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class RhinoPlatform {
    internal static partial void Prepare(string application) {
        string bundle = Path.TrimEndingDirectorySeparator(Path.GetFullPath(application));
        Resolver.Initialize(Directory.Exists(bundle) ? bundle : throw new DirectoryNotFoundException($"Rhino application bundle '{bundle}' is missing."));
    }

    internal static partial string[] Enter(DirectoryInfo home) {
        _ = Claim("Rhinoceros") ? unit : throw new InvalidOperationException("The Rhino host could not claim Rhino on this Mac.");
        DirectoryInfo library = home.CreateSubdirectory("Library");
        RhinoProfile.Seed(library.CreateSubdirectory("Application Support"), SdkBuild.Major);
        Redirect("HOME", home.FullName);
        Redirect("CFFIXED_USER_HOME", home.FullName);
        Redirect("TMPDIR", home.CreateSubdirectory("tmp").FullName);
        string alerts = Path.Join(home.FullName, "alerts.log");
        RhinoFaults.AlertLog = Install(Path.Join(library.CreateSubdirectory("Preferences").FullName, AppDomain.CurrentDomain.FriendlyName), alerts)
            ? alerts
            : throw new InvalidOperationException("The background library could not hook the Rhino host.");
        return [];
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
    internal static partial void Pump(RhinoCore core, Task work)
        => MainRunLoop.Pump(work);

    internal static partial RhinoDoc? Untitled()
        => IO.lift(static () => NSDocumentController.SharedDocumentController.OpenUntitledDocument(displayDocument: false, out NSError? error) as NSDocument
                ?? throw new InvalidOperationException($"AppKit could not open an untitled Rhino document. {error?.LocalizedDescription}"))
            .Using(static window => IO.lift(() => Serial(window).Bind(serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial)))
                    .Filter(static doc => !doc.IsHeadless && !doc.IsClosing)
                    .IfNone(static () => throw new InvalidOperationException("The untitled AppKit document has no live viewed Rhino document."))),
                static (window, outcome) => when(outcome.IsFail, IO.lift(window.Close)))
            .Run();

    internal static partial void Close(uint serial)
        => _ = Optional(RhinoDoc.FromRuntimeSerialNumber(serial))
            .Filter(static live => !live.IsClosing)
            .Iter(CloseViewed);

    private static void CloseViewed(RhinoDoc live) {
        uint serial = live.RuntimeSerialNumber;
        NSDocument window = NSDocumentController.SharedDocumentController.Documents.SingleOrDefault(document => Serial(document).Exists(value => value == serial))
            ?? throw new InvalidOperationException($"No AppKit document matches the Rhino document {serial}.");
        bool modified = live.Modified;
        _ = IO.lift(() => {
            live.Modified = false;
            window.Close();
            return RhinoDoc.FromRuntimeSerialNumber(serial) is { IsClosing: false }
                ? throw new InvalidOperationException($"AppKit did not close the Rhino document {serial}.")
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

    [LibraryImport("librasm-background.dylib", EntryPoint = "background_license_progress_set")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]
    private static partial void SetLicenseProgress(int active);

    [LibraryImport("librasm-background.dylib", EntryPoint = "background_claim", StringMarshalling = StringMarshalling.Utf8)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]
    [return: MarshalAs(UnmanagedType.U1)]
    private static partial bool Claim(string executable);

    [LibraryImport("librasm-background.dylib", EntryPoint = "background_install", StringMarshalling = StringMarshalling.Utf8)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]
    [return: MarshalAs(UnmanagedType.U1)]
    private static partial bool Install(string preferences, string alerts);
}
