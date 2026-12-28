using System.ComponentModel;
using System.Numerics;
using Rasm.Geometry;
using Rasm.Geometry.Statics;
using Rasm.Masonry.Arches;
using SuperLinq;

namespace Rasm.Masonry.Stability;

// --- [TYPES] ---------------------------------------------------------------------------

public enum BedPressure {
    Central,
    Eccentric,
    Edge,
    Departure,
}

public readonly record struct BedThrust(int Ordinal, JointThrust Result, JointThrust Governing, BedPressure Pressure, int Last) {
    public bool IsBearing => Ordinal is 0 || Ordinal == Last;
}

public readonly record struct StoneThird(BedPressure Pressure, double Station, Seq<Complex> Inside, Seq<Complex> Outside);

public sealed class RingStability {
    private readonly Lazy<Seq<StoneThird>> _thirds;
    private readonly Lazy<Seq<(BedPressure Pressure, Seq<Complex> Points)>> _traces;

    private static readonly Seq<(ThrustBand Band, BedPressure Pressure)> s_pressure =
        [(ThrustBand.MiddleThird, BedPressure.Central), (ThrustBand.Create(0.9d), BedPressure.Eccentric), (ThrustBand.Ring, BedPressure.Edge)];

    public ThrustLine Line { get; }

    public double Weight { get; }

    public Option<WallLoad> Wall { get; }

    public bool Mortared { get; }

    public double SafetyFactor { get; }

    [Description("Thrust along the span as a share of the weight, at the foot that takes the more of it. On a sloping span that is the lower one")]
    public double Push { get; }

    public Option<(double Least, Option<double> Greatest)> PushRange { get; }

    public Option<ThrustBand> LeastWithin { get; }

    public BedPressure Limiting { get; }

    public Seq<BedThrust> Beds { get; }

    private RingStability(ThrustAssessment assessment, RigidBlockRing ring, RingSection section, Option<WallLoad> wall, Complex gravity) {
        Weight = Complex.Abs(ring.Resultant) / Complex.Abs(gravity);
        (Line, SafetyFactor) = (assessment.Line, assessment.SafetyFactor);
        LeastWithin = assessment.Compression.Map(static held => held.Band);
        double downhill = double.Max(0d, ring.Resultant.Real);
        Push = (Line.Thrust + downhill) / Weight;
        PushRange = assessment.Compression.Map(held => ((held.Least.Thrust + downhill) / Weight, held.Greatest.Map(high => (high.Thrust + downhill) / Weight)));
        Wall = wall.Filter(_ => ring.Blocks.Exists(static loads => loads.Count > 1));
        Mortared = section.Ring is { Joint: > 0d, Count: > 1 };
        Beds = Line.Joints.Map((joint, ordinal) => new BedThrust(ordinal, joint, joint.Governing(),
            s_pressure.Find(row => Line.Contains(joint, row.Band)).Map(static row => row.Pressure).IfNone(BedPressure.Departure), Line.Joints.Count - 1)).Strict();
        Limiting = LeastWithin.IsSome ? Beds.Max(static bed => bed.Pressure) : BedPressure.Departure;
        _thirds = new(() => MiddleThirds(section));
        _traces = new(() => LeastWithin.IsSome ? Traced() : Seq((BedPressure.Departure, Line.Polygon.Vertices)));
    }

    public bool Stands => Limiting is not BedPressure.Departure;

    public Seq<StoneThird> Thirds => _thirds.Value;

    public Seq<(BedPressure Pressure, Seq<Complex> Points)> Traces => _traces.Value;

    private Seq<(BedPressure Pressure, Seq<Complex> Points)> Traced()
        => toSeq(Beds.Zip(Beds.Tail, static (first, last) =>
                first.Pressure.CompareTo(last.Pressure) >= 0 ? first.Pressure : last.Pressure)
            .Zip(Line.Paths, static (pressure, points) => (Pressure: pressure, Points: points))
            .GroupAdjacent(static span => span.Pressure))
            .Map(run => (run.Key, (run.First().Points + toSeq(run.Skip(1)).Bind(static span => span.Points.Tail)).Strict())).Strict();

    private Seq<StoneThird> MiddleThirds(RingSection section) {
        double third = (double)ThrustBand.MiddleThird;
        return section.Stones.Map((stone, index) => {
            (Joint first, Joint last) = section.StoneEnds(index);
            double raised = section.Raised(index);
            Seq<Joint> cuts = first.Cons(ProfileLine.Sampling(stone.From, stone.To, section.Shape.Profile.Bedding).Tail.Init
                .Map(at => new Joint(section.Inner(at), section.Outer(at, raised)))).Add(last).Strict();
            double center = (stone.From + stone.To) / 2d;
            BedPressure left = Beds[index].Pressure;
            BedPressure right = Beds[index + 1].Pressure;
            return new StoneThird(left.CompareTo(right) >= 0 ? left : right, double.Min(center, 2d - center),
                cuts.Map(cut => cut.At(-third)).Strict(), cuts.Map(cut => cut.At(third)).Strict());
        }).Strict();
    }

    // --- [ASSESSMENT]

    public static Fin<RingStability> Assess(RingSection section, Option<WallLoad> wall, Complex gravity, CancellationToken token)
        => from ring in Loaded(section, wall, gravity, token)
           from assessment in ring.Assess(s_pressure.Map(static row => row.Band).Strict(), token: token)
           select new RingStability(assessment, ring, section, wall, gravity);

    public static Fin<RigidBlockRing> Loaded(RingSection section, Option<WallLoad> wall, Complex gravity, CancellationToken token)
        => from projected in Fault.Unless(Complex.Abs(gravity) > ArchProfile.Tolerance && Complex.IsFinite(gravity), MasonryReason.GravityOutsideSection, gravity)
           from count in Fault.Unless(!section.Stones.IsEmpty, MasonryReason.StonesThin, section.Ring.Count)
           from gaps in Fault.Unless(section.JointsFit, MasonryReason.JointsWide, section.Ring.Joint)
           from supported in Fault.Unless(wall.ForAll(static load => load.Valid), MasonryReason.LoadBroken, wall)
           from active in guard<Error>(!token.IsCancellationRequested, static () => Errors.Cancelled).ToFin()
           from above in wall.Filter(_ => -gravity.Imaginary > ArchProfile.Tolerance * Complex.Abs(gravity))
               .Map(load => load.Over(section, gravity)).IfNone(Fin.Succ(Seq<Seq<Load>>()))
           from ring in RigidBlockRing.Of(section.Faces.Map((face, stone) => {
               (Joint start, Joint end) = section.StoneEnds(stone);
               return new Block(start, end, face);
           }).Strict(), 1d, ArchProfile.Tolerance, above, gravity)
           select ring;

    public static (Option<double> Standing, Option<double> Central) LeastCrowns(ArchShape shape, ArchRing ring, Option<WallLoad> wall, Complex gravity, CancellationToken token) {
        double least = shape.Type.HasSkewback ? double.Max(0.004d, shape.Profile.Rise + 2d * ArchProfile.Tolerance) : 0.004d;
        double most = double.Min(0.6d, shape.Profile.Thickest / double.Max(1d, ring.Taper));
        Func<double, Fin<RigidBlockRing>> section = memoUnsafe((double size) => Loaded(new RingSection(shape, ring with { Crown = size }), wall, gravity, token));
        Option<double> standing = ParameterSpan.Validated(least, most).ToOption()
            .Bind(span => RigidBlockRing.Critical(section, span, ThrustBand.Ring, 1e-5, token).ToOption());
        Option<double> third =
            from low in standing.Filter(static crown => crown < 0.45d)
            from narrow in ParameterSpan.Validated(low, double.Min(most, 0.45d)).ToOption()
            from crown in RigidBlockRing.Critical(section, narrow, ThrustBand.MiddleThird, 1e-5, token).ToOption()
            where crown < 0.45d
            select crown;
        return (standing.Filter(static crown => crown < 0.5d), third);
    }
}
