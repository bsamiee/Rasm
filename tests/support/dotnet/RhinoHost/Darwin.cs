using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using AppKit;
using CoreFoundation;
using Foundation;
using ObjCRuntime;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Runtime.InProcess;
using RhinoInside;

namespace Rasm.RhinoCommon.Host;

internal static partial class RhinoPlatform {
    private static string? s_alertLog;

    internal static partial string? AlertLog => Volatile.Read(ref s_alertLog);

    internal static partial void Prepare(string application) {
        string bundle = Path.TrimEndingDirectorySeparator(Path.GetFullPath(application));
        Resolver.Initialize(Directory.Exists(bundle) ? bundle : throw new DirectoryNotFoundException($"Rhino application bundle '{bundle}' is missing."));
    }

    internal static partial IDisposable? Profile(string hostKind) => ScratchProfile.Open(hostKind);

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
        => _ = when(!work.IsCompleted, IO.lift(() => RunUntil(work, hostKind))).As().Run();

    private static void RunUntil(Task work, string hostKind) {
        using CFRunLoop loop = CFRunLoop.Main;
        NSString mode = CFRunLoop.ModeDefault;
        using CompletionSource completion = new(loop, mode);
        work.ConfigureAwait(false).GetAwaiter().UnsafeOnCompleted(completion.Post);
        IO<Next<Unit, Unit>> events = IO.lift(() => loop.RunInMode(mode, double.PositiveInfinity, returnAfterSourceHandled: false) switch {
            CFRunLoopExitReason.Finished when !work.IsCompleted =>
                throw new InvalidOperationException($"The Rhino Core Foundation run loop lost its event sources before the {hostKind} run completed."),
            _ => Next.Loop<Unit, Unit>(unit),
        });
        _ = Monad.recur(unit, _ => work.IsCompleted ? IO.pure(Next.Done<Unit, Unit>(unit)) : events).As().Run();
    }

    internal static partial void EndHostedProcess(int status) => Exit(status);

    internal static partial RhinoDoc? Untitled()
        => IO.lift(static () => NSDocumentController.SharedDocumentController.OpenUntitledDocument(displayDocument: false, out NSError? error) as NSDocument
                ?? throw new InvalidOperationException($"AppKit could not open an untitled Rhino document. {error?.LocalizedDescription}"))
            .Using(static window => IO.lift(() => Serial(window).Bind(serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial)))
                    .Filter(static doc => !doc.IsHeadless && !doc.IsClosing)
                    .IfNone(static () => throw new InvalidOperationException("The untitled AppKit document has no live viewed Rhino document."))),
                static (window, outcome) => when(outcome.IsFail, IO.lift(window.Close)))
            .Run();

    internal static partial void Close(RhinoDoc doc, string hostKind)
        => _ = Optional(RhinoDoc.FromRuntimeSerialNumber(doc.RuntimeSerialNumber))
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
                .Filter(static remaining => !remaining.IsClosing)
                .Iter(remaining => remaining.Modified = modified))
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

    private sealed class CompletionSource(CFRunLoop loop, NSString mode) : CFRunLoopSourceCustom {
        private readonly Lock _lifetime = new();

        internal void Post() {
            lock (_lifetime)
                _ = when(Handle != NativeHandle.Zero, IO.lift(() => {
                    loop.AddSource(this, mode);
                    Signal();
                    loop.WakeUp();
                })).As().Run();
        }

        protected override void OnSchedule(CFRunLoop runLoop, NSString runMode) { }

        protected override void OnCancel(CFRunLoop runLoop, NSString runMode) { }

        protected override void OnPerform() {
            Signal();
            loop.Stop();
        }

        protected override void Dispose(bool disposing) {
            lock (_lifetime) {
                try {
                    _ = when(Handle != NativeHandle.Zero, IO.lift(Invalidate)).As().Run();
                } finally {
                    base.Dispose(disposing);
                }
            }
        }
    }

    private sealed partial class ScratchProfile(DirectoryInfo home, Seq<(string Name, string? Managed, string? Native)> homes) : IDisposable {
        private readonly string _alerts = Path.Combine(home.FullName, "alerts.log");

        internal static ScratchProfile Open(string hostKind) {
            string directory = Environment.CurrentDirectory;
            Seq<(string Name, string? Managed, string? Native)> originalHomes = Seq("HOME", "CFFIXED_USER_HOME")
                .Map(static name => (name, Environment.GetEnvironmentVariable(name), Marshal.PtrToStringUTF8(GetNative(name)))).Strict();
            return IO.lift(() => new ScratchProfile(Directory.CreateTempSubdirectory(nameof(ScratchProfile) + "-"), originalHomes))
                .Using(profile => profile.Activate(hostKind).Map(_ => profile),
                    (profile, outcome) => when(outcome.IsFail, IO.lift(() => { Environment.CurrentDirectory = directory; }).Ensuring(profile.Restore)))
                .Run();
        }

        public void Dispose() => _ = Restore.Run();

        private IO<Unit> Activate(string hostKind)
            => from preferences in IO.lift(() => {
                   DirectoryInfo library = home.CreateSubdirectory("Library");
                   RhinoProfile.Seed(library.CreateSubdirectory("Application Support"), SdkBuild.Major);
                   return Path.Combine(library.CreateSubdirectory("Preferences").FullName, AppDomain.CurrentDomain.FriendlyName);
               })
               from redirected in Calls.Each(homes.Bind(prior => UpdateHome(prior.Name, home.FullName, home.FullName)))
               from moved in IO.lift(() => { Environment.CurrentDirectory = home.FullName; })
               from installed in IO.lift(() => Install(preferences, _alerts) ? unit : throw new InvalidOperationException($"Could not install the Rhino {hostKind} host hooks."))
               from published in IO.lift(() => Volatile.Write(ref s_alertLog, _alerts))
               select unit;

        private IO<Unit> Restore
            => Calls.Each<Unit>([
                .. homes.Bind(static prior => UpdateHome(prior.Name, prior.Managed, prior.Native)),
                IO.lift(Delete),
                IO.lift(static () => Volatile.Write(ref s_alertLog, null)),
            ]).Map(unit);

        private static Seq<IO<Unit>> UpdateHome(string name, string? managed, string? native)
            => Seq(IO.lift(() => Environment.SetEnvironmentVariable(name, managed)), IO.lift(() => SetNative(name, native)));

        private void Delete() {
            try {
                home.Delete(recursive: true);
            } catch (DirectoryNotFoundException) when (!Path.Exists(home.FullName)) {
            }
        }

        private static void SetNative(string name, string? value)
            => _ = (value is null ? Unset(name) : Set(name, value, overwrite: 1)) == 0
                ? unit
                : throw new Win32Exception(Marshal.GetLastPInvokeError(), $"Could not restore or set {name} for the Rhino host profile.");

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
}
