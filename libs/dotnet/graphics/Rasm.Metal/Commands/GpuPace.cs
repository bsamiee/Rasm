using System.Collections.Generic;
using System.ComponentModel;
using System.Threading.Channels;
using CoreFoundation;
using Metal;
using Rasm.Imaging;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("How work takes turns on the GPU. It is cut into commands, and what takes a share under 1 rests after each and lets frames go first")]
public sealed record GpuPace {
    [Description("For renders and exports, which leave the display its share")]
    public static GpuPace Shared { get; } = new(PaceTypes.scheduling_pace_shared);

    [Description("For a frame somebody waits to see")]
    public static GpuPace Frame { get; } = new(PaceTypes.scheduling_pace_frame);

    private static readonly GpuPace s_least = new(PaceTypes.scheduling_pace_least);
    private static readonly GpuPace s_most = new(PaceTypes.scheduling_pace_most);

    [Description("Longest a command should hold the GPU")]
    public NodaTime.Duration Slice { get; }

    public double Share { get; }

    [Description("Longest one step may take that cannot be cut")]
    public NodaTime.Duration Timeout { get; }

    internal bool Rests => Share < 1d;

    public scheduling_pace Parameters => new() { command = (float)Slice.TotalSeconds, share = (float)Share, timeout = (float)Timeout.TotalSeconds };

    private GpuPace(scheduling_pace pace) : this(
        NodaTime.Duration.FromSeconds((double)(decimal)pace.command), (double)(decimal)pace.share, NodaTime.Duration.FromSeconds((double)(decimal)pace.timeout)) { }

    private GpuPace(NodaTime.Duration slice, double share, NodaTime.Duration timeout) => (Slice, Share, Timeout) = (slice, share, timeout);

    public static Fin<GpuPace> Validated(NodaTime.Duration slice, double share, Option<NodaTime.Duration> timeout = default) {
        NodaTime.Duration wait = timeout.IfNone(Shared.Timeout);
        return Fault.Unless(slice > s_least.Slice && slice <= s_most.Slice && share >= s_least.Share && share <= s_most.Share && wait >= s_least.Timeout && wait <= s_most.Timeout,
            ImagingReason.Range, (slice, share, wait)).Map(_ => new GpuPace(slice, share, wait));
    }

    internal NodaTime.Duration Rest(NodaTime.Duration ran) => ran * (1d / Share - 1d);
}

internal readonly record struct WorkKey(string Function, UInt128 Settings = default);

internal sealed class WorkTimings {
    private const double UnmeasuredSeconds = 1e-8;
    private const double UnprovenMargin = 4d;
    private const int RecentSettings = 32;

    private readonly Lock _gate = new();
    private readonly Dictionary<string, Seq<(UInt128 Settings, double Seconds)>> _functions = new(StringComparer.Ordinal);

    internal double Predicted(WorkKey work, double threads) {
        lock (_gate)
            return threads * PerThread(work).Seconds;
    }

    internal Unit Measured(HashMap<WorkKey, double> ran, double added, NodaTime.Duration taken, GpuPace pace) {
        double seconds = taken.TotalSeconds;
        lock (_gate) {
            HashMap<WorkKey, (double Threads, double Seconds, bool Proven)> expected = ran.Map((work, threads) => {
                (double each, bool proven) = PerThread(work);
                return (Threads: threads, Seconds: threads * each, Proven: proven);
            });
            double total = expected.Fold(added, static (sum, held) => sum + held.Seconds);
            return total > 0d && seconds > 0d
                ? expected.Iter((work, held) => {
                    double evidence = double.Min(1d, seconds / pace.Slice.TotalSeconds) * held.Seconds / total;
                    double corrected = held.Seconds * double.Pow(seconds / total, held.Proven || seconds > total ? evidence : 1d);
                    Seq<(UInt128 Settings, double Seconds)> others = _functions.GetValueOrDefault(work.Function).Filter(row => row.Settings != work.Settings).Take(RecentSettings - 1);
                    _functions[work.Function] = (work.Settings, Seconds: double.Min(corrected, seconds) / held.Threads).Cons(others).Strict();
                })
                : unit;
        }
    }

    private (double Seconds, bool Proven) PerThread(WorkKey work)
        => _functions.GetValueOrDefault(work.Function) switch {
            [] => (UnmeasuredSeconds, false),
            var recent => recent.Find(row => row.Settings == work.Settings).Map(static row => (row.Seconds, true))
                .IfNone(() => (UnprovenMargin * recent.Fold(0d, static (dearest, row) => double.Max(dearest, row.Seconds)), false)),
        };
}

internal sealed class PacedQueue {
    private static readonly DispatchQueue s_rests = DispatchQueue.GetGlobalQueue(DispatchQualityOfService.UserInitiated);

    private readonly Channel<Unit> _turn = Channel.CreateBounded<Unit>(1);

    internal WorkTimings Timings { get; } = new();

    internal PacedQueue() => _ = _turn.Writer.TryWrite(unit);

    // --- [SUBMISSION]

    internal Unit Commit(IMTLCommandBuffer command, HashMap<WorkKey, double> work, double added, GpuPace pace, Action commit, CancellationToken cancellation) {
        using EnvIO waiting = EnvIO.New(token: cancellation);
        ignore(pace.Rests ? IO.liftVAsync(turn => _turn.Reader.ReadAsync(turn.Token)).Run(waiting) : unit);
        try {
            command.AddCompletedHandler(done => {
                double seconds = done.GpuEndTime - done.GpuStartTime;
                NodaTime.Duration ran = (done.Status, seconds) switch {
                    (MTLCommandBufferStatus.Completed, > 0d and < double.PositiveInfinity) => NodaTime.Duration.FromSeconds(seconds),
                    _ => NodaTime.Duration.Zero,
                };
                _ = Timings.Measured(work, added, ran, pace);
                ignore(pace.Rests ? fun(() => s_rests.DispatchAfter(new DispatchTime(DispatchTime.Now, pace.Rest(ran).ToTimeSpan()), Rested))() : unit);
            });
            commit();
            return unit;
        } catch {
            ignore(pace.Rests ? fun(Rested)() : unit);
            throw;
        }
    }

    private void Rested() => _ = _turn.Writer.TryWrite(unit);
}
