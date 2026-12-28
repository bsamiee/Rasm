using System.ComponentModel;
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
using Rasm.Traversals;

namespace Arches.Viewport.Inspection;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ThrustSolutions {
    private sealed record Section(ArchShape Shape, ArchRing Ring, Option<WallLoad> Wall, Complex Gravity, bool UnsupportedWall);

    private sealed class Computations<TKey, T>(SemaphoreSlim workers, Func<TKey, CancellationToken, T> calculate) where TKey : notnull where T : notnull {
        private readonly ICache<TKey, T> _recent = new ConcurrentLruBuilder<TKey, T>().WithCapacity(64).Build();

        internal Option<T> Known(TKey key) => _recent.TryGet(key, out T? result) ? Some(result) : None;

        internal IO<T> Load(TKey key)
            => Known(key).Map(static held => IO.pure(held)).IfNone(() => IO.liftAsync(env => workers.WaitAsync(env.Token).ToUnit()).Using(
                _ => IO.liftAsync(env => Task.Run(() => _recent.GetOrAdd(key, held => {
                    T made = calculate(held, env.Token);
                    env.Token.ThrowIfCancellationRequested();
                    return made;
                }), env.Token)),
                _ => IO.lift(() => ignore(workers.Release()))));

        internal Widget Draw(TKey key, Func<T, Widget> draw, Func<Widget>? waiting = null)
            => Widget.Deferred(key, Load(key), draw, Known(key), waiting, requiredForPresentation: false);
    }

    private static readonly ConditionalWeakTable<Arch, Lazy<Option<Section>>> s_inputs = [];
    private static readonly ConditionalWeakTable<Arch, Lazy<Seq<Complex>>> s_estimates = [];
    private static readonly Computations<Section, Fin<RingStability>> s_solved = new(new SemaphoreSlim(int.Max(1, Environment.ProcessorCount - 1)),
        static (section, token) => Try.lift(() => Assess(section, token)).Run());

    private static readonly ParameterSpan s_crowns = ParameterSpan.Validated(0.004d, 0.5d).ThrowIfFail();

    private static readonly Computations<Seq<Section>, Seq<Detent>> s_thinnest = new(new SemaphoreSlim(1),
        static (section, token) => Try.lift(() => Thinnest(section, token)).Run().IfFail(Seq<Detent>()));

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

    [Description("About where the thrust runs, at once, for as long as the exact line is being worked out")]
    public static Seq<Complex> Estimate(Arch arch)
        => s_estimates.GetValue(arch, static value => new(() => (from key in Key(value).Filter(static held => !held.UnsupportedWall)
                                                                 from section in value.Section
                                                                 from line in section.Loaded(key.Wall, key.Gravity).Bind(static ring => ring.Estimate()).ToOption()
                                                                 select line.Polygon.Vertices).IfNone([]))).Value;

    private static Fin<RingStability> Assess(Section key, CancellationToken token)
        => Fault.Unless(!key.UnsupportedWall, MasonryReason.WallGravityOutsideSection, (object?)null)
            .Bind(_ => RingSection.Of(key.Shape, key.Ring)).Bind(section => section.Assess(key.Wall, key.Gravity, token));

    // --- [WORDS]

    public static string Unavailable(Arch arch, Error error)
        => arch.Ring.IsNone ? "Lay stones to see the thrust"
            : Complex.Abs(Gravity(arch)) <= ArchProfile.Tolerance ? MasonryReason.GravityOutsideSection.Message
            : UnsupportedWall(arch) ? MasonryReason.WallGravityOutsideSection.Message
            : error.HasReason(MasonryReason.Unstable) ? "Falls, as nothing holds its stones together"
            : "The thrust cannot be worked out";

    public static string Status(RingStability standing, Arch arch)
        => HasOutOfPlaneGravity(arch) && standing.Stands ? "Stands, as far as its face shows" : standing.Limiting switch {
            BedPressure.Central => "Stands, with the thrust in the middle third",
            BedPressure.Eccentric => "Stands, with the thrust outside the middle third",
            BedPressure.Edge => "Stands, with the thrust close to the edge of a joint",
            BedPressure.Departure when standing.Beds.Exists(static bed => bed.Governing.Normal < 0d) => "Falls, as a joint would have to pull",
            BedPressure.Departure when standing.Beds.Exists(static bed => bed.Governing.Normal is 0d) => "Falls, as a joint carries nothing",
            BedPressure.Departure => "Falls, as the thrust leaves the stones",
        };

    internal static Readout Percent(double share) => Readout.Of(share, Scale.Percent.Notation);

    internal static Readout Numbered(int number) => Readout.Of(number, new Notation.Number(0));

    private static Readout Factor(double value) => value is double.PositiveInfinity ? "∞" : Readout.Of(value, new Notation.Number(2));

    private static Readout Push(RingStability standing, Arch bay)
        => double.Abs(bay.Foot(left: false).Z - bay.Foot(left: true).Z) <= Rhino.RhinoMath.SqrtEpsilon * bay.Length ? Readout.Of($"Pushes each foot out with {Percent(standing.Push)} of its weight")
            : Readout.Of($"Pushes the lower foot out with {Percent(standing.Push)} of its weight");

    public static Readout Sentence(RingStability standing, Arch bay)
        => Readout.Of($"{Status(standing, bay)} · Safety factor {Factor(standing.SafetyFactor)}") + (standing.Stands ? " · " + Push(standing, bay) : new Readout());

    public static Readout Contact(double normal, double clearance, double eccentricity) {
        Readout distance = Readout.Length(double.Abs(clearance));
        return (normal, clearance, Inner: eccentricity < 0d) switch {
            ( < 0d, _, _) => "The joint would have to pull",
            (0d, _, _) => "The joint carries nothing",
            (_, < 0d, true) => Readout.Of($"{distance} past the inner edge"),
            (_, < 0d, false) => Readout.Of($"{distance} past the outer edge"),
            (_, _, true) => Readout.Of($"{distance} from the inner edge"),
            (_, _, false) => Readout.Of($"{distance} from the outer edge"),
        };
    }

    public static Readout Name(BedThrust bed) => bed.Ordinal is 0 ? "Left foot" : bed.Ordinal == bed.Last ? "Right foot" : Readout.Of($"Joint {Numbered(bed.Ordinal)}");

    [Description("What a joint is called, with the number of its arch where the row has several")]
    public static Readout Address(BedThrust bed, Option<int> bay) => bay.Map(at => Readout.Of($"Arch {Numbered(at + 1)} · {Name(bed)}")).IfNone(() => Name(bed));

    public static Readout Caption(BedThrust bed, RingStability standing, Arch arch, Option<int> bay) {
        JointThrust joint = bed.Governing;
        Readout friction = double.IsFinite(bed.Result.RequiredFriction) ? Readout.Of($"needs friction of {Factor(bed.Result.RequiredFriction)}") : "no friction holds it";
        return Readout.Of($"{Address(bed, bay)}  {Percent(Complex.Abs(bed.Result.Force) / standing.Weight)} of the weight\n{Contact(joint.Normal, joint.EdgeClearance * arch.Length, joint.Eccentricity)} · {friction}");
    }

    public static Readout Summary(RingStability standing, Arch bay, Option<RingStability> previous = default) {
        Readout load = standing.Wall.IsSome ? "Carries itself and the wall above" : "Carries itself";
        Readout basis = Readout.Of($"{load} · {(standing.Mortared ? "Mortar taken as weightless" : "Laid dry")} · Feet taken as fixed");
        Readout limits = HasOutOfPlaneGravity(bay) ? "Sliding and leaning over are not checked" : "Sliding is not checked";
        Readout head = Readout.Of($"{Status(standing, bay)} · Safety factor {Factor(standing.SafetyFactor)}") + "\n";
        return !standing.Stands ? head + basis + "\n" + limits
            : head + Push(standing, bay)
                + previous.Filter(old => old.Stands && double.Round(100d * old.Push, MidpointRounding.ToEven) != double.Round(100d * standing.Push, MidpointRounding.ToEven)).Map(static old => Readout.Of($" · Was {Percent(old.Push)}")).IfNone(new Readout())
                + standing.PushRange.Map(static range => "\n" + range.Greatest.Match(
                    Some: high => Readout.Of($"Any push from {Percent(range.Least)} to {Percent(high)} keeps it up"),
                    None: () => Readout.Of($"Any push from {Percent(range.Least)} up keeps it up"))).IfNone(new Readout())
                + "\n" + basis + "\n" + Readout.Of($"Needs friction of {Factor(standing.Line.RequiredFriction)} · {limits}");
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
