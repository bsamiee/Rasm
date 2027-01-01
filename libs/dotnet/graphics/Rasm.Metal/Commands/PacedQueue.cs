using System.Collections.Generic;
using System.Threading.Channels;
using CoreFoundation;
using Metal;
using Rasm.Imaging;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct WorkKey(Either<string, Type> Function, UInt128 Settings = default);

internal sealed class PacedQueue {
    private const double UnmeasuredSeconds = 1e-8;
    private const double UnprovenMargin = 4d;
    private const int RecentSettings = 32;

    private static readonly DispatchQueue s_rests = DispatchQueue.GetGlobalQueue(DispatchQualityOfService.UserInitiated);

    private readonly Channel<Unit> _turn = Channel.CreateBounded<Unit>(1);
    private readonly Lock _gate = new();
    private readonly Dictionary<Either<string, Type>, Seq<(UInt128 Settings, double Seconds)>> _functions = [];

    internal PacedQueue() => _ = _turn.Writer.TryWrite(unit);

    // --- [TIMINGS]

    internal double Predicted(WorkKey work, double threads) {
        lock (_gate)
            return threads * PerThread(work).Seconds;
    }

    private Unit Measured(HashMap<WorkKey, double> ran, double added, double seconds, WorkPace pace) {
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

    // --- [SUBMISSION]

    internal Unit Commit(IMTLCommandBuffer command, HashMap<WorkKey, double> work, double added, WorkPace pace, Action commit, CancellationToken cancellation) {
        bool rests = pace.Share < 1d;
        ignore(rests ? IO.liftVAsync(() => _turn.Reader.ReadAsync(cancellation)).Run() : unit);
        try {
            command.AddCompletedHandler(done => ignore(Try.lift(() => Completed(done)).Run().IfFail(_ => fun(Rested)())));
            commit();
            return unit;
        } catch {
            Rested();
            throw;
        }

        void Completed(IMTLCommandBuffer done) {
            double seconds = done.Status is MTLCommandBufferStatus.Completed && done.GpuEndTime - done.GpuStartTime is > 0d and < double.PositiveInfinity and var ran ? ran : 0d;
            ignore(Measured(work, added, seconds, pace));
            if (rests)
                s_rests.DispatchAfter(new DispatchTime(DispatchTime.Now, TimeSpan.FromSeconds(seconds * (1d / pace.Share - 1d))), Rested);
        }

        void Rested() => _ = rests && _turn.Writer.TryWrite(unit);
    }
}
