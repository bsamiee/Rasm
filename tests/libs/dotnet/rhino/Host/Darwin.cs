using System.ComponentModel;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Loader;
using System.Runtime.Versioning;
using AppKit;
using Foundation;
using ObjCRuntime;
using Rhino;
using Rhino.Runtime.InProcess;
using RhinoInside;
using Xunit;
using Xunit.MicrosoftTestingPlatform;

[assembly: SupportedOSPlatform("macos")]

namespace Rasm.Rhino.Tests.Host;

// --- [COMPOSITION] ---------------------------------------------------------------------

public static unsafe partial class RhinoProcess {

    // --- [PROCESS]

    private const string CoreFoundation = "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation";
    private const string Objective = "/usr/lib/libobjc.A.dylib";
    private const int Lazy = 0x1;
    private const int Global = 0x8;
    private const int SignalAction = 16;
    private const int NoSuchProcess = 3;

    private static readonly ImmutableArray<string> Libraries = ["OpenNURBS.framework/Versions/A/OpenNURBS", "libresvg_rhino.dylib", "CustomViews.framework/Versions/A/CustomViews", "Sparkle.framework/Versions/B/Sparkle", "libOpenImageIORH.dylib", "libOpenImageIO_UtilRH.dylib", "RhCore.framework/Versions/A/RhCore"];
    private static readonly ImmutableArray<int> Signals = [4, 6, 10, 11];
    private static readonly TimeSpan Queued = TimeSpan.FromMinutes(10);
    private static readonly TimeSpan Poll = TimeSpan.FromMilliseconds(250);
    private static readonly string Major = AppContext.GetData("RhinoVersion") is string version ? version.Split('.')[0] : throw new InvalidOperationException("RhinoVersion");
    private static readonly nint Source = Sourced();

    private static readonly StrongBox<FileStream?> HostLock = new();
    private static readonly Atom<Option<object>> CoreInstance = Atom(Option<object>.None);

    private static Task Main(string[] args) {
        string owner = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        string profiles = Path.Combine(Path.GetTempPath(), "rasm-rhino-profiles");
        PruneProfiles(profiles);
        DirectoryInfo home = Directory.CreateDirectory(Path.Combine(profiles, Environment.ProcessId.ToString(CultureInfo.InvariantCulture)));
        DirectoryInfo data = home.CreateSubdirectory(Path.Combine("Library", "Application Support"));
        string release = $"{Major}.0";
        Seq(Path.Combine("McNeel", "RegInfo.json"), Path.Combine("McNeel", "Rhinoceros", release, "License Manager"), Path.Combine("McNeel", "Rhinoceros", release, "keypairs"))
            .Map(seed => Path.Combine(owner, seed))
            .Bind(static seed => File.Exists(seed) ? Seq(seed) : Directory.Exists(seed) ? toSeq(Directory.EnumerateFiles(seed, "*", SearchOption.AllDirectories)) : Seq<string>())
            .Map(file => (From: file, To: new FileInfo(Path.Combine(data.FullName, Path.GetRelativePath(owner, file)))))
            .Iter(static copy => {
                copy.To.Directory?.Create();
                File.Copy(copy.From, copy.To.FullName, overwrite: true);
            });
        Seq(("HOME", home.FullName), ("CFFIXED_USER_HOME", home.FullName),
                ("RASM_RHINO_PREFERENCES", Path.Combine(home.CreateSubdirectory(Path.Combine("Library", "Preferences")).FullName, AppDomain.CurrentDomain.FriendlyName)),
                ("RASM_RHINO_ALERTS", Path.Combine(home.FullName, "alerts.log")))
            .Iter(static variable => {
                Environment.SetEnvironmentVariable(variable.Item1, variable.Item2);
                Export(variable.Item1, variable.Item2, overwrite: 1);
            });
        Resolver.Initialize(ResolveApplication());
        CFRunLoopAddSource(CFRunLoopGetMain(), Source, Marshal.ReadIntPtr(NativeLibrary.GetExport(NativeLibrary.Load(CoreFoundation), "kCFRunLoopCommonModes")));
        Task tests = Task.Run(async () => {
            int status = await TestPlatformTestFramework.RunAsync(args, SelfRegisteredExtensions.AddSelfRegisteredExtensions).ConfigureAwait(false);
            Try.lift(() => home.Delete(recursive: true)).Run();
            Terminate(status);
        }, CancellationToken.None);
        CFRunLoopRun();
        return tests;
    }

    private static string ResolveApplication() =>
        AppContext.GetData("RhinoApplication") is string app && Directory.Exists(app)
            ? app
            : System.Runtime.InteropServices.RuntimeEnvironment.GetRuntimeDirectory() switch {
                var runtime when runtime.IndexOf("/Contents/", StringComparison.Ordinal) is > 0 and var at => runtime[..at],
                var runtime => throw new DirectoryNotFoundException($"Rhino application bundle absent from RhinoApplication and runtime path '{runtime}'"),
            };

    private static void PruneProfiles(string profiles) {
        if (!Directory.Exists(profiles))
            return;
        toSeq(Directory.EnumerateDirectories(profiles))
            .Filter(static folder => int.TryParse(Path.GetFileName(folder), NumberStyles.Integer, CultureInfo.InvariantCulture, out int pid) && pid != Environment.ProcessId && Probe(pid, 0) < 0 && Marshal.GetLastPInvokeError() == NoSuchProcess)
            .Iter(static folder => ignore(Try.lift(() => Directory.Delete(folder, recursive: true)).Run()));
    }

    private static nint Sourced() {
        nint* context = stackalloc nint[10];
        context[9] = (nint)(delegate* unmanaged<nint, void>)&Booting;
        return CFRunLoopSourceCreate(0, 0, context);
    }

    [UnmanagedCallersOnly]
    private static void Booting(nint _) =>
        Started.Value.Iter(static booted => Try.lift(Boot).Run().Match(
            Succ: _ => {
                booted.SetResult();
                Looped();
            },
            Fail: error => booted.SetException(error.ToException())));

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static Unit Boot() {
        nint core = OpenLibraries();
        EnableBatchMode(core);
        return Mode switch {
            RhinoMode.Headless => Headless(),
            RhinoMode.Interface => Launched(core),
        };
    }

    private static nint OpenLibraries() =>
        Libraries
            .Select(static library => Opened(Path.Combine(Resolver.RhinoSystemDirectory, library), Lazy | Global) is not 0 and var opened ? opened : throw new DllNotFoundException(Marshal.PtrToStringUTF8(Unopened())))
            .ToArray()[^1];

    private static void EnableBatchMode(nint core) =>
        ((delegate* unmanaged<byte, void>)NativeLibrary.GetExport(core, "_Z14RhSetBatchModeb"))(1);

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static Unit Headless() {
        CoreInstance.Swap(static _ => Some((object)new RhinoCore()));
        return Captured();
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static Unit Launched(nint core) {
        ((delegate* unmanaged<delegate* unmanaged<void>, void>)NativeLibrary.GetExport(core, "RhSetDotNetStartProc"))(&Initialized);
        ignore(Send(Send(Class.GetHandle("MRDocumentController"), "alloc"), "init"));
        nint application = Send(Class.GetHandle("MRApplication"), "sharedApplication");
        nint controller = Signalled(static () => Send(Send(Class.GetHandle("AppController"), "alloc"), "init"));
        ((delegate* unmanaged<int, void>)NativeLibrary.GetExport(core, "RhinoMacLibraryStart"))(0);
        Send(application, "setSettings:", Send(Send(Class.GetHandle("MRAppSettings"), "alloc"), "init"));
        using NSString licensed = new("applicationLicenseIsValid");
        using NSNumber valid = NSNumber.FromBoolean((((delegate* unmanaged<nint, byte, ulong>)NativeLibrary.GetExport(core, "_ZN20CRhinoLicenseManager7IsValidEb"))(
            ((delegate* unmanaged<nint, nint>)NativeLibrary.GetExport(core, "_ZN9CRhinoApp14LicenseManagerEv"))(((delegate* unmanaged<nint>)NativeLibrary.GetExport(core, "_Z8RhinoAppv"))()), 0) & 1) is 1);
        (Runtime.GetNSObject<NSObject>(controller) ?? throw new EntryPointNotFoundException("AppController")).SetValueForKey(valid, licensed);
        NSNotificationCenter.DefaultCenter.PostNotificationName(
            Runtime.GetNSObject<NSString>(Marshal.ReadIntPtr(NativeLibrary.GetExport(core, "MRApplicationDidFinishLaunchingNotification")))?.ToString() ?? throw new EntryPointNotFoundException("MRApplicationDidFinishLaunchingNotification"),
            anObject: null);
        return Captured();
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static void Looped() => NSApplication.SharedApplication.Run();

    private static nint Signalled(Func<nint> work) {
        byte[] held = new byte[Signals.Length * SignalAction];
        fixed (byte* saved = held) {
            for (int at = 0; at < Signals.Length; at++)
                if (Action(Signals[at], action: null, saved + (at * SignalAction)) < 0)
                    throw new Win32Exception(Marshal.GetLastPInvokeError());
            nint result = work();
            for (int at = 0; at < Signals.Length; at++)
                if (Action(Signals[at], saved + (at * SignalAction), previous: null) < 0)
                    throw new Win32Exception(Marshal.GetLastPInvokeError());
            return result;
        }
    }

    [UnmanagedCallersOnly]
    private static void Initialized() =>
        ignore(AssemblyLoadContext.Default.LoadFromAssemblyPath(Path.Combine(Resolver.RhinoSystemDirectory, "RhCore.framework", "Resources", string.Create(CultureInfo.InvariantCulture, $"dotnetstart.{Environment.Version.Major}.dll")))
            .GetType("dotnetstart.DotNetInitialization")?.GetMethod("Start")?.Invoke(null, [Mode switch { RhinoMode.Headless => "headless", RhinoMode.Interface => "" }]));

    private static async partial Task RequestedAsync() {
        NSRunningApplication[] interactive = NSRunningApplication.GetRunningApplications($"com.mcneel.rhinoceros.{Major}");
        if (interactive.Length > 0)
            throw new InvalidOperationException($"Interactive Rhino {Major} is already running (PID {string.Join(", ", interactive.Select(static app => app.ProcessIdentifier))}); close it before running Rhino tests so Cloud Zoo licensing does not prompt");
        HostLock.Value = await AcquireLockAsync(Path.Combine(Path.GetTempPath(), "rasm-rhino-host.lock"), TestContext.Current.CancellationToken).ConfigureAwait(false);
        CFRunLoopSourceSignal(Source);
        CFRunLoopWakeUp(CFRunLoopGetMain());
    }

    private static async Task<FileStream> AcquireLockAsync(string path, CancellationToken cancellation) {
        long start = TimeProvider.System.GetTimestamp();
        using PeriodicTimer timer = new(Poll);
        while (true) {
            try {
                return new FileStream(path, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
            } catch (IOException) when (TimeProvider.System.GetElapsedTime(start) < Queued) {
                await timer.WaitForNextTickAsync(cancellation).ConfigureAwait(false);
            } catch (IOException waited) {
                throw new TimeoutException($"Another Rhino test host held '{path}' for {Queued}; one Rhino boots at a time on a machine", waited);
            }
        }
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    internal static partial RhinoDoc? Untitled() {
        using NSString key = new("runtimeSerialNumber");
        return NSDocumentController.SharedDocumentController.OpenUntitledDocument(displayDocument: false, out NSError _)?.ValueForKey(key) is NSNumber serial
            ? RhinoDoc.FromRuntimeSerialNumber(serial.UInt32Value)
            : null;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    internal static partial void Close(RhinoDoc doc) =>
        ignore(Mode switch {
            RhinoMode.Headless => fun(doc.Dispose)(),
            RhinoMode.Interface => CloseDocument(doc),
        });

    private static Unit CloseDocument(RhinoDoc doc) {
        doc.Modified = false;
        if (Sent(Class.GetHandle("MRDocument"), Selector.GetHandle("documentFromRuntimeSerialNumber:"), doc.RuntimeSerialNumber) is not 0 and var document)
            ignore(Send(document, "close"));
        return unit;
    }

    // --- [INTEROP]

    private static nint Send(nint receiver, string selector) => Sent(receiver, Selector.GetHandle(selector));

    private static nint Send(nint receiver, string selector, nint argument) => Sent(receiver, Selector.GetHandle(selector), argument);

    [LibraryImport(Objective, EntryPoint = "objc_msgSend")]
    private static partial nint Sent(nint receiver, nint selector);

    [LibraryImport(Objective, EntryPoint = "objc_msgSend")]
    private static partial nint Sent(nint receiver, nint selector, nint argument);

    [LibraryImport(Objective, EntryPoint = "objc_msgSend")]
    private static partial nint Sent(nint receiver, nint selector, uint argument);

    [LibraryImport("libc", EntryPoint = "dlopen", StringMarshalling = StringMarshalling.Utf8)]
    private static partial nint Opened(string path, int mode);

    [LibraryImport("libc", EntryPoint = "dlerror")]
    private static partial nint Unopened();

    [LibraryImport("libc", EntryPoint = "sigaction", SetLastError = true)]
    private static partial int Action(int signal, byte* action, byte* previous);

    [LibraryImport("libc", EntryPoint = "kill", SetLastError = true)]
    private static partial int Probe(int pid, int signal);

    [LibraryImport("libc", EntryPoint = "setenv", StringMarshalling = StringMarshalling.Utf8)]
    private static partial int Export(string name, string value, int overwrite);

    [LibraryImport("libc", EntryPoint = "_exit")]
    private static partial void Terminate(int status);

    [LibraryImport(CoreFoundation)]
    private static partial nint CFRunLoopGetMain();

    [LibraryImport(CoreFoundation)]
    private static partial nint CFRunLoopSourceCreate(nint allocator, nint order, nint* context);

    [LibraryImport(CoreFoundation)]
    private static partial void CFRunLoopAddSource(nint loop, nint source, nint mode);

    [LibraryImport(CoreFoundation)]
    private static partial void CFRunLoopSourceSignal(nint source);

    [LibraryImport(CoreFoundation)]
    private static partial void CFRunLoopWakeUp(nint loop);

    [LibraryImport(CoreFoundation)]
    private static partial void CFRunLoopRun();

}
