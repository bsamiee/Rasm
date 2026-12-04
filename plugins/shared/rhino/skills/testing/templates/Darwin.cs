using System.Collections.Immutable;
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

namespace Tests;

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class RhinoProcess {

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
    private static readonly StrongBox<object?> CoreInstance = new();

    private static Task Main(string[] args) {
        string owner = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        string profiles = Path.Combine(Path.GetTempPath(), "rhino-test-profiles");
        PruneProfiles(profiles);
        DirectoryInfo home = Directory.CreateDirectory(Path.Combine(profiles, Environment.ProcessId.ToString(CultureInfo.InvariantCulture)));
        DirectoryInfo data = home.CreateSubdirectory(Path.Combine("Library", "Application Support"));
        string release = $"{Major}.0";
        string[] seeds = [Path.Combine("McNeel", "RegInfo.json"), Path.Combine("McNeel", "Rhinoceros", release, "License Manager"), Path.Combine("McNeel", "Rhinoceros", release, "keypairs")];
        foreach (string file in seeds.Select(seed => Path.Combine(owner, seed)).SelectMany(static seed => File.Exists(seed) ? [seed] : Directory.Exists(seed) ? Directory.EnumerateFiles(seed, "*", SearchOption.AllDirectories) : [])) {
            FileInfo copy = new(Path.Combine(data.FullName, Path.GetRelativePath(owner, file)));
            copy.Directory?.Create();
            File.Copy(file, copy.FullName, overwrite: true);
        }
        (string Name, string Value)[] variables = [("HOME", home.FullName), ("CFFIXED_USER_HOME", home.FullName),
            ("RHINO_TEST_PREFERENCES", Path.Combine(home.CreateSubdirectory(Path.Combine("Library", "Preferences")).FullName, AppDomain.CurrentDomain.FriendlyName)),
            (Alerts, Path.Combine(home.FullName, "alerts.log"))];
        foreach ((string name, string value) in variables) {
            Environment.SetEnvironmentVariable(name, value);
            Export(name, value, overwrite: 1);
        }
        Resolver.Initialize(ResolveApplication());
        CFRunLoopAddSource(CFRunLoopGetMain(), Source, Marshal.ReadIntPtr(NativeLibrary.GetExport(NativeLibrary.Load(CoreFoundation), "kCFRunLoopCommonModes")));
        Task tests = Task.Run(async () => {
            int status = await TestPlatformTestFramework.RunAsync(args, SelfRegisteredExtensions.AddSelfRegisteredExtensions).ConfigureAwait(false);
            try { home.Delete(recursive: true); } catch (IOException) { }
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
        foreach (string folder in Directory.EnumerateDirectories(profiles)) {
            if (int.TryParse(Path.GetFileName(folder), NumberStyles.Integer, CultureInfo.InvariantCulture, out int pid) && pid != Environment.ProcessId && Probe(pid, 0) < 0 && Marshal.GetLastPInvokeError() == NoSuchProcess)
                try { Directory.Delete(folder, recursive: true); } catch (IOException) { }
        }
    }

    private static unsafe nint Sourced() {
        nint* context = stackalloc nint[10];
        context[9] = (nint)(delegate* unmanaged<nint, void>)&Booting;
        return CFRunLoopSourceCreate(0, 0, context);
    }

    [UnmanagedCallersOnly]
    private static void Booting(nint _) {
        try {
            Boot();
        } catch (Exception exception) {
            Booted.SetException(exception);
            return;
        }
        Booted.SetResult();
        Looped();
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static unsafe void Boot() {
        nint core = Libraries.Aggregate((nint)0, static (_, library) => Opened(Path.Combine(Resolver.RhinoSystemDirectory, library), Lazy | Global) is not 0 and var opened ? opened : throw new DllNotFoundException(Marshal.PtrToStringUTF8(Unopened())));
        ((delegate* unmanaged<byte, void>)NativeLibrary.GetExport(core, "_Z14RhSetBatchModeb"))(1);
        if (Mode is RhinoMode.Interface)
            Launched(core);
        else
            Headless();
        Captured();
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static void Headless() => CoreInstance.Value = new RhinoCore();

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static unsafe void Launched(nint core) {
        ((delegate* unmanaged<delegate* unmanaged<void>, void>)NativeLibrary.GetExport(core, "RhSetDotNetStartProc"))(&Initialized);
        Send(Send(Class.GetHandle("MRDocumentController"), "alloc"), "init");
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
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static void Looped() => NSApplication.SharedApplication.Run();

    private static unsafe nint Signalled(Func<nint> work) {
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
        AssemblyLoadContext.Default.LoadFromAssemblyPath(Path.Combine(Resolver.RhinoSystemDirectory, "RhCore.framework", "Resources", string.Create(CultureInfo.InvariantCulture, $"dotnetstart.{Environment.Version.Major}.dll")))
            .GetType("dotnetstart.DotNetInitialization")?.GetMethod("Start")?.Invoke(null, [Mode is RhinoMode.Headless ? "headless" : ""]);

    private static async partial Task RequestedAsync() {
        NSRunningApplication[] interactive = NSRunningApplication.GetRunningApplications($"com.mcneel.rhinoceros.{Major}");
        if (interactive.Length > 0)
            throw new InvalidOperationException($"Interactive Rhino {Major} is already running (PID {string.Join(", ", interactive.Select(static app => app.ProcessIdentifier))}); close it before running Rhino tests so Cloud Zoo licensing does not prompt");
        HostLock.Value = await AcquireLockAsync(Path.Combine(Path.GetTempPath(), "rhino-test-host.lock"), TestContext.Current.CancellationToken).ConfigureAwait(false);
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
    public static partial RhinoDoc? Untitled() {
        using NSString key = new("runtimeSerialNumber");
        return NSDocumentController.SharedDocumentController.OpenUntitledDocument(displayDocument: false, out NSError _)?.ValueForKey(key) is NSNumber serial
            ? RhinoDoc.FromRuntimeSerialNumber(serial.UInt32Value)
            : null;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    public static partial void Close(RhinoDoc doc) {
        if (Mode is RhinoMode.Headless) {
            doc.Dispose();
            return;
        }
        doc.Modified = false;
        if (Sent(Class.GetHandle("MRDocument"), Selector.GetHandle("documentFromRuntimeSerialNumber:"), doc.RuntimeSerialNumber) is not 0 and var document)
            Send(document, "close");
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
    private static unsafe partial int Action(int signal, byte* action, byte* previous);

    [LibraryImport("libc", EntryPoint = "kill", SetLastError = true)]
    private static partial int Probe(int pid, int signal);

    [LibraryImport("libc", EntryPoint = "setenv", StringMarshalling = StringMarshalling.Utf8)]
    private static partial int Export(string name, string value, int overwrite);

    [LibraryImport("libc", EntryPoint = "_exit")]
    private static partial void Terminate(int status);

    [LibraryImport(CoreFoundation)]
    private static partial nint CFRunLoopGetMain();

    [LibraryImport(CoreFoundation)]
    private static unsafe partial nint CFRunLoopSourceCreate(nint allocator, nint order, nint* context);

    [LibraryImport(CoreFoundation)]
    private static partial void CFRunLoopAddSource(nint loop, nint source, nint mode);

    [LibraryImport(CoreFoundation)]
    private static partial void CFRunLoopSourceSignal(nint source);

    [LibraryImport(CoreFoundation)]
    private static partial void CFRunLoopWakeUp(nint loop);

    [LibraryImport(CoreFoundation)]
    private static partial void CFRunLoopRun();
}
