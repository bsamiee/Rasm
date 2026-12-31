using System.ComponentModel;
using System.Globalization;
using System.Runtime;

namespace Rasm.Benchmarking;

// --- [VALUES] --------------------------------------------------------------------------

public static class CpuCounterDiagnoser {
    public const string ProcessCounters = nameof(ProcessCounters);
}

// --- [TYPES] ---------------------------------------------------------------------------

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class CpuCounterHandler : IterationHandler<ImmutableArray<(string Metric, double? Value)>> {
    private sealed class PackageEnergy {
        private readonly ImmutableArray<(string Zone, double Range)> _zones;
        private ImmutableArray<double> _last;
        private double _microjoules;

        internal PackageEnergy() {
            try {
                _zones = [.. Directory.GetDirectories("/sys/class/powercap", "*:*")
                    .OrderDescending(StringComparer.Ordinal)
                    .Select(static zone => (Zone: zone, Name: File.ReadAllText(Path.Join(zone, "name"))))
                    .Where(static zone => zone.Name.StartsWith("package-", StringComparison.Ordinal))
                    .DistinctBy(static zone => zone.Name, StringComparer.Ordinal)
                    .Select(static zone => (zone.Zone, Counter(zone.Zone, "max_energy_range_uj")))];
                _last = [.. _zones.Select(static zone => Counter(zone.Zone, "energy_uj"))];
            } catch (Exception error) when (error is IOException or UnauthorizedAccessException) {
                _zones = [];
            }
        }

        internal double? Nanojoules() {
            ImmutableArray<double> read = [.. _zones.Select(static zone => Counter(zone.Zone, "energy_uj"))];
            _microjoules += _zones.Index().Sum(zone => read[zone.Index] - _last[zone.Index] + (read[zone.Index] < _last[zone.Index] ? zone.Item.Range : 0d));
            _last = read;
            return _zones.IsEmpty ? null : 1e3d * _microjoules;
        }

        private static double Counter(string zone, string name) => ulong.Parse(File.ReadAllText(Path.Join(zone, name)), CultureInfo.InvariantCulture);
    }

    private const string Cycles = "cycles";
    private const string PerformanceCycles = "performance_cycles";
    private const double PerformanceFloor = 0.98d;

    private readonly PackageEnergy? _packages = OperatingSystem.IsLinux() ? new() : null;
    private bool _wholeProcess;

    public override void Initialize(string? serializedConfig) => _wholeProcess = serializedConfig is CpuCounterDiagnoser.ProcessCounters;

    private protected override ImmutableArray<(string Metric, double? Value)> Mark() {
        CpuCounts? counts = (OperatingSystem.IsMacOS(), _wholeProcess) switch {
            (false, _) => null,
            (true, true) => DarwinKernel.ProcessCounts(),
            (true, false) => DarwinKernel.ThreadCounts(),
        };
        return [
            ("instructions", counts?.Instructions),
            (Cycles, counts?.Cycles),
            (PerformanceCycles, counts?.PerformanceCycles),
            ("energy_nj", counts is { Energy: > 0d and var energy } ? energy : _packages?.Nanojoules()),
            ("gc_pause_ns", GC.GetTotalPauseDuration().TotalNanoseconds),
            ("jit_ns", JitInfo.GetCompilationTime().TotalNanoseconds),
            ("jit_methods", JitInfo.GetCompiledMethodCount()),
        ];
    }

    private protected override ValueTask<CaseReading> ReadAsync(
        ImmutableArray<(ImmutableArray<(string Metric, double? Value)> Start, ImmutableArray<(string Metric, double? Value)> Stop, long Operations)> iterations,
        CancellationToken cancellationToken) {
        ImmutableSortedDictionary<string, ImmutableArray<double>> series = iterations
            .SelectMany(static iteration => iteration.Start.Zip(iteration.Stop, (start, stop) => (start.Metric, Spent: (stop.Value - start.Value) / iteration.Operations)))
            .Where(static sample => sample.Spent is not null)
            .GroupBy(static sample => sample.Metric, static sample => sample.Spent.GetValueOrDefault(), StringComparer.Ordinal)
            .ToImmutableSortedDictionary(static metric => metric.Key, static metric => metric.ToImmutableArray(), StringComparer.Ordinal);
        return ValueTask.FromResult(series.TryGetValue(Cycles, out ImmutableArray<double> cycles) && series.TryGetValue(PerformanceCycles, out ImmutableArray<double> performance)
            ? (performance.Sum() / cycles.Sum()) switch {
                double.NaN => throw new InvalidDataException("This Mac exposes no CPU counters, as a virtual machine does."),
                < PerformanceFloor and var share when !_wholeProcess => throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture,
                    $"Performance cores ran {share:P1} of the measured cycles, below {PerformanceFloor:P0}.")),
                var share => new CaseReading { Series = series.Remove(PerformanceCycles), Host = ImmutableSortedDictionary<string, double>.Empty.Add("p_core_ratio", share) },
            }
            : new CaseReading { Series = series });
    }
}
