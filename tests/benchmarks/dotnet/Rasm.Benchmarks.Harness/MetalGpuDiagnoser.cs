using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics.Metrics;
using System.Globalization;
using BenchmarkDotNet.Analysers;
using BenchmarkDotNet.Columns;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Exporters;
using BenchmarkDotNet.Loggers;
using BenchmarkDotNet.Reports;
using BenchmarkDotNet.Running;
using BenchmarkDotNet.Validators;
using ValidationError = BenchmarkDotNet.Validators.ValidationError;

namespace Rasm.Benchmarks.Harness;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MetalGpuReading(double GpuMilliseconds, double KernelMilliseconds, long Failures, long Samples);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class MetalGpuDiagnoser : IInProcessDiagnoser {

    // --- [CONSTANTS]

    public const string MeterName = "Rasm.Metal";
    public const string GpuDurationInstrument = "rasm.metal.gpu.duration";
    public const string KernelDurationInstrument = "rasm.metal.kernel.duration";
    public const string GpuFailuresInstrument = "rasm.metal.gpu.failures";

    public static MetalGpuDiagnoser Default { get; } = new();

    private static readonly IMetricDescriptor s_gpuMs = new MetalMetricDescriptor("MetalGpuMs", "GPU ms", "Mean Metal GPU execution duration per measured command buffer (ms)", "0.000", UnitType.Dimensionless, "ms", priority: 1);
    private static readonly IMetricDescriptor s_kernelMs = new MetalMetricDescriptor("MetalKernelMs", "Kernel ms", "Mean Metal kernel execution duration per measured command buffer (ms)", "0.000", UnitType.Dimensionless, "ms", priority: 2);
    private static readonly IMetricDescriptor s_failures = new MetalMetricDescriptor("MetalGpuFailures", "GPU Failures", "Total Metal command buffer failures recorded during benchmark run", "0", UnitType.Dimensionless, "Count", priority: 3);

    private readonly ConcurrentDictionary<BenchmarkCase, MetalGpuReading> _readings = [];

    // --- [IDIAGNOSER]

    public IEnumerable<string> Ids => [nameof(MetalGpuDiagnoser)];

    public IEnumerable<IExporter> Exporters => [];

    public IEnumerable<IAnalyser> Analysers => [];

    public RunMode GetRunMode(BenchmarkCase benchmarkCase) => RunMode.NoOverhead;

    public ValueTask HandleAsync(HostSignal signal, DiagnoserActionParameters parameters, CancellationToken cancellationToken) => default;

    public void DisplayResults(ILogger logger) { }

    public IAsyncEnumerable<ValidationError> ValidateAsync(ValidationParameters validationParameters) => AsyncEnumerable.Empty<ValidationError>();

    public IEnumerable<Metric> ProcessResults(DiagnoserResults results) =>
        _readings.TryGetValue(results.BenchmarkCase, out MetalGpuReading? reading)
            ? [
                new Metric(s_gpuMs, reading.GpuMilliseconds),
                new Metric(s_kernelMs, reading.KernelMilliseconds),
                new Metric(s_failures, reading.Failures),
            ]
            : [];

    // --- [IN_PROCESS]

    public InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase) =>
        new(typeof(MetalGpuDiagnoserHandler), MeterName);

    public void DeserializeResults(BenchmarkCase benchmarkCase, string serializedResults) {
        if (serializedResults.Split('|') is not [var gpu, var kernel, var failures, var samples])
            return;
        if (!double.TryParse(gpu, CultureInfo.InvariantCulture, out double gpuMs)
            || !double.TryParse(kernel, CultureInfo.InvariantCulture, out double kernelMs)
            || !long.TryParse(failures, CultureInfo.InvariantCulture, out long failureCount)
            || !long.TryParse(samples, CultureInfo.InvariantCulture, out long sampleCount)) {
            return;
        }
        _readings[benchmarkCase] = new MetalGpuReading(gpuMs, kernelMs, failureCount, sampleCount);
    }

    private sealed class MetalMetricDescriptor(string id, string displayName, string legend, string numberFormat, UnitType unitType, string unitLabel, int priority) : IMetricDescriptor {
        public string Id => id;
        public string DisplayName => displayName;
        public string Legend => legend;
        public string NumberFormat => numberFormat;
        public UnitType UnitType => unitType;
        public string Unit => unitLabel;
        public bool TheGreaterTheBetter => false;
        public int PriorityInCategory => priority;
        public bool GetIsAvailable(Metric metric) => true;
    }
}

public sealed class MetalGpuDiagnoserHandler : IInProcessDiagnoserHandler, IDisposable {
    private readonly Lock _gate = new();
    private MeterListener? _listener;
    private string _meterName = MetalGpuDiagnoser.MeterName;
    private bool _recording;
    private double _gpuSeconds;
    private double _kernelSeconds;
    private long _gpuSamples;
    private long _kernelSamples;
    private long _failures;

    public void Initialize(string? serializedConfig) {
        _meterName = serializedConfig is { Length: > 0 } configured ? configured : MetalGpuDiagnoser.MeterName;
        MeterListener listener = new() {
            InstrumentPublished = (instrument, target) => {
                if (string.Equals(instrument.Meter.Name, _meterName, StringComparison.Ordinal))
                    target.EnableMeasurementEvents(instrument);
            },
        };
        listener.SetMeasurementEventCallback<double>(OnDuration);
        listener.SetMeasurementEventCallback<long>(OnFailure);
        listener.Start();
        _listener = listener;
    }

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken) {
        lock (_gate) {
            _ = signal switch {
                BenchmarkSignal.BeforeActualRun => ResetAndStart(),
                BenchmarkSignal.AfterActualRun => StopRecording(),
                BenchmarkSignal.AfterEngine => CloseListener(),
                BenchmarkSignal.BeforeEngine or BenchmarkSignal.BeforeExtraIteration or BenchmarkSignal.AfterExtraIteration or BenchmarkSignal.SeparateLogic => unit,
            };
        }
        return default;
    }

    private Unit ResetAndStart() {
        (_gpuSeconds, _kernelSeconds, _gpuSamples, _kernelSamples, _failures, _recording) = (0d, 0d, 0L, 0L, 0L, true);
        return unit;
    }

    private Unit StopRecording() {
        _recording = false;
        return unit;
    }

    private Unit CloseListener() {
        Dispose();
        return unit;
    }

    public string SerializeResults() {
        lock (_gate) {
            double meanGpuMs = _gpuSamples > 0L ? _gpuSeconds * 1_000d / _gpuSamples : 0d;
            double meanKernelMs = _kernelSamples > 0L ? _kernelSeconds * 1_000d / _kernelSamples : 0d;
            return string.Create(CultureInfo.InvariantCulture, $"{meanGpuMs:R}|{meanKernelMs:R}|{_failures}|{_gpuSamples}");
        }
    }

    public void Dispose() {
        _listener?.Dispose();
        _listener = null;
    }

    private void OnDuration(Instrument instrument, double measurement, ReadOnlySpan<KeyValuePair<string, object?>> tags, object? state) {
        lock (_gate) {
            if (!_recording)
                return;
            (_gpuSeconds, _gpuSamples, _kernelSeconds, _kernelSamples) = instrument.Name switch {
                MetalGpuDiagnoser.GpuDurationInstrument => (_gpuSeconds + measurement, _gpuSamples + 1L, _kernelSeconds, _kernelSamples),
                MetalGpuDiagnoser.KernelDurationInstrument => (_gpuSeconds, _gpuSamples, _kernelSeconds + measurement, _kernelSamples + 1L),
                _ => (_gpuSeconds, _gpuSamples, _kernelSeconds, _kernelSamples),
            };
        }
    }

    private void OnFailure(Instrument instrument, long measurement, ReadOnlySpan<KeyValuePair<string, object?>> tags, object? state) {
        lock (_gate) {
            if (_recording && string.Equals(instrument.Name, MetalGpuDiagnoser.GpuFailuresInstrument, StringComparison.Ordinal))
                _failures += measurement;
        }
    }
}
