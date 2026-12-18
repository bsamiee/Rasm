using System.Numerics;
using Arches.Profiles;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using MathNet.Numerics;
using Rasm.Geometry;
using Rasm.UI.Editing.Quantities;

namespace Arches.Masonry;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed class Standing {
    private Standing(ThrustLine line, double weight, RingSection section, Option<ThrustBand> leastWithin)
        => (Line, Weight, LeastWithin, Departures, _band) = (line, weight, leastWithin,
            toHashSet(line.Departures(ThrustBand.Ring).Map(static row => row.Thrust)), new(() => MiddleThird(section)));

    private readonly Lazy<Seq<Complex>> _band;

    public ThrustLine Line { get; }

    public double Weight { get; }

    public Option<ThrustBand> LeastWithin { get; }

    public double Push => Line.Thrust / Weight;

    public HashSet<JointThrust> Departures { get; }

    public bool Stands => Departures.IsEmpty;

    public Seq<Complex> Band => _band.Value;

    private static readonly ThrustBand s_innerBed = ThrustBand.Create(0.9d);
    private static readonly Seq<ThrustBand> s_bands = [ThrustBand.MiddleThird, s_innerBed, ThrustBand.Ring];

    private static readonly ICache<(ArchShape Shape, ArchRing Ring, Option<double> Above), Fin<Standing>> s_solved =
        new ConcurrentLruBuilder<(ArchShape Shape, ArchRing Ring, Option<double> Above), Fin<Standing>>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    public static Option<Standing> Of(Arch arch) => Solve(arch).ToOption();

    public static Fin<Standing> Solve(Arch arch)
        => arch.Section.ToFin(Fault.Of(ArchReason.Line, subject: null)).Bind(section =>
            s_solved.GetOrAdd((section.Shape, section.Ring, arch.Above),
                key => from ring in section.Masonry(key.Above)
                       let weight = Complex.Abs(ring.Resultant)
                       from least in s_bands.Fold(Fin.Succ(Option<Standing>.None), (previous, band) => previous.Bind(found =>
                           found.IsSome
                               ? found
                               : ring.LeastThrust(band, CancellationToken.None).Map(line => line.Map(held => new Standing(held, weight, section, band)))))
                       from standing in least.Map(static held => Fin.Succ(held))
                           .IfNone(() => ring.Closest(CancellationToken.None).Map(line => new Standing(line, weight, section, None)))
                       select standing));

    public static string Sentence(Arch arch)
        => Solve(arch).Match(Succ: standing => Sentence(arch, Some(standing)), Fail: error => Unavailable(arch, error));

    public static string Unavailable(Arch arch, Error error)
        => error.IsType<GeometryError.Unstable<int>>() ? Sentence(arch, None) : "Joint forces unavailable";

    public static string Sentence(Arch arch, Option<Standing> standing)
        => standing.Filter(static held => held.Stands).Map(static held => held.Line switch {
            var line when line.Departures(ThrustBand.MiddleThird).IsEmpty => "Stands, line in the middle third",
            var line when line.Departures(s_innerBed).IsEmpty => "Stands, line outside the middle third",
            _ => "Barely stands, line at its edge",
        }).IfNone(arch.Wall.IsSome ? "Held by its wall" : "Cannot stand alone");

    // --- [THINNEST]

    private static readonly ICache<(ArchShape Shape, ArchRing Ring, Option<double> Above), Seq<Landmark>> s_thinnest =
        new ConcurrentLruBuilder<(ArchShape Shape, ArchRing Ring, Option<double> Above), Seq<Landmark>>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    public static Seq<Landmark> Places(ArchState state) {
        (ArchShape Shape, ArchRing Ring, Option<double> Above) current = Bare(state.Arch, state.Stone);
        (ArchShape Shape, ArchRing Ring, Option<double> Above) placed = Bare(state.Placed, state.Placed.Ring.IfNone(state.Stone));
        return current == placed
            ? s_thinnest.GetOrAdd(current, static key => Thinnest(key.Shape, key.Ring, key.Above)).Map(mark => mark with { At = mark.At * state.Span })
            : [];
    }

    private static (ArchShape Shape, ArchRing Ring, Option<double> Above) Bare(Arch arch, ArchRing ring)
        => (arch.Shape, ring.Facing() with { Crown = 1d, Joint = ring.Joint / arch.Length }, arch.Above);

    private static Seq<Landmark> Thinnest(ArchShape shape, ArchRing ring, Option<double> above) {
        double least = shape.Type.Focus.IsSome ? double.Max(0.004d, shape.Profile.Rise + 2d * ArchProfile.Tolerance) : 0.004d;
        double most = double.Min(0.6d, shape.Profile.Thickest / double.Max(1d, ring.Taper));
        Func<double, Fin<MasonryRing>> section = memoUnsafe((double size) => new RingSection(shape, ring with { Crown = size }).Masonry(above));
        Option<double> standing = ParameterSpan.Validated(least, most).ToOption()
            .Bind(span => MasonryRing.Critical(section, span, ThrustBand.Ring, 1e-5, CancellationToken.None).ToOption());
        Option<double> third =
            from low in standing.Filter(static crown => crown < 0.45d)
            from narrow in ParameterSpan.Validated(low, double.Min(most, 0.45d)).ToOption()
            from crown in MasonryRing.Critical(section, narrow, ThrustBand.MiddleThird, 1e-5, CancellationToken.None).ToOption()
            where crown < 0.45d
            select crown;
        return (standing.Filter(static crown => crown < 0.5d).Map(static crown => new Landmark(crown, "Thinnest that stands")).ToSeq()
            + third.Map(static crown => new Landmark(crown, "Middle third")).ToSeq()).Strict();
    }

    private static Seq<Complex> MiddleThird(RingSection section) {
        double third = (double)ThrustBand.MiddleThird;
        Seq<Joint> joints = toSeq(Generate.LinearSpacedMap(91, 0d, 2d, along => new Joint(section.Inner(along), section.Outer(along)))).Strict();
        return (joints.Map(joint => joint.At(-third)) + joints.Rev().Map(joint => joint.At(third))).Strict();
    }
}
