using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using LanguageExt.Traits.Domain;

namespace Rasm.Processes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ProcessIdentifier : DomainType<ProcessIdentifier, int> {
    private readonly int _value;

    private ProcessIdentifier(int value) => _value = value;

    public static ProcessIdentifier Current { get; } = new(Environment.ProcessId);

    public static Fin<ProcessIdentifier> From(int value)
        => value > 0
            ? new ProcessIdentifier(value)
            : new ProcessReason.Invalid(nameof(ProcessIdentifier), string.Create(CultureInfo.InvariantCulture, $"must be positive ({value})"));

    public int To() => _value;

    public override string ToString() => _value.ToString(CultureInfo.InvariantCulture);
}

public sealed record ProcessUsageDelta(
    NodaTime.Duration User,
    NodaTime.Duration System,
    long ResidentBytesDelta,
    long EffectiveBytesDelta,
    Option<long> PeakBytesDelta) {
    public NodaTime.Duration TotalCpu => User + System;
}

public sealed partial record ProcessUsage(
    int ProcessId,
    long ResidentBytes,
    Option<long> PeakResidentBytes,
    Option<(long Bytes, long PeakBytes)> Footprint,
    NodaTime.Duration User,
    NodaTime.Duration System) {
    [SupportedOSPlatform("macos")]
    private readonly record struct Timebase(uint Numerator, uint Denominator) {
        internal static Fin<Timebase> Clock { get; } = mach_timebase_info(out Timebase scale) switch {
            0 when scale.Denominator > 0 => scale,
            0 => new ProcessReason.Refused(nameof(mach_timebase_info), 0),
            var status => new ProcessReason.Refused(nameof(mach_timebase_info), status),
        };

        internal NodaTime.Duration Elapsed(ulong ticks)
            => NodaTime.Duration.FromNanoseconds(((Int128)ticks * Numerator + Denominator / 2u) / Denominator);
    }

    [StructLayout(LayoutKind.Explicit, Size = 296)]
    private readonly struct ResourceUsage {
        internal const int Version = 4;

        [FieldOffset(16)] public readonly ulong UserTime;
        [FieldOffset(24)] public readonly ulong SystemTime;
        [FieldOffset(64)] public readonly ulong ResidentSize;
        [FieldOffset(72)] public readonly ulong Footprint;
        [FieldOffset(80)] public readonly ulong StartTime;
        [FieldOffset(240)] public readonly ulong LifetimeMaxFootprint;
    }

    private const int Esrch = 3;

    private Option<ulong> Birth { get; init; }

    // --- [METRICS]

    public NodaTime.Duration TotalCpu => User + System;

    public Option<long> PeakBytes => Footprint.Map(static memory => memory.PeakBytes) || PeakResidentBytes;

    public long EffectiveBytes => Footprint.Map(static memory => memory.Bytes).IfNone(ResidentBytes);

    public Fin<ProcessUsageDelta> Since(ProcessUsage baseline)
        => baseline.ProcessId != ProcessId
            ? new ProcessReason.Invalid(
                nameof(baseline),
                string.Create(CultureInfo.InvariantCulture, $"process {baseline.ProcessId} does not match {ProcessId}"))
            : Birth != baseline.Birth
                ? new ProcessReason.Invalid(
                    nameof(baseline),
                    string.Create(CultureInfo.InvariantCulture, $"process {ProcessId} has a different start identity"))
                : Difference(baseline);

    private ProcessUsageDelta Difference(ProcessUsage baseline) {
        long resident = ResidentBytes - baseline.ResidentBytes;
        (long bytes, Option<long> peak) = (Footprint, baseline.Footprint)
            .Apply(static (current, prior) => (current.Bytes - prior.Bytes, Some(current.PeakBytes - prior.PeakBytes)))
            .As().IfNone(() => (resident, (PeakResidentBytes, baseline.PeakResidentBytes).Apply(static (current, prior) => current - prior).As()));
        return new ProcessUsageDelta(User - baseline.User, System - baseline.System, resident, bytes, peak);
    }

    // --- [READS]

    public static IO<ProcessUsage> Read(Option<int> processId = default)
        => IO.lift(processId.Traverse(ProcessIdentifier.From).As().Map(static found => found.IfNone(ProcessIdentifier.Current))).Bind(Read);

    public static IO<ProcessUsage> Read(ProcessIdentifier processId)
        => OperatingSystem.IsMacOS() ? Darwin(processId.To()) : Managed(processId.To());

    private static IO<ProcessUsage> Managed(int processId)
        => IO.lift(() => ReadProcess(processId))
            | @catch(
                static error => error.HasException<ArgumentException>() || error.HasException<InvalidOperationException>(),
                error => IO.fail<ProcessUsage>(new ProcessReason.MissingProcess(processId, error)))
            | @catch(
                static error => error.HasException<Win32Exception>(),
                error => IO.fail<ProcessUsage>(new ProcessReason.Refused(nameof(Process.GetProcessById),
                    error.Exception.Map(static exception => exception is Win32Exception native ? native.NativeErrorCode : 0).IfNone(0), error)));

    private static Fin<ProcessUsage> ReadProcess(int processId) {
        using Process process = Process.GetProcessById(processId);
        DateTime start = process.StartTime;
        bool current = processId == Environment.ProcessId;
        (TimeSpan user, TimeSpan system) = current && Environment.CpuUsage is var cpu
            ? (cpu.UserTime, cpu.PrivilegedTime)
            : (process.UserProcessorTime, process.PrivilegedProcessorTime);
        Option<long> peak = Some(process.PeakWorkingSet64).Filter(static bytes => bytes > 0);
        ProcessUsage usage = new(processId, process.WorkingSet64, peak, None, user.ToDuration(), system.ToDuration()) { Birth = Some((ulong)start.ToUniversalTime().Ticks) };
        return current ? usage : Rechecked();

        Fin<ProcessUsage> Rechecked() {
            process.Refresh();
            return !process.HasExited && process.StartTime == start ? usage : new ProcessReason.MissingProcess(processId);
        }
    }

    public static IO<(T Value, ProcessUsage Before, ProcessUsage After, ProcessUsageDelta Delta)> Measure<T>(IO<T> body, Option<ProcessIdentifier> processId = default) {
        ProcessIdentifier target = processId.IfNone(ProcessIdentifier.Current);
        return from before in Read(target)
               from value in body
               from after in Read(target)
               from delta in IO.lift(after.Since(before))
               select (value, before, after, delta);
    }

    // --- [DARWIN]

    [SupportedOSPlatform("macos")]
    private static IO<ProcessUsage> Darwin(int processId)
        => IO.lift(() => proc_pid_rusage(processId, ResourceUsage.Version, out ResourceUsage usage) switch {
            0 => Timebase.Clock.Map(clock => new ProcessUsage(
                processId,
                long.CreateSaturating(usage.ResidentSize),
                None,
                Some((long.CreateSaturating(usage.Footprint), long.CreateSaturating(usage.LifetimeMaxFootprint))),
                clock.Elapsed(usage.UserTime),
                clock.Elapsed(usage.SystemTime)) { Birth = Some(usage.StartTime) }),
            _ => Marshal.GetLastPInvokeError() switch {
                Esrch => new ProcessReason.MissingProcess(processId),
                var error => new ProcessReason.Refused(nameof(proc_pid_rusage), error),
            },
        });

    [LibraryImport("/usr/lib/libSystem.B.dylib")]
    [SupportedOSPlatform("macos")]
    private static partial int mach_timebase_info(out Timebase scale);

    [LibraryImport("/usr/lib/libSystem.B.dylib", SetLastError = true)]
    [SupportedOSPlatform("macos")]
    private static partial int proc_pid_rusage(int pid, int flavor, out ResourceUsage buffer);
}
