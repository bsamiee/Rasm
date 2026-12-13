using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace Rasm.Benchmarking;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct PerfCounts(ulong Instructions, ulong Cycles) {
    public static PerfCounts operator -(PerfCounts left, PerfCounts right) => new(left.Instructions - right.Instructions, left.Cycles - right.Cycles);

    public static PerfCounts operator +(PerfCounts left, PerfCounts right) => new(left.Instructions + right.Instructions, left.Cycles + right.Cycles);
}

internal readonly record struct LevelCounts(PerfCounts Performance, PerfCounts Total) {
    public static LevelCounts operator -(LevelCounts left, LevelCounts right) => new(left.Performance - right.Performance, left.Total - right.Total);
}

[StructLayout(LayoutKind.Explicit, Size = 464)]
internal readonly struct RusageInfoV6 {
    [FieldOffset(72)]
    public readonly ulong PhysFootprint;

    [FieldOffset(248)]
    public readonly ulong Instructions;

    [FieldOffset(256)]
    public readonly ulong Cycles;

    [FieldOffset(280)]
    public readonly ulong IntervalMaxPhysFootprint;

    [FieldOffset(320)]
    public readonly ulong PerformanceInstructions;

    [FieldOffset(328)]
    public readonly ulong PerformanceCycles;
}

[InlineArray(DarwinKernel.MaximumPerfLevels)]
internal struct PerfLevels {
    private PerfCounts _level;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal static partial class DarwinKernel {

    // --- [CONSTANTS]

    internal const int MaximumPerfLevels = 8;
    private const string System = "libSystem.B.dylib";
    private const int RusageInfoV6Flavor = 6;
    private const uint ThscCpiPerPerfLevel = 2;
    private const uint QosClassUserInteractive = 0x21;

    // --- [COUNTERS]

    public static Fin<LevelCounts> ThreadCounts() {
        PerfLevels buffer = default;
        Span<PerfCounts> levels = buffer;
        return ThreadSelfCounts(ThscCpiPerPerfLevel, levels, (nuint)(levels.Length * Unsafe.SizeOf<PerfCounts>())) switch {
            0 => new LevelCounts(levels[0], Total(levels)),
            _ => Failed("thread_selfcounts(THSC_CPI_PER_PERF_LEVEL)"),
        };
    }

    public static Fin<LevelCounts> ProcessCounts() =>
        Rusage().Map(static info => new LevelCounts(new PerfCounts(info.PerformanceInstructions, info.PerformanceCycles), new PerfCounts(info.Instructions, info.Cycles)));

    private static PerfCounts Total(ReadOnlySpan<PerfCounts> levels) {
        PerfCounts total = default;
        foreach (PerfCounts level in levels)
            total += level;
        return total;
    }

    // --- [FOOTPRINT]

    public static Fin<Footprint> ProcessFootprint() => Rusage().Map(static info => new Footprint((long)info.PhysFootprint, (long)info.IntervalMaxPhysFootprint));

    public static Fin<Unit> ResetFootprintInterval() =>
        ProcResetFootprintInterval(Environment.ProcessId) switch {
            0 => unit,
            _ => Failed("proc_reset_footprint_interval"),
        };

    // --- [SCHEDULING]

    public static Fin<Unit> Interactive() =>
        QosClassSelf() switch {
            QosClassUserInteractive => unit,
            _ => PthreadSetQosClassSelf(QosClassUserInteractive, 0) switch {
                0 => unit,
                var status => Error.New(status, $"pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE) failed: {Marshal.GetPInvokeErrorMessage(status)}"),
            },
        };

    // --- [IMPORTS]

    private static Fin<RusageInfoV6> Rusage() =>
        ProcPidRusage(Environment.ProcessId, RusageInfoV6Flavor, out RusageInfoV6 info) switch {
            0 => info,
            _ => Failed("proc_pid_rusage(RUSAGE_INFO_V6)"),
        };

    private static Error Failed(string call) =>
        Marshal.GetLastPInvokeError() switch {
            var errno => Error.New(errno, $"{call} failed: {Marshal.GetPInvokeErrorMessage(errno)}"),
        };

    [LibraryImport(System, EntryPoint = "proc_pid_rusage", SetLastError = true)]
    private static partial int ProcPidRusage(int pid, int flavor, out RusageInfoV6 buffer);

    [LibraryImport(System, EntryPoint = "proc_reset_footprint_interval", SetLastError = true)]
    private static partial int ProcResetFootprintInterval(int pid);

    [LibraryImport(System, EntryPoint = "thread_selfcounts", SetLastError = true)]
    private static partial int ThreadSelfCounts(uint kind, Span<PerfCounts> destination, nuint size);

    [LibraryImport(System, EntryPoint = "qos_class_self")]
    private static partial uint QosClassSelf();

    [LibraryImport(System, EntryPoint = "pthread_set_qos_class_self_np")]
    private static partial int PthreadSetQosClassSelf(uint qosClass, int relativePriority);
}
