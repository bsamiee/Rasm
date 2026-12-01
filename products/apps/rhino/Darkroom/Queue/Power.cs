using System.Diagnostics;
using System.Runtime.InteropServices;
using Darkroom.Chain;
using Foundation;
using Rasm.Rhino;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]

namespace Darkroom.Queue;

// --- [SERVICES] ------------------------------------------------------------------------

internal static partial class SafeNativeMethods {
    [LibraryImport("/usr/lib/libSystem.B.dylib", SetLastError = true)]
    private static partial int getrusage(int who, Span<long> usage);

    internal static Fin<long> PeakResident() {
        Span<long> usage = stackalloc long[18];
        (int status, long peak) = (getrusage(0, usage), usage[4]);
        return Fault.Unless(status is 0, DarkroomReason.Failed, Marshal.GetLastPInvokeError()).Map(_ => peak);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MachinePower {

    // --- [HOLDS]

    public static IO<T> HeldAwake<T>(IO<T> run) =>
        (from activity in use(IO.lift(static () => NSProcessInfo.ProcessInfo.BeginActivity(NSActivityOptions.UserInitiated, Session.Activities.Name)), static activity => NSProcessInfo.ProcessInfo.EndActivity(activity))
         from value in run
         select value).Bracket();

    // --- [SHUTDOWN]

    public static IO<Unit> ShutDown =>
        use(IO.lift(static () => Conversions.Required(Process.Start(new ProcessStartInfo("osascript", ["-e", "delay 60", "-e", """tell application "System Events" to shut down"""]) { UseShellExecute = false, CreateNoWindow = true }))))
            .Map(static _ => unit)
            .Bracket();
}
