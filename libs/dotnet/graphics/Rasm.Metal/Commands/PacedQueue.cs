using System.Collections.Generic;
using System.Threading.Channels;
using CoreAnimation;
using CoreFoundation;
using Foundation;
using Metal;
using ObjCRuntime;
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
    private readonly Func<double> _hostTime;

    internal PacedQueue(Func<double>? hostTime = null) {
        _hostTime = hostTime ?? CAAnimation.CurrentMediaTime;
        _ = _turn.Writer.TryWrite(unit);
    }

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

    internal static double Seconds(double start, double end)
        => start > 0d && end > start && double.IsFinite(end) ? end - start : 0d;

    internal async ValueTask<Unit> CommitAsync(IMTLCommandBuffer command, HashMap<WorkKey, double> work, double added, WorkPace pace, Action commit, CancellationToken cancellation) {
        bool rests = pace.Share < 1d;
        if (rests)
            _ = await _turn.Reader.ReadAsync(cancellation).ConfigureAwait(false);
        try {
            using NSAutoreleasePool pool = new();
            cancellation.ThrowIfCancellationRequested();
            double committed = _hostTime();
            command.AddCompletedHandler(done => ignore(Try.lift(() => Completed(done, committed)).Run().IfFail(_ => fun(Rested)())));
            commit();
            return unit;
        } catch {
            Rested();
            throw;
        }

        void Completed(IMTLCommandBuffer done, double committed) {
            using BaseWrapper? wrapper = done as BaseWrapper;
            double elapsed = double.Max(0d, _hostTime() - committed);
            double measured = done.Status is MTLCommandBufferStatus.Completed ? Seconds(done.GpuStartTime, done.GpuEndTime) : 0d;
            double seconds = measured <= elapsed ? measured : 0d;
            ignore(Measured(work, added, seconds, pace));
            double counted = double.Min(seconds > 0d ? seconds : elapsed, WorkPace.Maximum.Slice.TotalSeconds);
            if (rests)
                s_rests.DispatchAfter(new DispatchTime(DispatchTime.Now, TimeSpan.FromSeconds(counted * (1d / pace.Share - 1d))), Rested);
        }

        void Rested() => _ = rests && _turn.Writer.TryWrite(unit);
    }
}
