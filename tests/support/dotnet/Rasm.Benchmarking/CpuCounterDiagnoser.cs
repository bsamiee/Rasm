using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Text.Json;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Running;

namespace Rasm.Benchmarking;

// --- [CONSTANTS] -----------------------------------------------------------------------

public static class CpuCounterDiagnoser {
    public const string ProcessCounters = nameof(ProcessCounters);
    internal const decimal PerformanceFloor = 0.98m;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CpuCounterCollector(BenchHost host) : CaseDiagnoser(nameof(CpuCounterDiagnoser)) {
    public override InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase)
        => (OperatingSystem.IsMacOS(), OperatingSystem.IsLinux()) switch {
            (true, _) => new(typeof(CpuCounterHandler),
                JsonSerializer.Serialize(host is BenchHost.Rhino || benchmarkCase.Descriptor.HasCategory(CpuCounterDiagnoser.ProcessCounters) ||
                    AwaitsWork(benchmarkCase.Descriptor.WorkloadMethod.ReturnType), ReadingJson.Default.Boolean)),
            (_, true) => new(typeof(PowercapHandler), serializedConfig: null),
            _ => default,
        };

    private static bool AwaitsWork(Type result)
        => (result.IsConstructedGenericType ? result.GetGenericTypeDefinition() : result) is var type
            && (type == typeof(Task) || type == typeof(ValueTask) || type == typeof(Task<>) || type == typeof(ValueTask<>));
}

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class CpuCounterHandler : IInProcessDiagnoserHandler, IDisposable {
    private IterationRecorder<(Option<int> Thread, LevelCounts Counts)>? _recorder;
    private IterationRecorder<(Option<int> Thread, LevelCounts Counts)> Recorder
        => _recorder ?? throw new InvalidOperationException("The CPU counter handler was used before initialization.");

    public void Initialize(string? serializedConfig) {
        bool process = JsonSerializer.Deserialize(serializedConfig ?? throw new InvalidDataException(), ReadingJson.Default.Boolean);
        _recorder = new(
            process
                ? static () => DarwinKernel.ProcessCounts().Map(static counts => (Option<int>.None, counts))
                : static () => DarwinKernel.ThreadCounts().Map(static counts => (Some(Environment.CurrentManagedThreadId), counts)),
            static (windows, _) => ValueTask.FromResult(Counted(windows.Map(static window => (Delta(window.Start, window.Stop), window.Operations)))));
    }

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken) => Recorder.HandleAsync(signal, cancellationToken);

    public string SerializeResults() => Recorder.SerializeResults();

    public void Dispose() => _recorder?.Dispose();

    private static LevelCounts Delta((Option<int> Thread, LevelCounts Counts) start, (Option<int> Thread, LevelCounts Counts) stop)
        => start.Thread == stop.Thread ? (stop.Counts - start.Counts) switch {
            { Total: { Cycles: 0 } or { Instructions: 0 } } => throw new InvalidDataException("Apple CPU counters did not advance during an actual iteration."),
            var delta when start.Thread.IsSome && delta.Performance.Cycles < CpuCounterDiagnoser.PerformanceFloor * delta.Total.Cycles =>
                throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture,
                    $"Benchmark thread ran {(decimal)delta.Performance.Cycles / delta.Total.Cycles:P1} of an iteration's cycles on performance cores, below the {CpuCounterDiagnoser.PerformanceFloor:P0} floor.")),
            var delta => delta,
        } : throw new InvalidDataException("An actual iteration started and stopped on different threads, so its thread counters span two threads.");

    private static CaseReading Counted(Seq<(LevelCounts Counts, long Operations)> deltas)
        => (deltas.Exists(static delta => delta.Counts.Total.Energy > 0)
            ? new CaseReading().Sampled("energy_nj", deltas.Map(static delta => (double)delta.Counts.Total.Energy / delta.Operations))
            : new CaseReading())
            .Sampled("instructions", deltas.Map(static delta => (double)delta.Counts.Total.Instructions / delta.Operations))
            .Sampled("cycles", deltas.Map(static delta => (double)delta.Counts.Total.Cycles / delta.Operations))
            .Placed("p_core_ratio", Share(deltas));

    private static double Share(Seq<(LevelCounts Counts, long Operations)> deltas) {
        (UInt128 performance, UInt128 total) = deltas.Fold((Performance: UInt128.Zero, Total: UInt128.Zero), static (sum, delta) =>
            (sum.Performance + delta.Counts.Performance.Cycles, sum.Total + delta.Counts.Total.Cycles));
        return (double)performance / (double)total;
    }
}

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class PowercapHandler : IInProcessDiagnoserHandler, IDisposable {
    private IterationRecorder<ImmutableArray<ulong>>? _recorder;

    public void Initialize(string? serializedConfig) { }

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken)
        => signal is BenchmarkSignal.BeforeActualRun
            ? StartAsync(cancellationToken)
            : _recorder?.HandleAsync(signal, cancellationToken) ?? ValueTask.CompletedTask;

    private ValueTask StartAsync(CancellationToken cancellationToken) {
        cancellationToken.ThrowIfCancellationRequested();
        _recorder = Discover() switch {
            { IsEmpty: false } packages => new(
                () => Try.lift(() => packages.Select(static package => package.Read()).ToImmutableArray()).Run(),
                (windows, _) => ValueTask.FromResult(EnergySamples(windows.Map(window => (double)packages.Index().Aggregate(
                    UInt128.Zero, (total, package) => total + package.Item.DeltaNanojoules(window.Start[package.Index], window.Stop[package.Index])) / window.Operations)))),
            _ => null,
        };
        return _recorder?.HandleAsync(BenchmarkSignal.BeforeActualRun, cancellationToken) ?? ValueTask.CompletedTask;
    }

    public string SerializeResults() => _recorder?.SerializeResults() ?? new CaseReading().Encode();

    public void Dispose() => _recorder?.Dispose();

    private static CaseReading EnergySamples(Seq<double> samples)
        => samples.Exists(static value => value > 0d) ? new CaseReading().Sampled("energy_nj", samples) : new CaseReading();

    private static ImmutableArray<PowercapPackage> Discover() {
        try {
            return Directory.GetDirectories("/sys/class/powercap")
                .Select(static path => (Path: path, Zone: Path.GetFileName(path)))
                .Select(static zone => (zone.Path, zone.Zone, Separator: zone.Zone.IndexOf(':', StringComparison.Ordinal)))
                .Where(static zone => zone.Separator >= 0 && zone.Separator == zone.Zone.LastIndexOf(':'))
                .OrderBy(static zone => zone.Zone, StringComparer.Ordinal)
                .GroupBy(static zone => zone.Zone[..zone.Separator], StringComparer.Ordinal)
                .Select(static driver => OpenDriver(driver.Key, driver.Select(static zone => zone.Path)))
                .Where(static zones => !zones.IsEmpty)
                .OrderByDescending(static zones => zones.Length)
                .FirstOrDefault() is { IsDefault: false } selected ? selected : [];
        } catch (IOException) {
            return [];
        } catch (UnauthorizedAccessException) {
            return [];
        }
    }

    private static ImmutableArray<PowercapPackage> OpenDriver(string driver, IEnumerable<string> paths) {
        try {
            return [.. paths.Where(static path => File.ReadAllText(Path.Join(path, "name")).StartsWith("package-", StringComparison.Ordinal))
                .Select(path => PowercapPackage.Open(path, usesRaplRange: driver is "intel-rapl" or "intel-rapl-mmio"))];
        } catch (Exception error) when (error is IOException or UnauthorizedAccessException or InvalidDataException or FormatException or OverflowException) {
            return [];
        }
    }

    private sealed record PowercapPackage(string EnergyPath, ulong MaximumMicrojoules, UInt128 PeriodNanojoules) {
        private const uint NanojoulesPerMicrojoule = 1_000;

        internal static PowercapPackage Open(string path, bool usesRaplRange) {
            ulong range = ReadCounter(Path.Join(path, "max_energy_range_uj"));
            UInt128 period = range switch {
                0 => throw new InvalidDataException($"Package energy at '{path}' has no positive counter range."),
                _ => WrapPeriodNanojoules(range, usesRaplRange),
            };
            PowercapPackage package = new(Path.Join(path, "energy_uj"), range, period);
            _ = package.Read();
            return package;
        }

        internal ulong Read()
            => ReadCounter(EnergyPath) switch {
                var energy when energy <= MaximumMicrojoules => energy,
                _ => throw new InvalidDataException($"Package energy at '{EnergyPath}' exceeded its counter range."),
            };

        internal UInt128 DeltaNanojoules(ulong start, ulong stop)
            => stop >= start
                ? ToNanojoules(stop - start)
                : PeriodNanojoules - ToNanojoules(start - stop);

        private static UInt128 WrapPeriodNanojoules(ulong range, bool usesRaplRange) {
            UInt128 maximum = ToNanojoules(range);
            UInt128 raplTick = (maximum + uint.MaxValue - 1) / uint.MaxValue;
            return usesRaplRange && raplTick * uint.MaxValue / NanojoulesPerMicrojoule == range
                ? raplTick * ((UInt128)uint.MaxValue + 1)
                : maximum;
        }

        private static UInt128 ToNanojoules(ulong microjoules) => (UInt128)microjoules * NanojoulesPerMicrojoule;

        private static ulong ReadCounter(string path) => ulong.Parse(File.ReadAllText(path), CultureInfo.InvariantCulture);
    }
}

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class InteractiveEngineFactory : IEngineFactory {
    public IEngine Create(EngineParameters engineParameters) => new InteractiveEngine(new IterationEngineFactory().Create(engineParameters));

    private sealed class InteractiveEngine(IEngine engine) : IEngine {
        public async ValueTask<RunResults> RunAsync() {
            using IDisposable? qos = OperatingSystem.IsMacOS() ? DarwinKernel.OverrideThreadQos() : null;
            return await engine.RunAsync().ConfigureAwait(false);
        }
    }
}
