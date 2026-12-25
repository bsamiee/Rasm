using System.Collections.Concurrent;
using System.Collections.Generic;
using CoreFoundation;
using Foundation;
using Metal;
using Rasm.Imaging;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GpuPace {
    public static GpuPace Default { get; } = new(NodaTime.Duration.FromSeconds(1d / 120d), 0.5d);

    public static GpuPace Unrested { get; } = new(Default.Slice, 1d);

    public static NodaTime.Duration Longest { get; } = NodaTime.Duration.FromMilliseconds(100);

    public NodaTime.Duration Slice { get; }

    public double Share { get; }

    private GpuPace(NodaTime.Duration slice, double share) => (Slice, Share) = (slice, share);

    public static Fin<GpuPace> Validated(NodaTime.Duration slice, double share)
        => Fault.Unless(slice > NodaTime.Duration.Zero && slice <= Longest && share is > 0d and <= 1d, ImagingReason.Range, (slice, share)).Map(_ => new GpuPace(slice, share));

    internal NodaTime.Duration Rest(NodaTime.Duration ran) => ran * (1d / Share - 1d);
}

internal sealed class PacedQueue(IMTLCommandQueue queue) : IDisposable {
    private const double UnmeasuredSecondsPerUnit = 1e-9;

    private static readonly DispatchQueue s_rests = DispatchQueue.GetGlobalQueue(DispatchQualityOfService.UserInitiated);

    private readonly Lock _commits = new();
    private readonly Lock _releases = new();
    private readonly Queue<(ulong Turn, IMTLCommandBuffer Gate)> _gates = [];
    private readonly ConcurrentDictionary<string, double> _secondsPerUnit = new(StringComparer.Ordinal);
    private ulong _issued;
    private ulong _finished;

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

    // --- [TURNS]

    internal Unit Commit(IMTLCommandBuffer command, HashMap<string, double> predicted, GpuPace pace, Action commit) {
        lock (_commits) {
            ulong turn = ++_issued;
            try {
                ignore(pace.Share < 1d && Volatile.Read(ref _finished) < turn - 1 ? Held(turn - 1) : unit);
                command.AddCompletedHandler(done => {
                    NodaTime.Duration ran = NodaTime.Duration.FromSeconds(double.Max(done.GpuEndTime - done.GpuStartTime, 0d));
                    ignore(Measured(predicted, ran, pace));
                    s_rests.DispatchAfter(new DispatchTime(DispatchTime.Now, pace.Rest(ran).ToTimeSpan()), () => ignore(Finished(turn)));
                });
                commit();
                return unit;
            } catch {
                ignore(Finished(turn));
                throw;
            }
        }
    }

    private Unit Held(ulong turn) {
        using NSAutoreleasePool pool = new();
        return Optional(queue.CommandBuffer()).Iter(gate => {
            gate.Enqueue();
            lock (_releases)
                _gates.Enqueue((turn, gate));
            _ = Finished(turn: 0);
        });
    }

    private Unit Finished(ulong turn) {
        lock (_releases) {
            _finished = ulong.Max(_finished, turn);
            while (_gates.TryPeek(out (ulong Turn, IMTLCommandBuffer Gate) held) && held.Turn <= _finished)
                using (_gates.Dequeue().Gate)
                    held.Gate.Commit();
        }

        return unit;
    }

    // --- [CLEANUP]

    public void Dispose() => _ = Finished(ulong.MaxValue);
}
