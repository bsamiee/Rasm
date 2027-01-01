using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using System.Diagnostics.Metrics;
using System.Globalization;
using System.Threading.Channels;
using BenchmarkDotNet.Attributes;
using BenchmarkDotNet.Configs;

namespace Rasm.Benchmarking;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract class MetalBenchmarks<T> where T : class, IDisposable {
    [field: MaybeNull]
    protected T Resource { get => DigestValidator.Required(field, nameof(Resource)); private set; }

    [field: MaybeNull]
    protected EnvIO Scope { get => DigestValidator.Required(field, nameof(Scope)); private set; }

    protected static BenchHost.Metal Host => MetalGpuDiagnoser.Meter.Host;

    protected abstract IO<T> Open { get; }

    [GlobalSetup]
    public void Prepare() {
        Scope = EnvIO.New(token: CancellationToken.None);
        try {
            Resource = use(Open).Run(Scope);
            Begin();
        } catch {
            Scope.Dispose();
            throw;
        }
    }

    [GlobalCleanup]
    public void Finish() {
        using EnvIO released = Scope;
        Verify();
    }

    protected virtual void Begin() => Verify();
    protected abstract void Verify();
}

[EditorBrowsable(EditorBrowsableState.Never)]
public sealed class MetalGpuHandler : IterationHandler<long> {
    private (long Expected, long Failures) _start;

    private protected override async ValueTask OpenAsync(CancellationToken cancellationToken) {
        MetalGpuDiagnoser meter = MetalGpuDiagnoser.Meter;
        _ = await meter.CompletedAsync(cancellationToken).ConfigureAwait(false);
        _start = (meter.Expected, meter.Failures);
    }

    private protected override long Mark() => MetalGpuDiagnoser.Meter.Expected;

    private protected override async ValueTask<CaseReading> ReadAsync(ImmutableArray<(long Start, long Stop, long Operations)> iterations, CancellationToken cancellationToken) {
        MetalGpuDiagnoser meter = MetalGpuDiagnoser.Meter;
        (ArraySegment<double> gpu, ArraySegment<double> schedule) = await meter.CompletedAsync(cancellationToken).ConfigureAwait(false);
        return (gpu.Count, meter.Failures - _start.Failures) switch {
            (_, > 0L and var failed) => throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture, $"{failed} Metal command buffers failed during the measured iterations.")),
            (0, _) => new CaseReading(),
            _ => new CaseReading {
                Series = ImmutableSortedDictionary<string, ImmutableArray<double>>.Empty
                    .Add("gpu_ns", Spent(gpu))
                    .Add("schedule_ns", Spent(schedule)),
            },
        };

        ImmutableArray<double> Spent(ArraySegment<double> seconds)
            => [.. iterations.Select(iteration => seconds.Slice((int)(iteration.Start - _start.Expected), (int)(iteration.Stop - iteration.Start)).Sum() * 1e9d / iteration.Operations)];
    }
}

public sealed class MetalGpuDiagnoser {
    private const string GpuDuration = "metal.gpu.duration";
    private const string ScheduleDuration = "metal.schedule.duration";

    private static readonly Atom<Seq<MetalGpuDiagnoser>> s_meters = Atom(Seq<MetalGpuDiagnoser>());
    private readonly Channel<double> _gpu = Channel.CreateUnbounded<double>();
    private readonly Channel<double> _schedule = Channel.CreateUnbounded<double>();
    private long _expected;
    private long _failures;
    private long _taken;

    private MetalGpuDiagnoser(BenchHost.Metal host) => Host = host;

    internal static MetalGpuDiagnoser Meter => s_meters.Value.Last.IfNone(static () => throw new InvalidOperationException("No Metal benchmark is running."));
    internal BenchHost.Metal Host { get; }
    internal long Expected => Interlocked.Read(ref _expected);
    internal long Failures => Interlocked.Read(ref _failures);

    public static void ExpectCommandBuffers(int count = 1) => _ = Interlocked.Add(ref Meter._expected, count);

    internal static TResult Measured<TResult>(BenchHost.Metal host, IConfig config, Func<TResult> run) {
        MetalGpuDiagnoser meter = new(host);
        using MeterListener? listener = config.GetDiagnosers().Any(static diagnoser => diagnoser is CaseDiagnoser<MetalGpuHandler>) ? meter.Listen() : null;
        _ = s_meters.Swap(active => active.Add(meter));
        try {
            return run();
        } finally {
            _ = s_meters.Swap(active => active.Filter(held => held != meter).Strict());
        }
    }

    private MeterListener Listen() {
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

    internal async ValueTask<(ArraySegment<double> Gpu, ArraySegment<double> Schedule)> CompletedAsync(CancellationToken cancellationToken) {
        long expected = Expected;
        int count = (int)(expected - _taken);
        using CancellationTokenSource deadline = new(Host.CompletionTimeout, Host.Clock);
        using CancellationTokenSource pending = CancellationTokenSource.CreateLinkedTokenSource(deadline.Token, cancellationToken);
        try {
            double[][] seconds = await Task.WhenAll(TakenAsync(_gpu), TakenAsync(_schedule)).ConfigureAwait(false);
            _taken = expected;
            return _schedule.Reader.Count is 0 && _gpu.Reader.Count is 0
                ? (seconds[0], seconds[1])
                : throw new InvalidDataException($"More Metal command buffers completed than the benchmark stated through {nameof(ExpectCommandBuffers)}.");
        } catch (OperationCanceledException error) when (deadline.IsCancellationRequested && !cancellationToken.IsCancellationRequested) {
            throw new TimeoutException(nameof(CompletedAsync), error);
        }

        Task<double[]> TakenAsync(Channel<double> completed) => completed.Reader.ReadAllAsync(pending.Token).Take(count).ToArrayAsync(pending.Token).AsTask();
    }
}
