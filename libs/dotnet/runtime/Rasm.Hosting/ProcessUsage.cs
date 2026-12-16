using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;

namespace Rasm.Hosting;

// --- [MODELS] --------------------------------------------------------------------------

public sealed partial record ProcessUsage(int ProcessId, long Peak, long Resident, NodaTime.Duration User, NodaTime.Duration System) {

    // --- [READS]

    public static IO<ProcessUsage> Current => Of(Environment.ProcessId);

    public static IO<ProcessUsage> Of(int processId)
        => (from process in use(() => Process.GetProcessById(processId))
            from memory in OperatingSystem.IsMacOS() ? Footprints(processId) : IO.lift(() => (Peak: process.PeakWorkingSet64, Resident: process.WorkingSet64))
            select new ProcessUsage(processId, memory.Peak, memory.Resident, process.UserProcessorTime.ToDuration(), process.PrivilegedProcessorTime.ToDuration())).Bracket();

    [SupportedOSPlatform("macos")]
    private static IO<(long Peak, long Resident)> Footprints(int processId)
        => IO.lift(() => proc_pid_rusage(processId, RUSAGE_INFO.V4, out ResourceUsage usage) switch {
            0 => Fin.Succ((Peak: long.CreateSaturating(usage.LifetimeMaxFootprint), Resident: long.CreateSaturating(usage.Footprint))),
            _ => HostingReason.Refusal,
        });

    // --- [NATIVES]

    private enum RUSAGE_INFO {
        V4 = 4,
    }

    [StructLayout(LayoutKind.Explicit, Size = 296)]
    private readonly struct ResourceUsage {
        [FieldOffset(72)] public readonly ulong Footprint;
        [FieldOffset(240)] public readonly ulong LifetimeMaxFootprint;
    }

    [LibraryImport("/usr/lib/libSystem.B.dylib", SetLastError = true)]
    [SupportedOSPlatform("macos")]
    private static partial int proc_pid_rusage(int pid, RUSAGE_INFO flavor, out ResourceUsage buffer);
}
