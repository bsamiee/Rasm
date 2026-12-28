using System.ComponentModel;
using System.Diagnostics.Metrics;
using System.Globalization;
using System.Threading.Channels;

namespace Rasm.Benchmarking;

// --- [TYPES] ---------------------------------------------------------------------------

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class MetalGpuHandler : IterationHandler<long> {
    private (long Expected, long Failures) _start;

    private protected override async ValueTask OpenAsync(CancellationToken cancellationToken) {
        _ = await MetalGpuDiagnoser.Meter.CompletedAsync(cancellationToken).ConfigureAwait(false);
        _start = (MetalGpuDiagnoser.Meter.Expected, MetalGpuDiagnoser.Meter.Failures);
    }

    private protected override long Mark() => MetalGpuDiagnoser.Meter.Expected;

    private protected override async ValueTask<CaseReading> ReadAsync(ImmutableArray<(long Start, long Stop, long Operations)> iterations, CancellationToken cancellationToken) {
        (ImmutableArray<double> gpu, ImmutableArray<double> schedule) = await MetalGpuDiagnoser.Meter.CompletedAsync(cancellationToken).ConfigureAwait(false);
        return (gpu.Length, MetalGpuDiagnoser.Meter.Failures - _start.Failures) switch {
            (_, > 0L and var failed) => throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture, $"{failed} Metal command buffers failed during the measured iterations.")),
            (0, _) => new CaseReading(),
            _ => new CaseReading {
                Series = ImmutableSortedDictionary<string, ImmutableArray<double>>.Empty
                    .Add("gpu_ns", Spent(gpu))
                    .Add("schedule_ns", Spent(schedule)),
            },
        };

        ImmutableArray<double> Spent(ImmutableArray<double> seconds)
            => [.. iterations.Select(iteration => seconds.Slice((int)(iteration.Start - _start.Expected), (int)(iteration.Stop - iteration.Start)).Sum() * 1e9d / iteration.Operations)];
    }
}

internal sealed class MetalGpuMeter(TimeProvider clock) {
    private const string GpuDuration = "metal.gpu.duration";
    private const string ScheduleDuration = "metal.schedule.duration";

    private readonly Channel<double> _gpu = Channel.CreateUnbounded<double>();
    private readonly Channel<double> _schedule = Channel.CreateUnbounded<double>();
    private long _expected;
    private long _failures;
    private long _taken;

    internal long Expected => Interlocked.Read(ref _expected);

    internal long Failures => Interlocked.Read(ref _failures);

    internal void Expect(int count) => _ = Interlocked.Add(ref _expected, count);

    internal MeterListener Listen() {
        MeterListener listener = new() {
            InstrumentPublished = static (instrument, owner) => {
                if (instrument.Name is GpuDuration or ScheduleDuration or "metal.gpu.failures")
                    owner.EnableMeasurementEvents(instrument);
            },
        };
        listener.SetMeasurementEventCallback<long>((_, count, _, _) => Interlocked.Add(ref _failures, count));
        listener.SetMeasurementEventCallback<double>((instrument, seconds, _, _) => (instrument.Name is ScheduleDuration ? _schedule : _gpu).Writer.TryWrite(seconds));
        listener.Start();
        return listener;
    }

    internal async ValueTask<(ImmutableArray<double> Gpu, ImmutableArray<double> Schedule)> CompletedAsync(CancellationToken cancellationToken) {
        long expected = Expected;
        int count = (int)(expected - _taken);
        double[][] seconds = await Task.WhenAll(TakenAsync(_gpu), TakenAsync(_schedule)).WaitAsync(TimeSpan.FromSeconds(8), clock, cancellationToken).ConfigureAwait(false);
        _taken = expected;
        return _schedule.Reader.Count is 0
            ? ([.. seconds[0]], [.. seconds[1]])
            : throw new InvalidDataException($"More Metal command buffers completed than the benchmark stated through {nameof(MetalGpuDiagnoser.ExpectCommandBuffers)}.");

        Task<double[]> TakenAsync(Channel<double> completed) => completed.Reader.ReadAllAsync(cancellationToken).Take(count).ToArrayAsync(cancellationToken).AsTask();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MetalGpuDiagnoser {
    private static readonly Atom<Seq<MetalGpuMeter>> s_meters = Atom(Seq<MetalGpuMeter>());

    internal static MetalGpuMeter Meter => s_meters.Value.Last.IfNone(static () => throw new InvalidOperationException("No Metal benchmark is running."));

    internal static TResult Measured<TResult>(TimeProvider clock, Func<TResult> run) {
        MetalGpuMeter meter = new(clock);
        using MeterListener listener = meter.Listen();
        _ = s_meters.Swap(active => active.Add(meter));
        try {
            return run();
        } finally {
            _ = s_meters.Swap(active => active.Filter(held => held != meter).Strict());
        }
    }

    public static void ExpectCommandBuffers(int count = 1) => Meter.Expect(count);
}
