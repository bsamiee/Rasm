using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Text.Json;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Running;
using Perfolizer.Horology;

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
                JsonSerializer.Serialize(host is BenchHost.Rhino || benchmarkCase.Descriptor.HasCategory(CpuCounterDiagnoser.ProcessCounters), ReadingJson.Default.Boolean)),
            (_, true) => new(typeof(PowercapHandler), serializedConfig: null),
            _ => default,
        };
}

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class CpuCounterHandler : IInProcessDiagnoserHandler, IDisposable {
    private readonly IterationRecorder<(int Thread, LevelCounts Counts)> _recorder;
    private bool _process;

    public CpuCounterHandler()
        => _recorder = new(
            () => (_process ? DarwinKernel.ProcessCounts() : DarwinKernel.ThreadCounts()).Map(static counts => (Environment.CurrentManagedThreadId, counts)),
            (windows, _) => ValueTask.FromResult(Counted(windows.Map(window =>
                (Delta(window.Start, window.Stop), window.Operations)))));

    public void Initialize(string? serializedConfig) => _process = JsonSerializer.Deserialize(serializedConfig ?? throw new InvalidDataException(), ReadingJson.Default.Boolean);

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken) => _recorder.HandleAsync(signal, cancellationToken);

    public string SerializeResults() => _recorder.SerializeResults();

    public void Dispose() => _recorder.Dispose();

    private LevelCounts Delta((int Thread, LevelCounts Counts) start, (int Thread, LevelCounts Counts) stop) {
        if (!_process && start.Thread != stop.Thread)
            throw new InvalidDataException("An actual iteration started and stopped on different threads, so its thread counters span two threads.");

        LevelCounts delta = stop.Counts - start.Counts;
        return delta switch {
            { Total: { Cycles: 0 } or { Instructions: 0 } } => throw new InvalidDataException("Apple CPU counters did not advance during an actual iteration."),
            _ when !_process && delta.Performance.Cycles < CpuCounterDiagnoser.PerformanceFloor * delta.Total.Cycles =>
                throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture,
                    $"Benchmark thread ran {(decimal)delta.Performance.Cycles / delta.Total.Cycles:P1} of an iteration's cycles on performance cores, below the {CpuCounterDiagnoser.PerformanceFloor:P0} floor.")),
            _ => delta,
        };
    }

    private static CaseReading Counted(Seq<(LevelCounts Counts, long Operations)> deltas)
        => (deltas.Exists(static delta => delta.Counts.Total.Energy > 0)
            ? new CaseReading().Sampled("energy_nj", deltas.Map(static delta => (double)delta.Counts.Total.Energy / delta.Operations))
            : new CaseReading())
            .Sampled("instructions", deltas.Map(static delta => (double)delta.Counts.Total.Instructions / delta.Operations))
            .Sampled("cycles", deltas.Map(static delta => (double)delta.Counts.Total.Cycles / delta.Operations))
            .Placed("p_core_ratio", Share(deltas));

    private static double Share(Seq<(LevelCounts Counts, long Operations)> deltas) {
        var (performance, total) = deltas.Fold((Performance: UInt128.Zero, Total: UInt128.Zero), static (sum, delta) =>
            (sum.Performance + delta.Counts.Performance.Cycles, sum.Total + delta.Counts.Total.Cycles));
        return (double)performance / (double)total;
    }
}

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class PowercapHandler : IInProcessDiagnoserHandler, IDisposable {
    private IterationRecorder<ImmutableArray<ulong>>? _recorder;

    public void Initialize(string? serializedConfig) { }

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken) {
        if (signal is BenchmarkSignal.BeforeActualRun) {
            cancellationToken.ThrowIfCancellationRequested();
            _recorder = Discover() switch {
                { IsEmpty: false } packages => new(
                    () => Try.lift(() => packages.Select(static package => package.Read()).ToImmutableArray()).Run(),
                    (windows, _) => ValueTask.FromResult(EnergySamples(windows.Map(window =>
                        1_000d * packages.Index().Sum(package => (double)package.Item.Delta(window.Start[package.Index], window.Stop[package.Index])) / window.Operations)))),
                _ => null,
            };
        }

        return _recorder?.HandleAsync(signal, cancellationToken) ?? ValueTask.CompletedTask;
    }

    public string SerializeResults() => _recorder?.SerializeResults() ?? new CaseReading().Encode();

    public void Dispose() => _recorder?.Dispose();

    private static CaseReading EnergySamples(Seq<double> samples)
        => samples.Exists(static value => value > 0d) ? new CaseReading().Sampled("energy_nj", samples) : new CaseReading();

    private static ImmutableArray<PowercapPackage> Discover() {
        try {
            return Directory.GetDirectories("/sys/class/powercap")
                .Select(static path => (Path: path, Zone: Path.GetFileName(path)))
                .Where(static zone => zone.Zone.Contains(':', StringComparison.Ordinal) && IsPackage(zone.Path))
                .OrderBy(static zone => zone.Zone, StringComparer.Ordinal)
                .GroupBy(static zone => zone.Zone[..zone.Zone.IndexOf(':', StringComparison.Ordinal)], StringComparer.Ordinal)
                .Select(static driver => OpenDriver(driver.Select(static zone => zone.Path)))
                .Where(static zones => !zones.IsEmpty)
                .OrderByDescending(static zones => zones.Length)
                .FirstOrDefault() is { IsDefault: false } selected ? selected : [];
        } catch (IOException) {
            return [];
        } catch (UnauthorizedAccessException) {
            return [];
        }
    }

    private static bool IsPackage(string path) {
        try {
            return File.ReadAllText(Path.Join(path, "name")).StartsWith("package-", StringComparison.Ordinal);
        } catch (IOException) {
            return false;
        } catch (UnauthorizedAccessException) {
            return false;
        }
    }

    private static ImmutableArray<PowercapPackage> OpenDriver(IEnumerable<string> paths) {
        try {
            return [.. paths.Select(PowercapPackage.Open)];
        } catch (Exception error) when (error is IOException or UnauthorizedAccessException or InvalidDataException or FormatException or OverflowException) {
            return [];
        }
    }

    private sealed record PowercapPackage(string EnergyPath, ulong Range) {
        internal static PowercapPackage Open(string path) {
            ulong range = ReadCounter(Path.Join(path, "max_energy_range_uj"));
            PowercapPackage package = range > 0
                ? new(Path.Join(path, "energy_uj"), range)
                : throw new InvalidDataException($"Package energy at '{path}' has no positive counter range.");
            _ = package.Read();
            return package;
        }

        internal ulong Read()
            => ReadCounter(EnergyPath) switch {
                var energy when energy <= Range => energy,
                _ => throw new InvalidDataException($"Package energy at '{EnergyPath}' exceeded its counter range."),
            };

        internal ulong Delta(ulong start, ulong stop) => stop >= start ? stop - start : Range - start + stop;

        private static ulong ReadCounter(string path) => ulong.Parse(File.ReadAllText(path), CultureInfo.InvariantCulture);
    }
}

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class InteractiveEngineFactory : IEngineFactory {
    public IEngine Create(EngineParameters parameters) {
        ThreadOverrides qos = new();
        parameters.GlobalSetupAction = qos.Prepare(parameters.GlobalSetupAction);
        parameters.GlobalCleanupAction = qos.Prepare(parameters.GlobalCleanupAction);
        parameters.IterationSetupAction = qos.Prepare(parameters.IterationSetupAction);
        parameters.IterationCleanupAction = qos.Prepare(parameters.IterationCleanupAction);
        parameters.WorkloadActionNoUnroll = qos.Prepare(parameters.WorkloadActionNoUnroll);
        parameters.WorkloadActionUnroll = qos.Prepare(parameters.WorkloadActionUnroll);
        parameters.OverheadActionNoUnroll = qos.Prepare(parameters.OverheadActionNoUnroll);
        parameters.OverheadActionUnroll = qos.Prepare(parameters.OverheadActionUnroll);
        return new InteractiveEngine(new IterationEngineFactory().Create(parameters), qos);
    }

    private sealed class InteractiveEngine(IEngine engine, ThreadOverrides qos) : IEngine {
        public async ValueTask<RunResults> RunAsync() {
            try {
                return await engine.RunAsync().ConfigureAwait(false);
            } finally {
                qos.Dispose();
            }
        }
    }

    private sealed class ThreadOverrides : IDisposable {
        private readonly Dictionary<int, IDisposable?> _threads = [];

        internal Func<ValueTask> Prepare(Func<ValueTask> callback) => () => {
            Apply();
            return callback();
        };

        internal Func<long, IClock, ValueTask<ClockSpan>> Prepare(Func<long, IClock, ValueTask<ClockSpan>> callback) => (invocations, clock) => {
            Apply();
            return callback(invocations, clock);
        };

        private void Apply() {
            int thread = Environment.CurrentManagedThreadId;
            if (!_threads.ContainsKey(thread))
                _threads.Add(thread, DarwinKernel.OverrideThreadQos());
        }

        public void Dispose() {
            foreach (IDisposable? qos in _threads.Values)
                qos?.Dispose();

            _threads.Clear();
        }
    }
}
