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
        _ = await MetalGpuDiagnoser.CompletedAsync(cancellationToken).ConfigureAwait(false);
        _start = (MetalGpuDiagnoser.Expected, MetalGpuDiagnoser.Failures);
    }

    private protected override long Mark() => MetalGpuDiagnoser.Expected;

    private protected override async ValueTask<CaseReading> ReadAsync(ImmutableArray<(long Start, long Stop, long Operations)> iterations, CancellationToken cancellationToken) {
        ImmutableArray<(double Gpu, double Schedule)> buffers = await MetalGpuDiagnoser.CompletedAsync(cancellationToken).ConfigureAwait(false);
        return (buffers.Length, MetalGpuDiagnoser.Failures - _start.Failures) switch {
            (_, > 0L and var failed) => throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture, $"{failed} Metal command buffers failed during the measured iterations.")),
            (0, _) => new CaseReading(),
            _ => new CaseReading {
                Series = ImmutableSortedDictionary<string, ImmutableArray<double>>.Empty
                    .Add("gpu_ns", Spent(static buffer => buffer.Gpu))
                    .Add("schedule_ns", Spent(static buffer => buffer.Schedule)),
            },
        };

        ImmutableArray<double> Spent(Func<(double Gpu, double Schedule), double> seconds)
            => [.. iterations.Select(iteration => buffers.Slice((int)(iteration.Start - _start.Expected), (int)(iteration.Stop - iteration.Start)).Sum(seconds) * 1e9d / iteration.Operations)];
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MetalGpuDiagnoser {
    private const string GpuDuration = "metal.gpu.duration";
    private const string ScheduleDuration = "metal.schedule.duration";

    private static readonly Channel<(double Gpu, double Schedule)> s_completed = Channel.CreateUnbounded<(double Gpu, double Schedule)>();
    private static long s_expected;
    private static long s_failures;
    private static long s_taken;

    [ThreadStatic]
    private static double s_gpuSeconds;

    internal static long Expected => Interlocked.Read(ref s_expected);

    internal static long Failures => Interlocked.Read(ref s_failures);

    public static void ExpectCommandBuffers(int count = 1) => _ = Interlocked.Add(ref s_expected, count);

    internal static MeterListener Listen() {
        MeterListener listener = new() {
            InstrumentPublished = static (instrument, owner) => {
                if (instrument.Name is GpuDuration or ScheduleDuration or "metal.gpu.failures")
                    owner.EnableMeasurementEvents(instrument);
            },
        };
        listener.SetMeasurementEventCallback<long>(static (_, count, _, _) => Interlocked.Add(ref s_failures, count));
        listener.SetMeasurementEventCallback<double>(static (instrument, seconds, _, _) => {
            bool scheduled = instrument.Name is ScheduleDuration;
            _ = scheduled && s_completed.Writer.TryWrite((s_gpuSeconds, seconds));
            s_gpuSeconds = scheduled ? 0d : seconds;
        });
        listener.Start();
        return listener;
    }

    internal static async ValueTask<ImmutableArray<(double Gpu, double Schedule)>> CompletedAsync(CancellationToken cancellationToken) {
        long expected = Expected;
        (double Gpu, double Schedule)[] buffers = await s_completed.Reader.ReadAllAsync(cancellationToken).Take((int)(expected - s_taken)).ToArrayAsync(cancellationToken)
            .AsTask().WaitAsync(TimeSpan.FromSeconds(8), cancellationToken).ConfigureAwait(false);
        s_taken = expected;
        return s_completed.Reader.Count is 0
            ? [.. buffers]
            : throw new InvalidDataException($"More Metal command buffers completed than the benchmark stated through {nameof(ExpectCommandBuffers)}.");
    }
}
