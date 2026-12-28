using System.Collections.Generic;
using System.Numerics;
using System.Runtime.CompilerServices;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Editing.Quantities;
using Rasm.Geometry.Statics;
using Rasm.Masonry;
using Rasm.Masonry.Arches;
using Rasm.Masonry.Stability;
using Rasm.RhinoCommon.Widgets;

namespace Arches.Viewport.Inspection;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ThrustSolutions {
    private sealed record Section(ArchShape Shape, ArchRing Ring, Option<WallLoad> Wall, Complex Gravity, bool UnsupportedWall);

    private sealed class Computations<TKey, T>(SemaphoreSlim workers, Func<TKey, CancellationToken, T> calculate, Action updated)
        where TKey : notnull where T : notnull {
        private sealed class Flight(Func<Flight, Task<T>> run) : IDisposable {
            private readonly CancellationTokenSource _lifetime = new();
            private int _readers;

            internal CancellationToken Token => _lifetime.Token;
            internal Task<T> Result => field ??= Task.Run(() => run(this));
            internal void Join() => _readers++;
            internal bool Leave() => --_readers is 0;
            internal void Cancel() => _lifetime.Cancel();
            public void Dispose() => _lifetime.Dispose();
        }

        private readonly Lock _gate = new();
        private readonly Dictionary<TKey, Flight> _running = [];
        private readonly ICache<TKey, T> _recent = new ConcurrentLruBuilder<TKey, T>().WithCapacity(64).Build();

        internal Option<T> Known(TKey key) => _recent.TryGet(key, out T? result) ? Some(result) : None;

        internal IO<T> Load(TKey key) => IO.liftAsync(env => ReadAsync(key, env.Token));

        internal Widget Draw(TKey key, Func<T, Widget> draw, Func<Widget>? waiting = null)
            => Widget.Deferred(key, Load(key), draw, Known(key), waiting, requiredForPresentation: false);

        private async Task<T> ReadAsync(TKey key, CancellationToken caller) {
            caller.ThrowIfCancellationRequested();
            (Task<T> work, Flight? flight) = Acquire(key);
            try {
                return await work.WaitAsync(caller).ConfigureAwait(false);
            } finally {
                Release(key, flight);
            }
        }

        private (Task<T> Work, Flight? Flight) Acquire(TKey key) {
            lock (_gate) {
                return Known(key).Match(
                    Some: static result => (Task.FromResult(result), (Flight?)null),
                    None: () => {
                        Flight running = _running.TryGetValue(key, out Flight? held) ? held : _running[key] = new Flight(flight => ComputeAsync(key, flight));
                        running.Join();
                        return (running.Result, running);
                    });
            }
        }

        private void Release(TKey key, Flight? flight) {
            lock (_gate) {
                if (flight?.Leave() is true && _running.TryGetValue(key, out Flight? current) && current == flight) {
                    _running.Remove(key);
                    flight.Cancel();
                }
            }
        }

        private async Task<T> ComputeAsync(TKey key, Flight flight) {
            using Flight owned = flight;
            CancellationToken token = owned.Token;
            try {
                await workers.WaitAsync(token).ConfigureAwait(false);
                try {
                    T result = Store(key, calculate(key, token), token);
                    updated();
                    return result;
                } finally {
                    workers.Release();
                }
            } finally {
                lock (_gate) {
                    if (_running.TryGetValue(key, out Flight? current) && current == owned)
                        _running.Remove(key);
                }
            }
        }

        private T Store(TKey key, T result, CancellationToken token) {
            lock (_gate) {
                token.ThrowIfCancellationRequested();
                return _recent.GetOrAdd(key, _ => result);
            }
        }
    }

    public static Atom<long> Updated { get; } = Atom(0L);

    private static readonly ConditionalWeakTable<Arch, Lazy<Option<Section>>> s_inputs = [];
    private static readonly Computations<Section, Fin<RingStability>> s_solved = new(new SemaphoreSlim(int.Max(1, Environment.ProcessorCount - 1)),
        static (section, token) => Try.lift(() => Assess(section, token)).Run(),
        static () => ignore(Updated.Swap(static revision => revision + 1L)));

    private static readonly ParameterSpan s_crowns = ParameterSpan.Validated(0.004d, 0.45d).ThrowIfFail();

    private static readonly Computations<Seq<Section>, Seq<Landmark>> s_thinnest = new(new SemaphoreSlim(1),
        static (section, token) => Try.lift(() => Thinnest(section, token)).Run().IfFail(Seq<Landmark>()), static () => { });

    // --- [SECTIONS]

    private static Complex Gravity(Arch arch) => new(-arch.Span.Frame.XAxis.Z, -arch.Up.Z);

    public static bool HasOutOfPlaneGravity(Arch arch) => double.Abs(arch.Span.Frame.ZAxis.Z) > ArchProfile.Tolerance;

    private static bool UnsupportedWall(Arch arch) => arch.Wall.IsSome
        && (HasOutOfPlaneGravity(arch) || Gravity(arch).Imaginary >= -ArchProfile.Tolerance);

    private static Option<Section> Key(Arch arch)
        => s_inputs.GetValue(arch, static value => new(() => value.Section.Map(section => Input(value, section.Ring)))).Value;

    private static Section Input(Arch arch, ArchRing ring) {
        Complex gravity = Gravity(arch);
        return new(arch.Shape, ring, arch.Wall.Filter(_ => Complex.Abs(gravity) > ArchProfile.Tolerance).Map(wall => wall.Load(arch, gravity)),
            gravity, UnsupportedWall(arch));
    }

    public static bool SameSection(Arch first, Arch second) => Key(first) == Key(second);

    // --- [SOLUTIONS]

    public static IO<RingStability> Solve(Arch arch)
        => Key(arch).Match(Some: static key => s_solved.Load(key).Bind(static analysis => IO.lift(analysis)), None: static () => IO.lift(Missing));

    public static Option<Fin<RingStability>> Known(Arch arch) => Key(arch).Match(
        Some: s_solved.Known, None: static () => Some(Missing));

    public static Widget Prepare(Arch arch) => Request(arch, static _ => Widget.Empty);

    public static Widget Request(Arch arch, Func<Fin<RingStability>, Widget> draw, Func<Widget>? waiting = null)
        => Key(arch).Match(Some: section => s_solved.Draw(section, draw, waiting), None: () => draw(Missing));

    private static Fin<RingStability> Missing => Fault.Of(ArchReason.Line, subject: null);

    private static Fin<RingStability> Assess(Section key, CancellationToken token)
        => Fault.Unless(!key.UnsupportedWall, MasonryReason.WallGravityOutsideSection, (object?)null)
            .Bind(_ => RingStability.Assess(new RingSection(key.Shape, key.Ring), key.Wall, key.Gravity, token));

    // --- [DESCRIPTIONS]

    public static string Unavailable(Arch arch, Error error)
        => arch.Ring.IsNone ? "Add stones to calculate thrust"
            : Complex.Abs(Gravity(arch)) <= ArchProfile.Tolerance ? MasonryReason.GravityOutsideSection.Message
            : UnsupportedWall(arch) ? MasonryReason.WallGravityOutsideSection.Message
            : error.HasReason(StaticsReason.Unstable) ? "No compression-only line at the beds"
            : "Joint forces unavailable";

    public static string Sentence(Arch arch, Option<RingStability> standing)
        => standing.Map(static held => held.Limiting).IfNone(BedPressure.Departure) switch {
            BedPressure.Central or BedPressure.Eccentric or BedPressure.Edge when HasOutOfPlaneGravity(arch) => "Compression in projection · Out-of-plane stability unchecked",
            BedPressure.Central => "Stands, line in the middle third",
            BedPressure.Eccentric => "Stands, line outside the middle third",
            BedPressure.Edge => "Barely stands, line at its edge",
            BedPressure.Departure when arch.Wall.IsSome => "No compression line in the loaded ring",
            BedPressure.Departure => "Cannot stand alone",
        };

    // --- [LANDMARKS]

    public static IO<Seq<Landmark>> Places(ArchState state)
        => Family(state).Map(s_thinnest.Load).IfNone(() => IO.pure(Seq<Landmark>())).Map(marks => Sized(state, marks));

    public static Seq<Landmark> KnownPlaces(ArchState state)
        => Family(state).Bind(s_thinnest.Known).Map(marks => Sized(state, marks)).IfNone([]);

    public static Widget PreparePlaces(ArchState state)
        => Family(state).Map(static section => s_thinnest.Draw(section, static _ => Widget.Empty)).IfNone(Widget.Empty);

    private static Seq<Landmark> Sized(ArchState state, Seq<Landmark> marks) => marks.Map(mark => mark with { At = mark.At * state.Span }).Strict();

    private static Option<Seq<Section>> Family(ArchState state)
        => from current in Families(state.Arch, state.Stone)
           from placed in ReferenceEquals(state.Arch, state.Placed) ? Some(current) : Families(state.Placed, state.Stone)
           where current == placed
           select current;

    private static Option<Seq<Section>> Families(Arch arch, ArchRing stone)
        => arch.Bays.ToOption().Filter(bays => bays.ForAll(bay => !HasOutOfPlaneGravity(bay) && !UnsupportedWall(bay)
            && Complex.Abs(Gravity(bay)) > ArchProfile.Tolerance)).Map(bays => toSeq(bays.Map(bay => {
                ArchRing ring = bay.Ring.IfNone(stone);
                return Input(bay, ring.Facing() with { Crown = 1d, Joint = ring.Joint / bay.Length });
            }).Distinct()).Strict());

    private static Seq<Landmark> Thinnest(Seq<Section> bays, CancellationToken token) {
        Seq<(Option<double> Standing, Option<double> Central)> limits = bays.Map(bay => RingStability.LeastCrowns(bay.Shape, bay.Ring, bay.Wall, bay.Gravity, s_crowns, token)).Strict();
        return (Shared(static bay => bay.Standing).Map(static crown => new Landmark(crown, "Thinnest that stands")).ToSeq()
            + Shared(static bay => bay.Central).Map(static crown => new Landmark(crown, "Middle third")).ToSeq()).Strict();

        Option<double> Shared(Func<(Option<double> Standing, Option<double> Central), Option<double>> read)
            => limits.Traverse(bay => read(bay)).As().Bind(static values => values.Head.Map(first => values.Tail.Fold(first, double.Max)));
    }
}
