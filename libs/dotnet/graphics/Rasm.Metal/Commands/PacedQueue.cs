using System.Collections.Generic;
using System.Threading.Channels;
using CoreFoundation;
using Metal;
using Rasm.Imaging;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct WorkKey(Either<string, Type> Function, UInt128 Settings = default);

internal sealed class WorkTimings {
    private const double UnmeasuredSeconds = 1e-8;
    private const double UnprovenMargin = 4d;
    private const int RecentSettings = 32;

    private readonly Lock _gate = new();
    private readonly Dictionary<Either<string, Type>, Seq<(UInt128 Settings, double Seconds)>> _functions = [];

    internal double Predicted(WorkKey work, double threads) {
        lock (_gate)
            return threads * PerThread(work).Seconds;
    }

    internal Unit Measured(HashMap<WorkKey, double> ran, double added, NodaTime.Duration taken, WorkPace pace) {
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

    internal Unit Commit(IMTLCommandBuffer command, HashMap<WorkKey, double> work, double added, WorkPace pace, Action commit, CancellationToken cancellation) {
        bool rests = pace.Share < 1d;
        using EnvIO waiting = EnvIO.New(token: cancellation);
        ignore(rests ? IO.liftVAsync(turn => _turn.Reader.ReadAsync(turn.Token)).Run(waiting) : unit);
        try {
            command.AddCompletedHandler(done => {
                double seconds = done.GpuEndTime - done.GpuStartTime;
                NodaTime.Duration ran = (done.Status, seconds) switch {
                    (MTLCommandBufferStatus.Completed, > 0d and < double.PositiveInfinity) => NodaTime.Duration.FromSeconds(seconds),
                    _ => NodaTime.Duration.Zero,
                };
                _ = Timings.Measured(work, added, ran, pace);
                ignore(rests ? fun(() => s_rests.DispatchAfter(new DispatchTime(DispatchTime.Now, (ran * (1d / pace.Share - 1d)).ToTimeSpan()), Rested))() : unit);
            });
            commit();
            return unit;
        } catch {
            ignore(rests ? fun(Rested)() : unit);
            throw;
        }
    }

    private void Rested() => _ = _turn.Writer.TryWrite(unit);
}
