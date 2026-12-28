using System.Collections.Generic;
using CoreFoundation;
using Foundation;
using Metal;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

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

internal sealed class PacedQueue(IMTLCommandQueue queue) {
    private static readonly DispatchQueue s_rests = DispatchQueue.GetGlobalQueue(DispatchQualityOfService.UserInitiated);

    private readonly Lock _commits = new();
    private Task _ready = Task.CompletedTask;

    internal WorkTimings Timings { get; } = new();

    // --- [SUBMISSION]

    internal Unit Commit(IMTLCommandBuffer command, HashMap<WorkKey, double> work, double added, GpuPace pace, Action commit) {
        lock (_commits) {
            Option<TaskCompletionSource> rest = pace.Share switch {
                < 1d => Some(new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously)),
                _ => None,
            };
            command.AddCompletedHandler(done => {
                double seconds = done.GpuEndTime - done.GpuStartTime;
                NodaTime.Duration ran = (done.Status, seconds) switch {
                    (MTLCommandBufferStatus.Completed, > 0d and < double.PositiveInfinity) => NodaTime.Duration.FromSeconds(seconds),
                    _ => NodaTime.Duration.Zero,
                };
                _ = Timings.Measured(work, added, ran, pace);
                _ = rest.Iter(signal => s_rests.DispatchAfter(new DispatchTime(DispatchTime.Now, pace.Rest(ran).ToTimeSpan()), signal.SetResult));
            });
            _ = _ready.IsCompleted switch { true => unit, false => Wait(_ready) };
            commit();
            _ready = rest.Map(static signal => signal.Task).IfNone(Task.CompletedTask);
            return unit;
        }
    }

    private Unit Wait(Task ready) {
        using NSAutoreleasePool pool = new();
        IMTLCommandBuffer gate = queue.CommandBuffer() ?? throw new InvalidOperationException(queue.Device.Name);
        gate.Enqueue();
        ready.ConfigureAwait(false).GetAwaiter().UnsafeOnCompleted(() => {
            using NSAutoreleasePool completion = new();
            using (gate)
                gate.Commit();
        });
        return unit;
    }
}
