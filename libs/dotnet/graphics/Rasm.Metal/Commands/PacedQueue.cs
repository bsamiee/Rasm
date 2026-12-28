using System.Collections.Concurrent;
using CoreFoundation;
using Foundation;
using Metal;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class PacedQueue(IMTLCommandQueue queue) {
    private const double UnmeasuredSecondsPerUnit = 1e-9;

    private static readonly DispatchQueue s_rests = DispatchQueue.GetGlobalQueue(DispatchQualityOfService.UserInitiated);

    private readonly Lock _commits = new();
    private readonly ConcurrentDictionary<string, double> _secondsPerUnit = new(StringComparer.Ordinal);
    private Task _ready = Task.CompletedTask;

    // --- [COSTS]

    private double SecondsPerUnit(string operation) => _secondsPerUnit.TryGetValue(operation, out double held) ? held : UnmeasuredSecondsPerUnit;

    internal double Predicted(string operation, long workUnits) => workUnits * SecondsPerUnit(operation);

    internal long UnitsPerSlice(string operation, GpuPace pace) => long.CreateSaturating(pace.Slice.TotalSeconds / SecondsPerUnit(operation));

    private Unit Measured(HashMap<string, double> predicted, NodaTime.Duration ran, GpuPace pace) {
        double expected = predicted.Fold(0d, static (sum, seconds) => sum + seconds);
        double evidence = double.Min(1d, ran / pace.Slice);
        return expected > 0d && ran > NodaTime.Duration.Zero
            ? predicted.Iter((operation, seconds) => {
                double correction = double.Pow(ran.TotalSeconds / expected, evidence * seconds / expected);
                _ = _secondsPerUnit.AddOrUpdate(operation, static (_, by) => UnmeasuredSecondsPerUnit * by, static (_, held, by) => held * by, correction);
            })
            : unit;
    }

    // --- [SUBMISSION]

    internal Unit Commit(IMTLCommandBuffer command, HashMap<string, double> predicted, GpuPace pace, Action commit) {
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
                _ = Measured(predicted, ran, pace);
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
