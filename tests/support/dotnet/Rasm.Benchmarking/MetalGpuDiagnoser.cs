using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics.Metrics;
using System.Globalization;
using System.Threading.Channels;
using BenchmarkDotNet.Diagnosers;
using BenchmarkDotNet.Running;

namespace Rasm.Benchmarking;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct Completion(double GpuSeconds, double ScheduleSeconds);

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MetalGpuCollector : CaseDiagnoser, IDisposable {
    private static readonly Atom<Option<MetalGpuCollector>> s_active = Atom(Option<MetalGpuCollector>.None);

    internal MetalGpuCollector() : base(nameof(MetalGpuDiagnoser)) {
        Buffers = new CommandBuffers();
        try {
            _ = s_active.Swap(held => held.IsNone ? Some(this) : throw new InvalidOperationException("A Metal benchmark session is already collecting GPU measurements."));
        } catch {
            Buffers.Dispose();
            throw;
        }
    }

    internal CommandBuffers Buffers { get; }

    internal static CommandBuffers Active
        => s_active.Value.Map(static collector => collector.Buffers)
            .IfNone(static () => throw new InvalidOperationException("No Metal benchmark session is collecting GPU measurements."));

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
public sealed class MetalGpuHandler : IterationHandler {
    private readonly CommandBuffers _buffers = MetalGpuCollector.Active;
    private (long Expected, long Failures) _base;

    private protected override IIterationRecorder Open(string? serializedConfig)
        => new IterationRecorder<long>(() => _buffers.Expected, ClosedAsync, OpenedAsync);

    private async ValueTask OpenedAsync(CancellationToken cancellationToken) {
        (long expected, long failures, _) = await _buffers.DrainedAsync(cancellationToken).ConfigureAwait(false);
        _base = (expected, failures);
    }

    private async ValueTask<CaseReading> ClosedAsync(Seq<(long Start, long Stop, long Operations)> windows, CancellationToken cancellationToken) {
        (long expected, long failures, Seq<Completion> completions) = await _buffers.DrainedAsync(cancellationToken).ConfigureAwait(false);
        DigestValidator.RequireEqual("Completed command buffers during the actual stage", expected - _base.Expected, completions.Count);
        return (failures - _base.Failures, windows.Count(static window => window.Stop <= window.Start)) switch {
            ( > 0L and var failed, _) => throw new InvalidDataException(
                string.Create(CultureInfo.InvariantCulture, $"{failed} Metal command buffers failed during the actual stage.")),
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
    private readonly MeterListener _listener;
    private readonly ThreadLocal<Option<double>> _gpuSeconds = new(static () => None);
    private readonly Channel<Fin<Completion>> _completions = Channel.CreateUnbounded<Fin<Completion>>(new UnboundedChannelOptions { SingleReader = true });

    private long _expected;
    private long _taken;
    private long _failures;

    internal CommandBuffers() {
        _listener = new MeterListener {
            InstrumentPublished = (instrument, listener) => {
                Delegate? record = instrument switch {
                    Histogram<double> when instrument.Name.EndsWith(".gpu.duration", StringComparison.OrdinalIgnoreCase) =>
                        (Action<double>)(seconds => _gpuSeconds.Value = seconds),
                    Histogram<double> when instrument.Name.EndsWith(".schedule.duration", StringComparison.OrdinalIgnoreCase) =>
                        RecordSchedule,
                    Counter<long> when instrument.Name.EndsWith(".gpu.failures", StringComparison.OrdinalIgnoreCase) =>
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
        Fin<Completion>[] taken = await PendingAsync().ToArrayAsync(cancellationToken).ConfigureAwait(false);
        return (target, Interlocked.Read(ref _failures), toSeq(taken).Traverse(identity).As().ThrowIfFail());

        async IAsyncEnumerable<Fin<Completion>> PendingAsync() {
            while (_taken < target || _completions.Reader.TryPeek(out _)) {
                Fin<Completion> completion = await _completions.Reader.ReadAsync(cancellationToken).ConfigureAwait(false);
                _taken++;
                yield return completion;
            }
        }
    }

    public void Dispose() {
        _listener.Dispose();
        _ = _completions.Writer.TryComplete();
        _gpuSeconds.Dispose();
    }

    private void RecordSchedule(double seconds) {
        Option<double> gpu = _gpuSeconds.Value;
        _gpuSeconds.Value = None;
        Fin<Completion> completion = gpu.Map(gpuSeconds => new Completion(gpuSeconds, seconds))
            .ToFin(Error.New("Metal schedule duration arrived without a preceding GPU duration on the same thread."));
        _ = _completions.Writer.TryWrite(completion);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MetalGpuDiagnoser {
    public static void ExpectCommandBuffers(int count = 1) => MetalGpuCollector.Expect(count);
}
