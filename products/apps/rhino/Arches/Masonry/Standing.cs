using System.Numerics;
using Arches.Profiles;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Geometry;
using Rasm.UI.Editing.Quantities;
using SuperLinq;

namespace Arches.Masonry;

// --- [MODELS] --------------------------------------------------------------------------

internal enum BedPressure {
    Central,
    Eccentric,
    Edge,
    Departure,
}

internal sealed class Standing {
    private Standing(ThrustLine line, MasonryRing ring, RingSection section, Option<ThrustBand> leastWithin, Complex gravity) {
        (Line, Weight, LeastWithin) = (line, Complex.Abs(ring.Resultant) / Complex.Abs(gravity), leastWithin);
        IncludesFill = ring.Blocks.Exists(static loads => loads.Count > 1);
        Pressures = line.Joints.Map(At).Strict();
        Limiting = Pressures.Max();
        _band = new(() => MiddleThird(section));
        _traces = new(() => Traced(line, Pressures));
        _stationing = new(() =>
            from path in StationedPolyline.Validated(line.Polygon.Vertices).ToOption()
            from crown in path.Closest(new Complex(0d, section.Profile.Rise))
            select (path, crown.Station));
    }

    private readonly Lazy<Option<(StationedPolyline Path, double Crown)>> _stationing;
    private readonly Lazy<(Seq<Complex> Inside, Seq<Complex> Outside)> _band;
    private readonly Lazy<Seq<(BedPressure Pressure, Seq<Complex> Points)>> _traces;

    public ThrustLine Line { get; }

    public double Weight { get; }

    public bool IncludesFill { get; }

    public Option<ThrustBand> LeastWithin { get; }

    public double Push => Line.Thrust / Weight;

    public bool Stands => Limiting != BedPressure.Departure;

    public BedPressure Limiting { get; }

    public Seq<BedPressure> Pressures { get; }

    public (Seq<Complex> Inside, Seq<Complex> Outside) Band => _band.Value;

    public Seq<(BedPressure Pressure, Seq<Complex> Points)> Traces => _traces.Value;

    private BedPressure At(JointThrust joint) => Line.Contains(joint, ThrustBand.MiddleThird) ? BedPressure.Central
        : Line.Contains(joint, s_innerBed) ? BedPressure.Eccentric
        : Line.Contains(joint, ThrustBand.Ring) ? BedPressure.Edge
        : BedPressure.Departure;

    private static Seq<(BedPressure Pressure, Seq<Complex> Points)> Traced(ThrustLine line, Seq<BedPressure> pressures)
        => toSeq(pressures.Zip(pressures.Tail, static (first, last) =>
                first.CompareTo(last) >= 0 ? first : last)
            .Zip(line.Paths, static (pressure, points) => (Pressure: pressure, Points: points))
            .GroupAdjacent(static span => span.Pressure))
            .Map(run => (run.Key, (run.First().Points + toSeq(run.Skip(1)).Bind(static span => span.Points.Tail)).Strict())).Strict();

    public Seq<Seq<Complex>> Sweep(double phase, double length)
        => _stationing.Value.ToSeq().Bind(section => Seq(0d, section.Path.Length)
            .Map(end => section.Path.Between(double.Lerp(section.Crown, end, double.Max(0d, phase - length)),
                double.Lerp(section.Crown, end, phase)))
            .Filter(static path => path.Count > 1)).Strict();

    private static readonly ThrustBand s_innerBed = ThrustBand.Create(0.9d);
    private static readonly Seq<ThrustBand> s_bands = [ThrustBand.MiddleThird, s_innerBed, ThrustBand.Ring];

    private static readonly ICache<(ArchShape Shape, ArchRing Ring, Option<double> Above, Complex Gravity), Fin<Standing>> s_solved =
        new ConcurrentLruBuilder<(ArchShape Shape, ArchRing Ring, Option<double> Above, Complex Gravity), Fin<Standing>>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    private static Complex Gravity(Arch arch) => new(-arch.Span.Frame.XAxis.Z, -arch.Up.Z);

    public static bool HasOutOfPlaneGravity(Arch arch) => double.Abs(arch.Span.Frame.ZAxis.Z) > ArchProfile.Tolerance;

    public static Option<Standing> Of(Arch arch) => Solve(arch).ToOption();

    public static Fin<Standing> Solve(Arch arch)
        => arch.Section.ToFin(Fault.Of(ArchReason.Line, subject: null)).Bind(section =>
            s_solved.GetOrAdd((section.Shape, section.Ring, arch.Above, Gravity(arch)),
                key => from ring in section.Masonry(key.Above, key.Gravity)
                       from least in ring.LeastThrust(s_bands, CancellationToken.None)
                       from standing in least.Match(
                           Some: held => Fin.Succ(new Standing(held.Line, ring, section, held.Band, key.Gravity)),
                           None: () => ring.Closest(CancellationToken.None).Map(line => new Standing(line, ring, section, None, key.Gravity)))
                       select standing));

    public static string Sentence(Arch arch)
        => Solve(arch).Match(
            Succ: standing => $"{(HasOutOfPlaneGravity(arch) ? "Projected gravity · " : "")}{Sentence(arch, standing)}",
            Fail: error => Unavailable(arch, error));

    public static string Unavailable(Arch arch, Error error)
        => arch.Ring.IsNone ? "Add stones to calculate thrust"
            : Complex.Abs(Gravity(arch)) <= ArchProfile.Tolerance ? ArchReason.GravityOutsideSection.Message
            : error.IsType<GeometryError.Unstable<int>>() ? "No compression-only line at the beds"
            : "Joint forces unavailable";

    public static string Sentence(Arch arch, Option<Standing> standing)
        => standing.Map(static held => held.Limiting).IfNone(BedPressure.Departure) switch {
            BedPressure.Central => "Stands, line in the middle third",
            BedPressure.Eccentric => "Stands, line outside the middle third",
            BedPressure.Edge => "Barely stands, line at its edge",
            BedPressure.Departure when arch.Wall.IsSome => "No compression line in the loaded ring",
            BedPressure.Departure => "Cannot stand alone",
        };

    public string JointCaption(int index, Arch arch, QuantityFormat format) {
        JointThrust joint = Line.Joints[index];
        string station = index == Line.Joints.Count - 1 ? "Right bearing" : index is 0 ? "Left bearing" : string.Create(format.Culture, $"Joint {index}");
        string magnitude = format.Write(Scale.Percent.Notation, Complex.Abs(joint.Force) / Weight);
        string distance = format.Write(Scale.Length.Notation, double.Abs(joint.EdgeClearance) * arch.Length);
        string edge = joint.Eccentricity < 0d ? "intrados" : "extrados";
        string offset = (joint.Normal, Pressures[index]) switch {
            (< 0d, _) => "Tension required",
            (0d, _) => "No compression across bed",
            (_, BedPressure.Departure) => $"{distance} beyond {edge}",
            (_, BedPressure.Central) => "Compression within middle third",
            _ => $"{distance} to {edge}",
        };
        return $"{station}  {magnitude} of weight\n{offset}";
    }

    private static (Seq<Complex> Inside, Seq<Complex> Outside) MiddleThird(RingSection section) {
        Seq<Joint> profile = section.Middle.Filter(stone => section.Raised(stone) > 0d).Map(stone => {
            (double from, double to) = section.Stones[stone];
            double height = section.Raised(stone);
            return section.Stations.Zip(section.Sections, (at, joint) => at > from && at < to
                ? joint with { Extrados = section.Outer(at, height) }
                : joint).Strict();
        }).IfNone(section.Sections);
        double limit = (double)ThrustBand.MiddleThird;
        return (profile.Map(joint => joint.At(-limit)).Strict(), profile.Map(joint => joint.At(limit)).Strict());
    }

    // --- [THINNEST]

    private static readonly ICache<(ArchShape Shape, ArchRing Ring, Option<double> Above, Complex Gravity), Seq<Landmark>> s_thinnest =
        new ConcurrentLruBuilder<(ArchShape Shape, ArchRing Ring, Option<double> Above, Complex Gravity), Seq<Landmark>>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    public static Seq<Landmark> Places(ArchState state) {
        (ArchShape Shape, ArchRing Ring, Option<double> Above, Complex Gravity) current = Bare(state.Arch, state.Stone);
        (ArchShape Shape, ArchRing Ring, Option<double> Above, Complex Gravity) placed = Bare(state.Placed, state.Placed.Ring.IfNone(state.Stone));
        return current == placed
            ? s_thinnest.GetOrAdd(current, static key => Thinnest(key.Shape, key.Ring, key.Above, key.Gravity)).Map(mark => mark with { At = mark.At * state.Span })
            : [];
    }

    private static (ArchShape Shape, ArchRing Ring, Option<double> Above, Complex Gravity) Bare(Arch arch, ArchRing ring)
        => (arch.Shape, ring.Facing() with { Crown = 1d, Joint = ring.Joint / arch.Length }, arch.Above, Gravity(arch));

    private static Seq<Landmark> Thinnest(ArchShape shape, ArchRing ring, Option<double> above, Complex gravity) {
        double least = shape.Type.Focus.IsSome ? double.Max(0.004d, shape.Profile.Rise + 2d * ArchProfile.Tolerance) : 0.004d;
        double most = double.Min(0.6d, shape.Profile.Thickest / double.Max(1d, ring.Taper));
        Func<double, Fin<MasonryRing>> section = memoUnsafe((double size) => new RingSection(shape, ring with { Crown = size }).Masonry(above, gravity));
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
}
