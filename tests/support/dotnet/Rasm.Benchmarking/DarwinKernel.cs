using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace Rasm.Benchmarking;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct PerfCounts(ulong Instructions, ulong Cycles, ulong Energy) {
    public static PerfCounts operator -(PerfCounts left, PerfCounts right) => new(left.Instructions - right.Instructions, left.Cycles - right.Cycles, left.Energy - right.Energy);

    public static PerfCounts operator +(PerfCounts left, PerfCounts right) => new(left.Instructions + right.Instructions, left.Cycles + right.Cycles, left.Energy + right.Energy);
}

[StructLayout(LayoutKind.Explicit, Size = 40)]
internal readonly struct ThreadUsage {
    [FieldOffset(0)]
    private readonly ulong _instructions;

    [FieldOffset(8)]
    private readonly ulong _cycles;

    [FieldOffset(32)]
    private readonly ulong _energy;

    public PerfCounts Counts => new(_instructions, _cycles, _energy);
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

    [FieldOffset(336)]
    public readonly ulong Energy;

    [FieldOffset(344)]
    public readonly ulong PerformanceEnergy;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal static partial class DarwinKernel {

    // --- [CONSTANTS]

    private const int MaximumPerfLevels = 8;
    private const string System = "libSystem.B.dylib";
    private const int RusageInfoV6Flavor = 6;
    private const uint ThscTimeEnergyCpiPerPerfLevel = 6;
    private const uint QosClassUnspecified = 0;
    private const uint QosClassUserInteractive = 0x21;

    // --- [COUNTERS]

    public static Fin<LevelCounts> ThreadCounts() {
        Span<ThreadUsage> levels = stackalloc ThreadUsage[MaximumPerfLevels];
        levels.Clear();
        return ThreadSelfCounts(ThscTimeEnergyCpiPerPerfLevel, levels, (nuint)(levels.Length * Unsafe.SizeOf<ThreadUsage>())) switch {
            0 => new LevelCounts(levels[0].Counts, Total(levels)),
            _ => Failed("thread_selfcounts(THSC_TIME_ENERGY_CPI_PER_PERF_LEVEL)"),
        };
    }

    public static Fin<LevelCounts> ProcessCounts()
        => Rusage().Map(static info => new LevelCounts(new PerfCounts(info.PerformanceInstructions, info.PerformanceCycles, info.PerformanceEnergy), new PerfCounts(info.Instructions, info.Cycles, info.Energy)));

    private static PerfCounts Total(ReadOnlySpan<ThreadUsage> levels)
        => levels is [var first, .. var rest] ? first.Counts + Total(rest) : default;

    // --- [FOOTPRINT]

    public static Fin<Footprint> ProcessFootprint() => Rusage().Map(static info => new Footprint((long)info.PhysFootprint, (long)info.IntervalMaxPhysFootprint));

    public static Fin<Unit> ResetFootprintInterval()
        => ProcResetFootprintInterval(Environment.ProcessId) switch {
            0 => unit,
            _ => Failed("proc_reset_footprint_interval"),
        };

    // --- [SCHEDULING]

    public static Fin<Unit> Interactive()
        => QosClassSelf() switch {
            QosClassUserInteractive => unit,
            QosClassUnspecified when Thread.CurrentThread.Priority is ThreadPriority.Highest => unit,
            _ => PthreadSetQosClassSelf(QosClassUserInteractive, 0) switch {
                0 => unit,
                var status => Error.New(status, $"pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE) failed: {Marshal.GetPInvokeErrorMessage(status)}"),
            },
        };

    // --- [IMPORTS]

    private static Fin<RusageInfoV6> Rusage()
        => ProcPidRusage(Environment.ProcessId, RusageInfoV6Flavor, out RusageInfoV6 info) switch {
            0 => info,
            _ => Failed("proc_pid_rusage(RUSAGE_INFO_V6)"),
        };

    private static Error Failed(string call)
        => Marshal.GetLastPInvokeError() switch {
            var errno => Error.New(errno, $"{call} failed: {Marshal.GetPInvokeErrorMessage(errno)}"),
        };

    [LibraryImport(System, EntryPoint = "proc_pid_rusage", SetLastError = true)]
    private static partial int ProcPidRusage(int pid, int flavor, out RusageInfoV6 buffer);

    [LibraryImport(System, EntryPoint = "proc_reset_footprint_interval", SetLastError = true)]
    private static partial int ProcResetFootprintInterval(int pid);

    [LibraryImport(System, EntryPoint = "thread_selfcounts", SetLastError = true)]
    private static partial int ThreadSelfCounts(uint kind, Span<ThreadUsage> destination, nuint size);

    [LibraryImport(System, EntryPoint = "qos_class_self")]
    private static partial uint QosClassSelf();

    [LibraryImport(System, EntryPoint = "pthread_set_qos_class_self_np")]
    private static partial int PthreadSetQosClassSelf(uint qosClass, int relativePriority);
}
