using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;

namespace Rasm.Hosting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class ProcessUsage {
    public static IO<(int ProcessId, long PeakBytes, long ResidentBytes, Option<long> FootprintBytes, NodaTime.Duration User, NodaTime.Duration System)> Read(
        Option<int> processId = default)
        => IO.lift(() => {
            int id = processId.IfNone(static () => Environment.ProcessId);
            if (!OperatingSystem.IsMacOS()) {
                using Process process = Process.GetProcessById(id);
                return Fin.Succ((
                    id, process.PeakWorkingSet64, process.WorkingSet64, Option<long>.None, process.UserProcessorTime.ToDuration(), process.PrivilegedProcessorTime.ToDuration()));
            }

            return proc_pid_rusage(id, ResourceUsage.Version, out ResourceUsage usage) switch {
                0 => Timebase.Clock.Map(clock => (
                    id, long.CreateSaturating(usage.LifetimeMaxFootprint), long.CreateSaturating(usage.ResidentSize), Some(long.CreateSaturating(usage.Footprint)),
                    clock.Elapsed(usage.UserTime), clock.Elapsed(usage.SystemTime))),
                _ => HostingReason.Refusal(nameof(proc_pid_rusage)),
            };
        });

    // --- [DARWIN]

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
