using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using System.Runtime.CompilerServices;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Editing.Quantities;
using Rasm.Geometry;
using Rasm.Geometry.Statics;
using Rasm.Masonry;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;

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

    private static readonly ParameterSpan s_crowns = ParameterSpan.Validated(0.004d, 0.5d).ThrowIfFail();

    private static readonly Computations<Seq<Section>, Seq<Detent>> s_thinnest = new(new SemaphoreSlim(1),
        static (section, token) => Try.lift(() => Thinnest(section, token)).Run().IfFail(Seq<Detent>()), static () => { });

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
            .Bind(_ => RingSection.Of(key.Shape, key.Ring)).Bind(section => section.Assess(key.Wall, key.Gravity, token));

    // --- [DESCRIPTIONS]

    public static string Unavailable(Arch arch, Error error)
        => arch.Ring.IsNone ? "Add stones to calculate thrust"
            : Complex.Abs(Gravity(arch)) <= ArchProfile.Tolerance ? MasonryReason.GravityOutsideSection.Message
            : UnsupportedWall(arch) ? MasonryReason.WallGravityOutsideSection.Message
            : error.HasReason(MasonryReason.Unstable) ? "No compression-only line at the beds"
            : "Joint forces unavailable";

    public static string Status(RingStability standing, Arch arch)
        => HasOutOfPlaneGravity(arch) && standing.Stands ? "Compression in projection" : standing.Limiting switch {
            BedPressure.Central => "Compression in the middle third",
            BedPressure.Eccentric => "Compression outside the middle third",
            BedPressure.Edge => "Resultant near a bed edge",
            BedPressure.Departure when standing.Beds.Exists(static bed => bed.Governing.Normal < 0d) => "Trial needs tension across a bed",
            BedPressure.Departure when standing.Beds.Exists(static bed => bed.Governing.Normal is 0d) => "Trial has no compression across a bed",
            BedPressure.Departure => "Trial crosses outside a bed",
        };

    private static string Push(RingStability standing, QuantityFormat format, Arch bay) {
        string criterion = standing.LeastWithin.Map(band => band == ThrustBand.MiddleThird ? "middle third"
            : band == ThrustBand.Ring ? "full bed" : $"central {Percent((double)band, format)}").IfNone("trial");
        return double.Abs(bay.Span.Frame.XAxis.Z) <= Rhino.RhinoMath.SqrtEpsilon ? $"Least span thrust {Percent(standing.Push, format)} ({criterion})"
            : $"Least span thrust {Percent(standing.Push, format)} at the lower foot ({criterion})";
    }

    private static string Factor(RingStability standing, QuantityFormat format)
        => standing.SafetyFactor is double.PositiveInfinity ? "∞" : standing.SafetyFactor.ToString("0.00", format.Culture);

    public static string Sentence(RingStability standing, QuantityFormat format, Arch bay)
        => $"{(standing.Stands ? $"{Status(standing, bay)} · {Push(standing, format, bay)}" : "No compression line fits the ring")} · Safety factor {Factor(standing, format)}";

    private static string Percent(double share, QuantityFormat format) => format.Write(Scale.Percent.Notation, share);

    public static Readout Contact(double normal, double clearance, double eccentricity) {
        Readout distance = Readout.Length(double.Abs(clearance));
        string edge = eccentricity < 0d ? "intrados" : "extrados";
        return (normal, clearance) switch {
            ( < 0d, _) => "Tension required across bed",
            (0d, _) => "No compression across bed",
            (_, < 0d) => Readout.Of($"{distance} beyond {edge}"),
            _ => Readout.Of($"{distance} to {edge}"),
        };
    }

    public static string Name(BedThrust bed, CultureInfo culture) => bed.Ordinal is 0 ? "Left bearing"
        : bed.Ordinal == bed.Last ? "Right bearing" : string.Create(culture, $"Joint {bed.Ordinal}");

    public static Readout Caption(BedThrust bed, RingStability standing, Arch arch, int bay, bool row, QuantityFormat format) {
        JointThrust joint = bed.Governing;
        string name = Name(bed, format.Culture);
        string address = row ? string.Create(format.Culture, $"Bay {bay + 1} · {name}") : name;
        Readout magnitude = Readout.Of(Complex.Abs(bed.Result.Force) / standing.Weight, Scale.Percent.Notation);
        Readout contact = Contact(joint.Normal, joint.EdgeClearance * arch.Length, joint.Eccentricity);
        string demand = bed.Result.Faces.IsEmpty ? "μ required" : "Max μ across faces";
        string friction = double.IsFinite(bed.Result.RequiredFriction) ? $"{demand} {bed.Result.RequiredFriction.ToString("0.00", format.Culture)}" : "No finite μ";
        Readout Offset(JointThrust at) => double.IsFinite(at.EccentricOffset) ? Readout.Length(at.EccentricOffset * arch.Length) : "—";
        Readout basis = bed.Result.Faces.IsEmpty ? Readout.Of($"{contact} · {friction}")
            : Readout.Of($"Offset · Center {Offset(bed.Result)} · Governing face {Offset(joint)}\nFace {contact} · {friction}");
        return Readout.Of($"{address}  {magnitude} of weight\n{basis}");
    }

    public static Readout Summary(RingStability standing, QuantityFormat format, Arch bay, bool row, Option<RingStability> previous = default) {
        string factor = Factor(standing, format);
        string friction = standing.Line.RequiredFriction.ToString("0.00", format.Culture);
        string scope = $"{(standing.Mortared ? "Weightless mortar" : "Dry beds")} · Fixed bearings";
        string limitations = HasOutOfPlaneGravity(bay) ? "Sliding and out-of-plane stability unchecked" : "Sliding unchecked";
        string loading = standing.Wall.Match(
            Some: static fill => fill.Stations.Count is 1 ? "Uniform wall fill" : "Sampled wall fill",
            None: static () => "Ring self-weight");
        string status = Status(standing, bay);
        string force = Push(standing, format, bay);
        string chosen = previous.Filter(old => old.Stands && double.IsFinite(old.Push) && !string.Equals(Push(old, format, bay), force, StringComparison.Ordinal))
            .Map(old => $"{force} · Was {Percent(old.Push, format)}").IfNone(force);
        string range = standing.PushRange.Map(bounds => bounds.Greatest.Match(
            Some: high => $"{Percent(bounds.Least, format)}–{Percent(high, format)}",
            None: () => $"{Percent(bounds.Least, format)} and up")).IfNone("");
        string basis = (standing.Wall.IsSome ? "ring and fill weight" : "ring weight") + (row ? " per bay" : "");
        return standing.Stands
            ? $"{status} · Geometric factor {factor}\n{chosen}\nFull-bed range {range} of {basis}\n{scope} · {loading}\nRequired μ {friction} · {limitations}"
            : $"No compression line fits the ring\nGeometric factor {factor} · {status}\n{scope} · {loading}\n{limitations}";
    }

    // --- [DETENTS]

    public static IO<Seq<Detent>> Places(ArchState state)
        => Family(state).Map(s_thinnest.Load).IfNone(() => IO.pure(Seq<Detent>())).Map(marks => Sized(state, marks));

    public static Seq<Detent> KnownPlaces(ArchState state)
        => Family(state).Bind(s_thinnest.Known).Map(marks => Sized(state, marks)).IfNone([]);

    public static Widget PreparePlaces(ArchState state)
        => Family(state).Map(static section => s_thinnest.Draw(section, static _ => Widget.Empty)).IfNone(Widget.Empty);

    private static Seq<Detent> Sized(ArchState state, Seq<Detent> marks) => marks.Map(mark => mark with { At = mark.At * state.Span }).Strict();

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

    private static Seq<Detent> Thinnest(Seq<Section> bays, CancellationToken token) {
        Seq<(Option<double> Standing, Option<double> Central)> limits = bays.Map(bay => RingSection.LeastCrowns(bay.Shape, bay.Ring, s_crowns, bay.Wall, bay.Gravity, token)).Strict();
        return (Shared(static bay => bay.Standing).Map(static crown => new Detent(crown, "Thinnest that stands")).ToSeq()
            + Shared(static bay => bay.Central).Map(static crown => new Detent(crown, "Middle third")).ToSeq()).Strict();

        Option<double> Shared(Func<(Option<double> Standing, Option<double> Central), Option<double>> read)
            => limits.Traverse(bay => read(bay)).As().Bind(static values => values.Head.Map(first => values.Tail.Fold(first, double.Max)));
    }
}
