using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;

namespace Rasm.Hosting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed partial record ProcessUsage(
    int ProcessId, long ResidentBytes, Option<long> PeakResidentBytes, Option<(long Bytes, long PeakBytes)> Footprint, NodaTime.Duration User, NodaTime.Duration System) {
    public static IO<ProcessUsage> Read(Option<int> processId = default)
        => IO.lift(() => {
            int id = processId.IfNone(static () => Environment.ProcessId);
            return OperatingSystem.IsMacOS() ? Darwin(id) : Managed(id);
        });

    private static ProcessUsage Managed(int processId) {
        using Process process = Process.GetProcessById(processId);
        (TimeSpan user, TimeSpan system) = processId == Environment.ProcessId && Environment.CpuUsage is var cpu
            ? (cpu.UserTime, cpu.PrivilegedTime)
            : (process.UserProcessorTime, process.PrivilegedProcessorTime);
        return new(processId, process.WorkingSet64, Some(process.PeakWorkingSet64), None, user.ToDuration(), system.ToDuration());
    }

    // --- [DARWIN]

    [SupportedOSPlatform("macos")]
    private static Fin<ProcessUsage> Darwin(int processId)
        => proc_pid_rusage(processId, ResourceUsage.Version, out ResourceUsage usage) switch {
            0 => Timebase.Clock.Map(clock => new ProcessUsage(processId, long.CreateSaturating(usage.ResidentSize), None,
                Some((long.CreateSaturating(usage.Footprint), long.CreateSaturating(usage.LifetimeMaxFootprint))),
                clock.Elapsed(usage.UserTime), clock.Elapsed(usage.SystemTime))),
            _ => HostingReason.Refusal(nameof(proc_pid_rusage)),
        };

    private readonly record struct Timebase(uint Numerator, uint Denominator) {
        [SupportedOSPlatform("macos")]
        internal static Fin<Timebase> Clock { get; } = mach_timebase_info(out Timebase scale) switch {
            0 => scale,
            var status => new HostingReason.Refused(nameof(mach_timebase_info), status),
        };

        internal NodaTime.Duration Elapsed(ulong ticks) => NodaTime.Duration.FromNanoseconds((Int128)ticks * Numerator / Denominator);
    }

    [StructLayout(LayoutKind.Explicit, Size = 296)]
    private readonly struct ResourceUsage {
        internal const int Version = 4;

        [FieldOffset(16)] public readonly ulong UserTime;
        [FieldOffset(24)] public readonly ulong SystemTime;
        [FieldOffset(64)] public readonly ulong ResidentSize;
        [FieldOffset(72)] public readonly ulong Footprint;
        [FieldOffset(240)] public readonly ulong LifetimeMaxFootprint;
    }

    [LibraryImport("/usr/lib/libSystem.B.dylib")]
    [SupportedOSPlatform("macos")]
    private static partial int mach_timebase_info(out Timebase scale);

    [LibraryImport("/usr/lib/libSystem.B.dylib", SetLastError = true)]
    [SupportedOSPlatform("macos")]
    private static partial int proc_pid_rusage(int pid, int flavor, out ResourceUsage buffer);
}
