using System.Diagnostics.Metrics;
using System.Diagnostics.Tracing;
using System.Globalization;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Running;

namespace Rasm.Benchmarking;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct Completion(double GpuSeconds, double ScheduleSeconds);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class MetalGpuDiagnoser : CaseDiagnoser, IDisposable {
    private static readonly Atom<Option<MetalGpuDiagnoser>> s_active = Atom(Option<MetalGpuDiagnoser>.None);
    private readonly Lazy<CommandBuffers> _buffers;

    public MetalGpuDiagnoser(TimeProvider clock) : base(nameof(MetalGpuDiagnoser)) {
        _buffers = new Lazy<CommandBuffers>(() => new CommandBuffers(clock));
        _ = s_active.Swap(held => held.IsNone ? Some(this) : throw new InvalidOperationException("A Metal benchmark session is already collecting GPU measurements."));
        try {
            _ = Buffers;
        } catch {
            Dispose();
            throw;
        }
    }

    internal static MetalGpuDiagnoser Active => s_active.Value.IfNone(static () => throw new InvalidOperationException("No Metal benchmark session is collecting GPU measurements."));

    internal CommandBuffers Buffers => _buffers.Value;

    public static void ExpectCommandBuffers(int count = 1) => Active.Buffers.Expect(count);

    public override InProcessDiagnoserHandlerData GetHandlerData(BenchmarkCase benchmarkCase) => new(typeof(MetalGpuHandler), serializedConfig: null);

    public void Dispose() {
        try {
            _ = (_buffers.IsValueCreated ? Some(Buffers) : None).Iter(static buffers => buffers.Dispose());
        } finally {
            _ = s_active.Swap(held => held.Filter(active => !ReferenceEquals(active, this)));
        }
    }
}

public sealed class MetalGpuHandler : IterationHandler<long> {
    private readonly CommandBuffers _buffers = MetalGpuDiagnoser.Active.Buffers;
    private (long Expected, long Failures) _base;

    protected override Fin<long> Mark(EventOpcode edge) => _buffers.Expected;

    private protected override async ValueTask OpenedAsync(CancellationToken cancellationToken) {
        await _buffers.DrainedAsync(exact: false, cancellationToken).ConfigureAwait(false);
        _base = _buffers.Rebased();
    }

    private protected override async ValueTask<CaseReading> ClosedAsync(Seq<(long Start, long Stop, long Operations)> windows, CancellationToken cancellationToken) {
        await _buffers.DrainedAsync(exact: true, cancellationToken).ConfigureAwait(false);
        Seq<Completion> completions = _buffers.Taken();
        return (_buffers.Failures - _base.Failures, windows.Count(static window => window.Stop <= window.Start)) switch {
            ( > 0L and var failures, _) => throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture, $"{failures} Metal command buffers failed during the actual stage.")),
            (_, var idle) when idle == windows.Count => new CaseReading(),
            (_, > 0) => throw new InvalidDataException("An actual iteration committed no command buffer it reported through ExpectCommandBuffers, while others did."),
            _ => new CaseReading()
                .Sampled("gpu_ns", Windowed(windows, completions, static completion => completion.GpuSeconds))
                .Sampled("schedule_ns", Windowed(windows, completions, static completion => completion.ScheduleSeconds)),
        };
    }

    private Seq<double> Windowed(Seq<(long Start, long Stop, long Operations)> windows, Seq<Completion> completions, Func<Completion, double> seconds) =>
        windows.Map(window => completions.Skip((int)(window.Start - _base.Expected)).Take((int)(window.Stop - window.Start)).Sum(seconds) * 1e9d / window.Operations);
}

internal sealed class CommandBuffers : IDisposable {

    // --- [CONSTANTS]

    private const string MeterName = "Rasm.Metal";
    private const string GpuDuration = "rasm.metal.gpu.duration";
    private const string ScheduleDuration = "rasm.metal.schedule.duration";
    private const string GpuFailures = "rasm.metal.gpu.failures";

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

    // --- [LEDGER]

    internal long Expected => Interlocked.Read(ref _expected);

    internal long Failures => Interlocked.Read(ref _failures);

    internal void Expect(int count) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(count);
        _ = Interlocked.Add(ref _expected, count);
    }

    internal async ValueTask DrainedAsync(bool exact, CancellationToken cancellationToken) {
        long target = Expected;
        TaskCompletionSource reached = new(TaskCreationOptions.RunContinuationsAsynchronously);
        lock (_gate) {
            _waiter = _completed < target ? (target, reached) : null;
            _ = _waiter is null && reached.TrySetResult();
        }
        try {
            await reached.Task.WaitAsync(s_drainTimeout, _clock, cancellationToken).ConfigureAwait(false);
        } catch (TimeoutException error) {
            throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture, $"Metal completions stopped at {Completed} of {target} expected command buffers."), error);
        } finally {
            lock (_gate)
                _waiter = _waiter is { Reached: var pending } && pending == reached ? null : _waiter;
        }
        _ = (exact, Completed) switch {
            (true, var completed) when completed != target => throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture,
                $"Metal completed {completed} command buffers where benchmarks expected {target}; a measured path commits without ExpectCommandBuffers.")),
            _ => unit,
        };
    }

    internal (long Expected, long Failures) Rebased() {
        lock (_gate) {
            (_completions, _completed) = ([], Expected);
            return (_completed, Failures);
        }
    }

    internal Seq<Completion> Taken() {
        lock (_gate) {
            (Seq<Completion> taken, _completions) = (_completions, []);
            return taken;
        }
    }

    private long Completed {
        get {
            lock (_gate)
                return _completed;
        }
    }

    // --- [MEASUREMENTS]

    internal CommandBuffers(TimeProvider clock) {
        _clock = clock;
        _listener = new MeterListener {
            InstrumentPublished = static (instrument, listener) => _ = instrument.Meter.Name is MeterName ? Enabled(listener, instrument) : unit,
        };
        _listener.SetMeasurementEventCallback<double>((instrument, value, _, _) => Measured(instrument.Name, value));
        _listener.SetMeasurementEventCallback<long>((instrument, value, _, _) => _ = instrument.Name is GpuFailures ? Interlocked.Add(ref _failures, value) : 0L);
        _listener.Start();
    }

    public void Dispose() {
        _listener.Dispose();
        _gpuSeconds.Dispose();
    }

    private static Unit Enabled(MeterListener listener, Instrument instrument) {
        listener.EnableMeasurementEvents(instrument);
        return unit;
    }

    private void Measured(string instrument, double seconds) =>
        _ = instrument switch {
            GpuDuration => Held(seconds),
            ScheduleDuration => Recorded(new Completion(_gpuSeconds.Value, seconds)),
            _ => unit,
        };

    private Unit Held(double seconds) {
        _gpuSeconds.Value = seconds;
        return unit;
    }

    private Unit Recorded(Completion completion) {
        lock (_gate) {
            (_completions, _completed) = (_completions.Add(completion), _completed + 1L);
            _waiter = _waiter is { } pending && _completed >= pending.Target && pending.Reached.TrySetResult() ? null : _waiter;
        }
        return unit;
    }
}
