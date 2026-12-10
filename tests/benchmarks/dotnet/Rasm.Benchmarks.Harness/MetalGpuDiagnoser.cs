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

internal sealed record MetalGpuReading(double GpuMilliseconds, double KernelMilliseconds, long Failures, long Samples);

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

    // --- [MEASUREMENT]

    private long _expectedCommands;

    internal static long ExpectedCommands => Interlocked.Read(ref Default._expectedCommands);

    public static void ExpectCommandBuffers(int count = 1) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(count);
        Interlocked.Add(ref Default._expectedCommands, count);
    }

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
                .. reading.Samples > 0L ? new[] { new Metric(s_gpuMs, reading.GpuMilliseconds), new Metric(s_kernelMs, reading.KernelMilliseconds) } : [],
                new Metric(s_failures, reading.Failures),
            ]
            : [];

    // --- [IN_PROCESS]

    public InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase) =>
        new(typeof(MetalGpuDiagnoserHandler), MeterName);

    public void DeserializeResults(BenchmarkCase benchmarkCase, string serializedResults) =>
        _readings[benchmarkCase] = serializedResults.Split('|') switch {
            [var gpu, var kernel, var failures, var samples] => new MetalGpuReading(
                double.Parse(gpu, CultureInfo.InvariantCulture),
                double.Parse(kernel, CultureInfo.InvariantCulture),
                long.Parse(failures, CultureInfo.InvariantCulture),
                long.Parse(samples, CultureInfo.InvariantCulture)),
            _ => throw new InvalidDataException("Invalid Metal GPU diagnoser result."),
        };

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
    private static readonly TimeSpan s_completionTimeout = TimeSpan.FromSeconds(30);
    private readonly Lock _gate = new();
    private MeterListener? _listener;
    private string _meterName = MetalGpuDiagnoser.MeterName;
    private bool _recording;
    private double _gpuSeconds;
    private double _kernelSeconds;
    private long _gpuSamples;
    private long _kernelSamples;
    private long _failures;
    private long _before;
    private long _expected;
    private TaskCompletionSource? _drained;

    public void Initialize(string? serializedConfig) {
        _meterName = serializedConfig is { Length: > 0 } configured ? configured : MetalGpuDiagnoser.MeterName;
        MeterListener listener = new() {
            InstrumentPublished = (instrument, target) => {
                if (string.Equals(instrument.Meter.Name, _meterName, StringComparison.Ordinal))
                    target.EnableMeasurementEvents(instrument);
            },
        };
        listener.SetMeasurementEventCallback<double>(OnDuration);
        listener.SetMeasurementEventCallback<long>(OnCount);
        listener.Start();
        _listener = listener;
    }

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken) =>
        signal switch {
            BenchmarkSignal.BeforeActualRun => ResetAndStartAsync(),
            BenchmarkSignal.AfterActualRun => StopRecordingAsync(cancellationToken),
            BenchmarkSignal.AfterEngine => CloseListenerAsync(),
            BenchmarkSignal.BeforeEngine or BenchmarkSignal.BeforeExtraIteration or BenchmarkSignal.AfterExtraIteration or BenchmarkSignal.SeparateLogic => default,
        };

    private ValueTask ResetAndStartAsync() {
        lock (_gate) {
            (_gpuSeconds, _kernelSeconds, _gpuSamples, _kernelSamples, _failures, _recording) = (0d, 0d, 0L, 0L, 0L, true);
            _before = MetalGpuDiagnoser.ExpectedCommands;
            _expected = 0L;
            _drained = null;
        }
        return default;
    }

    private async ValueTask StopRecordingAsync(CancellationToken cancellationToken) {
        Task pending;
        lock (_gate) {
            _expected = MetalGpuDiagnoser.ExpectedCommands - _before;
            if (_expected <= 0L) {
                _recording = false;
                throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture, $"Metal profile recorded no expected command buffers for the actual run ({_gpuSamples} GPU durations and {_kernelSamples} kernel durations)."));
            }
            pending = _gpuSamples >= _expected && _kernelSamples >= _expected
                ? Task.CompletedTask
                : (_drained = new(TaskCreationOptions.RunContinuationsAsynchronously)).Task;
        }
        try {
            await pending.WaitAsync(s_completionTimeout, TimeProvider.System, cancellationToken).ConfigureAwait(false);
        } catch (TimeoutException error) {
            lock (_gate)
                throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture, $"Metal completion barrier timed out with {_gpuSamples} GPU durations and {_kernelSamples} kernel durations for {_expected} expected command buffers."), error);
        } finally {
            lock (_gate) {
                _recording = false;
                _drained = null;
            }
        }
        lock (_gate) {
            if (_gpuSamples != _expected || _kernelSamples != _expected || _failures is not 0L)
                throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture, $"Metal telemetry recorded {_gpuSamples} GPU durations, {_kernelSamples} kernel durations, and {_failures} failures for {_expected} expected command buffers."));
        }
    }

    private ValueTask CloseListenerAsync() {
        Dispose();
        return default;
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
            if (_drained is { } drained && _gpuSamples >= _expected && _kernelSamples >= _expected)
                _ = drained.TrySetResult();
        }
    }

    private void OnCount(Instrument instrument, long measurement, ReadOnlySpan<KeyValuePair<string, object?>> tags, object? state) {
        lock (_gate) {
            if (_recording && instrument.Name is MetalGpuDiagnoser.GpuFailuresInstrument)
                _failures += measurement;
        }
    }
}
