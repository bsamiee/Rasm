using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace Rasm.Benchmarking;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct CpuCounts(double Instructions, double Cycles, double PerformanceCycles, double Energy);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class DarwinKernel {
    private sealed class ThreadQosOverride() : SafeHandle(nint.Zero, ownsHandle: true) {
        public override bool IsInvalid => handle == nint.Zero;

        protected override bool ReleaseHandle() => PthreadOverrideQosClassEnd(handle) is 0;
    }

    [StructLayout(LayoutKind.Explicit, Size = 40)]
    private readonly struct ThreadUsage {
        [FieldOffset(0)] public readonly ulong Instructions;
        [FieldOffset(8)] public readonly ulong Cycles;
        [FieldOffset(32)] public readonly ulong Energy;
    }

    [StructLayout(LayoutKind.Explicit, Size = 464)]
    private readonly struct ProcessUsage {
        [FieldOffset(72)] public readonly ulong Footprint;
        [FieldOffset(248)] public readonly ulong Instructions;
        [FieldOffset(256)] public readonly ulong Cycles;
        [FieldOffset(280)] public readonly ulong IntervalPeakFootprint;
        [FieldOffset(328)] public readonly ulong PerformanceCycles;
        [FieldOffset(336)] public readonly ulong Energy;
    }

    private const string LibSystem = "/usr/lib/libSystem.B.dylib";
    private const int RusageInfoV6 = 6;
    private const uint TimeEnergyCpiPerPerformanceLevel = 6;
    private const uint UserInteractive = 0x21;

    private static readonly Lazy<int> s_performanceLevels = new(static () => {
        nuint size = sizeof(int);
        _ = Require(SysctlByName("hw.nperflevels", out int levels, ref size, 0, 0));
        return levels;
    });

    private static ProcessUsage Usage() {
        _ = Require(ProcPidRusage(Environment.ProcessId, RusageInfoV6, out ProcessUsage usage));
        return usage;
    }

    private static Unit Require(int status, [CallerArgumentExpression(nameof(status))] string call = "")
        => status is 0 ? unit : throw new Win32Exception(Marshal.GetLastPInvokeError(), $"{call} failed. {Marshal.GetLastPInvokeErrorMessage()}");

    // --- [COUNTERS]

    internal static CpuCounts ThreadCounts() {
        ThreadUsage[] levels = new ThreadUsage[s_performanceLevels.Value];
        _ = Require(ThreadSelfCounts(TimeEnergyCpiPerPerformanceLevel, levels, (nuint)MemoryMarshal.AsBytes(levels.AsSpan()).Length));
        return new(levels.Sum(static level => (double)level.Instructions), levels.Sum(static level => (double)level.Cycles), levels[0].Cycles,
            levels.Sum(static level => (double)level.Energy));
    }

    internal static CpuCounts ProcessCounts() {
        ProcessUsage usage = Usage();
        return new(usage.Instructions, usage.Cycles, usage.PerformanceCycles, usage.Energy);
    }

    // --- [MEMORY]

    internal static (long Current, long Peak) Footprint() {
        ProcessUsage usage = Usage();
        return ((long)usage.Footprint, (long)usage.IntervalPeakFootprint);
    }

    internal static Unit ResetPeakFootprint() => Require(ProcResetFootprintInterval(Environment.ProcessId));

    // --- [SCHEDULING]

    internal static IDisposable RaiseThreadPriority() => PthreadOverrideQosClassStart(PthreadSelf(), UserInteractive, 0);

    // --- [NATIVES]

    [LibraryImport(LibSystem, EntryPoint = "proc_pid_rusage", SetLastError = true)]
    private static partial int ProcPidRusage(int pid, int flavor, out ProcessUsage buffer);

    [LibraryImport(LibSystem, EntryPoint = "proc_reset_footprint_interval", SetLastError = true)]
    private static partial int ProcResetFootprintInterval(int pid);

    [LibraryImport(LibSystem, EntryPoint = "thread_selfcounts", SetLastError = true)]
    private static partial int ThreadSelfCounts(uint kind, Span<ThreadUsage> destination, nuint size);

    [LibraryImport(LibSystem, EntryPoint = "sysctlbyname", SetLastError = true, StringMarshalling = StringMarshalling.Utf8)]
    private static partial int SysctlByName(string name, out int previous, ref nuint previousSize, nint next, nuint nextSize);

    [LibraryImport(LibSystem, EntryPoint = "pthread_self")]
    private static partial nint PthreadSelf();

    [LibraryImport(LibSystem, EntryPoint = "pthread_override_qos_class_start_np")]
    private static partial ThreadQosOverride PthreadOverrideQosClassStart(nint thread, uint qosClass, int relativePriority);

    [LibraryImport(LibSystem, EntryPoint = "pthread_override_qos_class_end_np")]
    private static partial int PthreadOverrideQosClassEnd(nint qosOverride);
}
