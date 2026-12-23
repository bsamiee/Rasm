using System.Runtime.InteropServices;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace Rasm.Benchmarking;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct PerfCounts(ulong Instructions, ulong Cycles, ulong Energy) {
    public static PerfCounts operator -(PerfCounts stop, PerfCounts start)
        => start.FitsWithin(stop)
            ? new(stop.Instructions - start.Instructions, stop.Cycles - start.Cycles, stop.Energy - start.Energy)
            : throw new InvalidDataException("Apple CPU counters moved backwards during an actual iteration.");

    public static PerfCounts operator +(PerfCounts left, PerfCounts right)
        => checked(new(left.Instructions + right.Instructions, left.Cycles + right.Cycles, left.Energy + right.Energy));

    internal bool FitsWithin(PerfCounts total) => Instructions <= total.Instructions && Cycles <= total.Cycles && Energy <= total.Energy;
}

internal readonly record struct LevelCounts(PerfCounts Performance, PerfCounts Total) {
    public static LevelCounts operator -(LevelCounts stop, LevelCounts start)
        => (stop.Performance - start.Performance, stop.Total - start.Total) switch {
            (var performance, var total) when performance.FitsWithin(total) => new(performance, total),
            _ => throw new InvalidDataException("Apple performance-core counts advanced beyond the total CPU counts during an actual iteration."),
        };
}

internal readonly record struct Footprint(long CurrentBytes, long IntervalPeakBytes);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class DarwinKernel {
    private const string LibSystem = "/usr/lib/libSystem.B.dylib";
    private static readonly Lazy<Fin<int>> s_performanceLevels = new(ReadPerformanceLevels);

    // --- [COUNTERS]

    public static Fin<LevelCounts> ThreadCounts()
        => OperatingSystem.IsMacOSVersionAtLeast(12, 4)
            ? s_performanceLevels.Value.Bind(ReadThreadCounts)
            : Error.New("Darwin thread self-counts require macOS 12.4 or newer.");

    public static Fin<LevelCounts> ProcessCounts()
        => ProcPidRusage(Environment.ProcessId, RusageInfoV6.Flavor, out RusageInfoV6 usage) switch {
            0 => (usage.Performance, usage.Total) switch {
                (_, { Instructions: 0 } or { Cycles: 0 }) => Error.New("Darwin process instruction and cycle counters require a host that exposes hardware CPU counters."),
                (var performance, var total) when performance.FitsWithin(total) => new LevelCounts(performance, total),
                _ => Error.New("Darwin performance-core counts exceed the process-wide CPU counts."),
            },
            _ => ErrnoFailure("proc_pid_rusage(RUSAGE_INFO_V6)"),
        };

    private static Fin<LevelCounts> ReadThreadCounts(int count) {
        Span<ThreadUsage> levels = stackalloc ThreadUsage[count];
        levels.Clear();
        return ThreadSelfCounts(ThreadCountKind.TimeEnergyCpiPerPerformanceLevel, levels, (nuint)MemoryMarshal.AsBytes(levels).Length) switch {
            0 => new LevelCounts(levels[0].Counts, Total(levels)),
            _ => ErrnoFailure("thread_selfcounts(THSC_TIME_ENERGY_CPI_PER_PERF_LEVEL)"),
        };
    }

    private static PerfCounts Total(ReadOnlySpan<ThreadUsage> levels) => levels is [var first, .. var rest] ? first.Counts + Total(rest) : default;

    private static unsafe Fin<int> ReadPerformanceLevels() {
        int count = 0;
        nuint size = sizeof(int);
        return (SysctlByName("hw.nperflevels", &count, ref size, 0, 0), size, count) switch {
            (0, sizeof(int), > 1) => count,
            (0, sizeof(int), 1) => RequirePerformanceCores(count),
            (0, _, _) => Error.New("Darwin returned an unsupported CPU performance-level layout."),
            _ => ErrnoFailure("sysctlbyname(hw.nperflevels)"),
        };
    }

    private static unsafe Fin<int> RequirePerformanceCores(int levels) {
        ReadOnlySpan<byte> performance = "Performance\0"u8;
        Span<byte> name = stackalloc byte[performance.Length];
        nuint size = (nuint)name.Length;
        fixed (byte* buffer = name) {
            return (SysctlByName("hw.perflevel0.name", buffer, ref size, 0, 0), size) switch {
                (0, var length) when length == (nuint)name.Length && name.SequenceEqual(performance) => levels,
                (0, _) => Error.New("Darwin thread counter measurements require Apple performance cores. Use a Mac with performance cores or select process-wide counters."),
                _ => ErrnoFailure("sysctlbyname(hw.perflevel0.name)"),
            };
        }
    }

    // --- [MEMORY]

    public static Fin<Footprint> ProcessFootprint()
        => ProcPidRusage(Environment.ProcessId, RusageInfoV4.Flavor, out RusageInfoV4 usage) switch {
            0 when usage is { PhysFootprint: <= long.MaxValue, IntervalMaxPhysFootprint: <= long.MaxValue }
                => new Footprint((long)usage.PhysFootprint, (long)usage.IntervalMaxPhysFootprint),
            0 => Error.New("Darwin process footprint exceeds the signed byte range."),
            _ => ErrnoFailure("proc_pid_rusage(RUSAGE_INFO_V4)"),
        };

    public static Fin<Unit> ResetFootprintInterval()
        => ProcResetFootprintInterval(Environment.ProcessId) switch {
            0 => unit,
            _ => ErrnoFailure("proc_reset_footprint_interval"),
        };

    // --- [QOS]

    public static IDisposable? OverrideThreadQos() {
        QosClass current = QosClassSelf();
        return current is QosClass.UserInteractive || (current is QosClass.Unspecified && Thread.CurrentThread.Priority is ThreadPriority.Highest)
            ? null
            : PthreadOverrideQosClassStart(PthreadSelf(), QosClass.UserInteractive, 0) switch {
                { IsInvalid: false } owned => owned,
                var invalid => RejectOverride(invalid),
            };
    }

    private static ThreadQosOverride RejectOverride(ThreadQosOverride invalid) {
        Error failure = ErrnoFailure("pthread_override_qos_class_start_np(QOS_CLASS_USER_INTERACTIVE)");
        invalid.Dispose();
        throw failure.ToException();
    }

    private sealed class ThreadQosOverride : SafeHandle {
        public ThreadQosOverride() : base(nint.Zero, ownsHandle: true) { }

        public override bool IsInvalid => handle == nint.Zero;

        protected override bool ReleaseHandle() => PthreadOverrideQosClassEnd(handle) is 0;
    }

    // --- [NATIVES]

    private static Error ErrnoFailure(string call)
        => Marshal.GetLastPInvokeError() switch {
            0 => Error.New($"{call} failed without reporting errno."),
            var errno => Error.New(errno, $"{call} failed: {Marshal.GetPInvokeErrorMessage(errno)}"),
        };

    private enum ThreadCountKind : uint {
        TimeEnergyCpiPerPerformanceLevel = 6,
    }

    private enum QosClass : uint {
        Unspecified = 0,
        UserInteractive = 0x21,
    }

    [StructLayout(LayoutKind.Explicit, Size = 40)]
    private readonly struct ThreadUsage {
        [FieldOffset(0)] private readonly ulong _instructions;
        [FieldOffset(8)] private readonly ulong _cycles;
        [FieldOffset(32)] private readonly ulong _energy;

        public PerfCounts Counts => new(_instructions, _cycles, _energy);
    }

    [StructLayout(LayoutKind.Explicit, Size = 296)]
    private readonly struct RusageInfoV4 {
        internal const int Flavor = 4;

        [FieldOffset(72)] public readonly ulong PhysFootprint;
        [FieldOffset(280)] public readonly ulong IntervalMaxPhysFootprint;
    }

    [StructLayout(LayoutKind.Explicit, Size = 464)]
    private readonly struct RusageInfoV6 {
        internal const int Flavor = 6;

        [FieldOffset(248)] private readonly ulong _instructions;
        [FieldOffset(256)] private readonly ulong _cycles;
        [FieldOffset(320)] private readonly ulong _performanceInstructions;
        [FieldOffset(328)] private readonly ulong _performanceCycles;
        [FieldOffset(336)] private readonly ulong _energy;
        [FieldOffset(344)] private readonly ulong _performanceEnergy;

        public PerfCounts Total => new(_instructions, _cycles, _energy);
        public PerfCounts Performance => new(_performanceInstructions, _performanceCycles, _performanceEnergy);
    }

    [LibraryImport(LibSystem, EntryPoint = "proc_pid_rusage", SetLastError = true)]
    private static partial int ProcPidRusage(int pid, int flavor, out RusageInfoV4 buffer);

    [LibraryImport(LibSystem, EntryPoint = "proc_pid_rusage", SetLastError = true)]
    private static partial int ProcPidRusage(int pid, int flavor, out RusageInfoV6 buffer);

    [LibraryImport(LibSystem, EntryPoint = "proc_reset_footprint_interval", SetLastError = true)]
    private static partial int ProcResetFootprintInterval(int pid);

    [LibraryImport(LibSystem, EntryPoint = "thread_selfcounts", SetLastError = true)]
    private static partial int ThreadSelfCounts(ThreadCountKind kind, Span<ThreadUsage> destination, nuint size);

    [LibraryImport(LibSystem, EntryPoint = "sysctlbyname", SetLastError = true, StringMarshalling = StringMarshalling.Utf8)]
    private static partial int SysctlByName(string name, void* previous, ref nuint previousSize, nint next, nuint nextSize);

    [LibraryImport(LibSystem, EntryPoint = "qos_class_self")]
    private static partial QosClass QosClassSelf();

    [LibraryImport(LibSystem, EntryPoint = "pthread_self")]
    private static partial nint PthreadSelf();

    [LibraryImport(LibSystem, EntryPoint = "pthread_override_qos_class_start_np", SetLastError = true)]
    private static partial ThreadQosOverride PthreadOverrideQosClassStart(nint thread, QosClass qosClass, int relativePriority);

    [LibraryImport(LibSystem, EntryPoint = "pthread_override_qos_class_end_np")]
    private static partial int PthreadOverrideQosClassEnd(nint qosOverride);
}
