using System.ComponentModel;
using System.Diagnostics.Metrics;
using System.Globalization;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Engines;
using BenchmarkDotNet.Running;

namespace Rasm.Benchmarking;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct Completion(double GpuSeconds, double ScheduleSeconds);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MetalGpuDiagnoser {
    public static void ExpectCommandBuffers(int count = 1) => MetalGpuCollector.Expect(count);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MetalGpuCollector : CaseDiagnoser, IDisposable {
    private static readonly Atom<Option<MetalGpuCollector>> s_active = Atom(Option<MetalGpuCollector>.None);

    internal MetalGpuCollector(TimeProvider clock) : base(nameof(MetalGpuDiagnoser)) {
        Buffers = new CommandBuffers(clock);
        try {
            _ = s_active.Swap(held => held.IsNone ? Some(this) : throw new InvalidOperationException("A Metal benchmark session is already collecting GPU measurements."));
        } catch {
            Buffers.Dispose();
            throw;
        }
    }

    internal CommandBuffers Buffers { get; }

    internal static CommandBuffers Active
        => s_active.Value.Map(static collector => collector.Buffers).IfNone(static () => throw new InvalidOperationException("No Metal benchmark session is collecting GPU measurements."));

    internal static void Expect(int count) => _ = s_active.Value.Iter(active => active.Buffers.Expect(count));

    public override InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase) => new(typeof(MetalGpuHandler), serializedConfig: null);

    public void Dispose() {
        try {
            Buffers.Dispose();
        } finally {
            _ = s_active.Swap(held => held.Filter(active => !ReferenceEquals(active, this)));
        }
    }
}

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class MetalGpuHandler : IInProcessDiagnoserHandler, IDisposable {
    private readonly CommandBuffers _buffers = MetalGpuCollector.Active;
    private readonly IterationRecorder<long> _recorder;
    private (long Expected, long Failures) _base;

    public MetalGpuHandler() => _recorder = new(() => _buffers.Expected, ClosedAsync, OpenedAsync);

    public void Initialize(string? serializedConfig) { }

    public ValueTask HandleAsync(BenchmarkSignal signal, InProcessDiagnoserActionArgs args, CancellationToken cancellationToken)
        => _recorder.HandleAsync(signal, cancellationToken);

    public string SerializeResults() => _recorder.SerializeResults();

    public void Dispose() => _recorder.Dispose();

    private async ValueTask OpenedAsync(CancellationToken cancellationToken) {
        (long expected, long failures, _) = await _buffers.DrainedAsync(cancellationToken).ConfigureAwait(false);
        _base = (expected, failures);
    }

    private async ValueTask<CaseReading> ClosedAsync(Seq<(long Start, long Stop, long Operations)> windows, CancellationToken cancellationToken) {
        (long expected, long failures, Seq<Completion> completions) = await _buffers.DrainedAsync(cancellationToken).ConfigureAwait(false);
        DigestValidator.RequireEqual("Completed command buffers during the actual stage", expected - _base.Expected, (long)completions.Count);
        return (failures - _base.Failures, windows.Count(static window => window.Stop <= window.Start)) switch {
            ( > 0L and var failed, _) => throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture, $"{failed} Metal command buffers failed during the actual stage.")),
            (_, var idle) when idle == windows.Count => new CaseReading(),
            (_, > 0) => throw new InvalidDataException("An actual iteration committed no command buffer it reported through ExpectCommandBuffers, while others did."),
            _ => new CaseReading()
                .Sampled("gpu_ns", Windowed(windows, completions, static completion => completion.GpuSeconds))
                .Sampled("schedule_ns", Windowed(windows, completions, static completion => completion.ScheduleSeconds)),
        };
    }

    private Seq<double> Windowed(Seq<(long Start, long Stop, long Operations)> windows, Seq<Completion> completions, Func<Completion, double> seconds)
        => windows.Map(window => completions.Skip((int)(window.Start - _base.Expected)).Take((int)(window.Stop - window.Start)).Sum(seconds) * 1e9d / window.Operations);
}

internal sealed class CommandBuffers : IDisposable {
    private static readonly TimeSpan s_drainTimeout = TimeSpan.FromSeconds(30);
    private readonly Lock _gate = new();
    private readonly TimeProvider _clock;
    private readonly MeterListener _listener;
    private readonly ThreadLocal<double> _gpuSeconds = new();

    private long _expected;
    private long _completed;
    private long _failures;
    private Seq<Completion> _completions = [];
    private (long Target, TaskCompletionSource Reached)? _waiter;

    internal CommandBuffers(TimeProvider clock) {
        _clock = clock;
        _listener = new MeterListener {
            InstrumentPublished = (instrument, listener) => {
                string meter = instrument.Meter.Name;
                Delegate? record = instrument switch {
                    Histogram<double> when instrument.Name.Equals($"{meter}.gpu.duration", StringComparison.OrdinalIgnoreCase) =>
                        (Action<double>)(seconds => _gpuSeconds.Value = seconds),
                    Histogram<double> when instrument.Name.Equals($"{meter}.schedule.duration", StringComparison.OrdinalIgnoreCase) =>
                        (Action<double>)(seconds => {
                            lock (_gate) {
                                (_completions, _completed) = (_completions.Add(new Completion(_gpuSeconds.Value, seconds)), _completed + 1L);
                                _waiter = _waiter is { } pending && _completed >= pending.Target && pending.Reached.TrySetResult() ? null : _waiter;
                            }
                        }),
                    Counter<long> when instrument.Name.Equals($"{meter}.gpu.failures", StringComparison.OrdinalIgnoreCase) =>
                        (Action<long>)(count => Interlocked.Add(ref _failures, count)),
                    _ => null,
                };
                _ = Optional(record).Iter(callback => listener.EnableMeasurementEvents(instrument, callback));
            },
        };
        _listener.SetMeasurementEventCallback<double>(static (_, value, _, state) => (state as Action<double>)?.Invoke(value));
        _listener.SetMeasurementEventCallback<long>(static (_, value, _, state) => (state as Action<long>)?.Invoke(value));
        _listener.Start();
    }

    internal long Expected => Interlocked.Read(ref _expected);

    internal void Expect(int count) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(count);
        _ = Interlocked.Add(ref _expected, count);
    }

    internal async ValueTask<(long Expected, long Failures, Seq<Completion> Completions)> DrainedAsync(CancellationToken cancellationToken) {
        long target = Expected;
        TaskCompletionSource reached = new(TaskCreationOptions.RunContinuationsAsynchronously);
        lock (_gate) {
            _waiter = _completed < target ? (target, reached) : null;
            _ = _waiter is null && reached.TrySetResult();
        }

        try {
            await reached.Task.WaitAsync(s_drainTimeout, _clock, cancellationToken).ConfigureAwait(false);
        } catch (TimeoutException error) {
            long completed;
            lock (_gate)
                completed = _completed;

            throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture, $"Metal completions stopped at {completed} of {target} expected command buffers."), error);
        } finally {
            lock (_gate)
                _waiter = _waiter is { Reached: var pending } && pending == reached ? null : _waiter;
        }

        lock (_gate) {
            (Seq<Completion> taken, _completions, _completed) = (_completions, Seq<Completion>(), target);
            return (target, Interlocked.Read(ref _failures), taken);
        }
    }

    public void Dispose() {
        _listener.Dispose();
        _gpuSeconds.Dispose();
    }
}
