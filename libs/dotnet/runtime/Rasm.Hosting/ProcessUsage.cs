using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;

namespace Rasm.Hosting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed partial record ProcessUsage(int ProcessId, long Peak, long Resident, TimeSpan User, TimeSpan System) {

    // --- [READS]

    public static IO<ProcessUsage> Current => Of(Environment.ProcessId);

    public static IO<ProcessUsage> Of(int processId)
        => (from process in use(() => Process.GetProcessById(processId))
            from memory in OperatingSystem.IsMacOS() ? Footprints(processId) : IO.lift(() => (Peak: process.PeakWorkingSet64, Resident: process.WorkingSet64))
            from times in IO.lift(() => (User: process.UserProcessorTime, System: process.PrivilegedProcessorTime))
            select new ProcessUsage(processId, memory.Peak, memory.Resident, times.User, times.System)).Bracket();

    [SupportedOSPlatform("macos")]
    private static IO<(long Peak, long Resident)> Footprints(int processId)
        => IO.lift(() => proc_pid_rusage(processId, UsageVersion, out ResourceUsage usage) switch {
            0 => Fin.Succ((Peak: long.CreateSaturating(usage.LifetimeMaxFootprint), Resident: long.CreateSaturating(usage.Footprint))),
            _ => Fin.Fail<(long Peak, long Resident)>(Error.New(new Win32Exception(Marshal.GetLastPInvokeError()))),
        });

    // --- [NATIVES]

    private const int UsageVersion = 4;

    [StructLayout(LayoutKind.Explicit, Size = 296)]
    private readonly struct ResourceUsage {
        [FieldOffset(72)] public readonly ulong Footprint;
        [FieldOffset(240)] public readonly ulong LifetimeMaxFootprint;
    }

    [LibraryImport("/usr/lib/libSystem.B.dylib", SetLastError = true)]
    [SupportedOSPlatform("macos")]
    private static partial int proc_pid_rusage(int pid, int flavor, out ResourceUsage buffer);
}
