using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using AppKit;
using CoreFoundation;
using Foundation;
using ObjCRuntime;
using Rhino;
using Rhino.Runtime.InProcess;
using RhinoInside;

namespace Rasm.RhinoCommon.Host;

internal static partial class RhinoPlatform {
    private static string? s_alertLog;

    internal static partial string? AlertLog => Volatile.Read(ref s_alertLog);

    internal static partial void Prepare(string application)
        => Resolver.Initialize(Directory.Exists(application) ? application : throw new DirectoryNotFoundException($"Rhino application bundle '{application}' is missing."));

    internal static partial IDisposable? Profile(string hostKind) => new ScratchProfile(hostKind);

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
        if (work.IsCompleted)
            return;

        CFRunLoop loop = CFRunLoop.Main;
        NSString mode = CFRunLoop.ModeDefault;
        RunLoopCallback completed = (_, _, _) => {
            if (work.IsCompleted)
                loop.Stop();
        };
        const nuint BeforeTimers = 1 << 1;
        const nuint BeforeWaiting = 1 << 5;
        nint observer = CreateObserver(0, BeforeTimers | BeforeWaiting, 1, 0, Marshal.GetFunctionPointerForDelegate(completed), 0);
        if (observer == 0)
            throw new InvalidOperationException($"Core Foundation could not observe the Rhino {hostKind} run loop.");

        try {
            AddObserver(loop.Handle, observer, mode.Handle);
            work.ConfigureAwait(false).GetAwaiter().UnsafeOnCompleted(loop.WakeUp);
            IO<Next<Unit, Unit>> events = IO.lift(() => loop.RunInMode(mode, double.PositiveInfinity, returnAfterSourceHandled: false) switch {
                CFRunLoopExitReason.Finished when !work.IsCompleted =>
                    throw new InvalidOperationException($"The Rhino Core Foundation run loop lost its event sources before the {hostKind} run completed."),
                _ => Next.Loop<Unit, Unit>(unit),
            });
            _ = Monad.recur(unit, _ => work.IsCompleted
                ? IO.pure(Next.Done<Unit, Unit>(unit))
                : events).As().Run();
        } finally {
            InvalidateObserver(observer);
            Release(observer);
            GC.KeepAlive(completed);
        }
    }

    internal static partial void EndHostedProcess(int status) => Exit(status);

    internal static partial RhinoDoc? Untitled() {
        NSDocument window = NSDocumentController.SharedDocumentController.OpenUntitledDocument(displayDocument: false, out NSError? error) as NSDocument
            ?? throw new InvalidOperationException($"AppKit could not open an untitled Rhino document. {error?.LocalizedDescription}");
        try {
            return Serial(window) is { } serial && RhinoDoc.FromRuntimeSerialNumber(serial) is { IsHeadless: false, IsClosing: false } doc
                ? doc
                : throw new InvalidOperationException("The untitled AppKit document has no live viewed Rhino document.");
        } catch (Exception opening) {
            try {
                window.Close();
            } catch (Exception closing) {
                throw new AggregateException(opening, closing);
            }
            throw;
        }
    }

    internal static partial void Close(RhinoDoc doc, string hostKind) {
        uint serial = doc.RuntimeSerialNumber;
        if (RhinoDoc.FromRuntimeSerialNumber(serial) is not { IsClosing: false } live)
            return;

        NSDocument window = NSDocumentController.SharedDocumentController.Documents.SingleOrDefault(document => Serial(document) == serial)
            ?? throw new InvalidOperationException($"No AppKit document matches the Rhino {hostKind} document {serial}.");
        live.Modified = false;
        window.Close();
    }

    private static uint? Serial(NSDocument document) {
        NativeHandle type = Class.GetHandle("MRDocument");
        Selector selector = new("runtimeSerialNumber");
        if (type == NativeHandle.Zero || !document.IsKindOfClass(new Class(type)) || !document.RespondsToSelector(selector))
            return null;

        uint serial = ReadDocumentSerial(document.Handle, selector.Handle);
        GC.KeepAlive(document);
        return serial is 0 ? null : serial;
    }

    [LibraryImport(Constants.ObjectiveCLibrary, EntryPoint = "objc_msgSend")]
    private static partial uint ReadDocumentSerial(nint document, nint selector);

    private delegate void RunLoopCallback(nint observer, nuint activity, nint context);

    [LibraryImport(Constants.CoreFoundationLibrary, EntryPoint = "CFRunLoopObserverCreate")]
    private static partial nint CreateObserver(nint allocator, nuint activities, byte repeats, nint order, nint callback, nint context);

    [LibraryImport(Constants.CoreFoundationLibrary, EntryPoint = "CFRunLoopAddObserver")]
    private static partial void AddObserver(nint runLoop, nint observer, nint mode);

    [LibraryImport(Constants.CoreFoundationLibrary, EntryPoint = "CFRunLoopObserverInvalidate")]
    private static partial void InvalidateObserver(nint observer);

    [LibraryImport(Constants.CoreFoundationLibrary, EntryPoint = "CFRelease")]
    private static partial void Release(nint reference);

    [LibraryImport("libc", EntryPoint = "_exit")]
    private static partial void Exit(int status);

    [LibraryImport("librasm-background.dylib", EntryPoint = "background_license_progress_set")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]
    private static partial void SetLicenseProgress(int active);

    private sealed partial class ScratchProfile : IDisposable {
        private readonly DirectoryInfo _home;

        internal ScratchProfile(string hostKind) {
            string workingDirectory = Environment.CurrentDirectory;
            Seq<(string Name, string? Managed, string? Native)> homes = Seq("HOME", "CFFIXED_USER_HOME")
                .Map(static name => (name, Environment.GetEnvironmentVariable(name), Marshal.PtrToStringUTF8(GetNative(name)))).Strict();
            _home = Directory.CreateTempSubdirectory(nameof(ScratchProfile) + "-");

            try {
                DirectoryInfo library = _home.CreateSubdirectory("Library");
                RhinoProfile.Seed(library.CreateSubdirectory("Application Support"), SdkBuild.Major);
                string preferences = Path.Combine(library.CreateSubdirectory("Preferences").FullName, AppDomain.CurrentDomain.FriendlyName);
                string alerts = Path.Combine(_home.FullName, "alerts.log");
                homes.Iter(home => {
                    Environment.SetEnvironmentVariable(home.Name, _home.FullName);
                    SetNative(home.Name, _home.FullName);
                });
                Environment.CurrentDirectory = _home.FullName;
                _ = Install(preferences, alerts) ? unit : throw new InvalidOperationException($"Could not install the Rhino {hostKind} host hooks.");
                Volatile.Write(ref s_alertLog, alerts);
            } catch (Exception startup) {
                Seq<Action> rollback = [
                    () => Environment.CurrentDirectory = workingDirectory,
                    .. homes.SelectMany(static home => new Action[] {
                        () => Environment.SetEnvironmentVariable(home.Name, home.Managed),
                        () => SetNative(home.Name, home.Native),
                    }),
                    () => _home.Delete(recursive: true),
                ];
                Seq<Exception> failures = rollback.Map(static undo => IO.lift(undo).RunSafe())
                    .Choose(static result => result.Match(Succ: static _ => Option<Exception>.None, Fail: static error => Some(error.ToException()))).Strict();
                if (!failures.IsEmpty)
                    throw new AggregateException(failures.Prepend(startup));
                throw;
            }
        }

        public void Dispose() {
            try {
                _home.Delete(recursive: true);
            } catch (DirectoryNotFoundException) when (!Path.Exists(_home.FullName)) {
            }
            Volatile.Write(ref s_alertLog, null);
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
