using System.ComponentModel;
using System.Numerics;
using Rasm.Geometry;
using Rasm.Geometry.Statics;
using SuperLinq;

namespace Rasm.Masonry;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Weight a wall puts on a ring: how high it stands over the springing line at stations across the span, as shares of the span, and its depth as a share of the depth of the ring. A single station holds from end to end")]
public sealed record WallLoad(Seq<(double At, double Height, double Depth)> Stations) {
    public static WallLoad Uniform(double height, double depth = 1d) => new([(0d, height, depth)]);

    internal Fin<Seq<Seq<Load>>> Over(RingSection section, Complex gravity) {
        Seq<Seq<Complex>> backs = section.Stones.Map(static stone => stone.Outlines(RingSection.Drawn).Extrados).Strict();
        Seq<Option<Complex>> joints = backs.Zip(backs.Skip(1), static (left, right) =>
            from end in left.Last from start in right.Head select (end + start) / 2d).Strict();
        return Load.Fill(backs.Zip(Option<Complex>.None.Cons(joints).Zip(joints.Add(None)), static (back, ends) =>
            (ends.First.ToSeq() + back + ends.Second.ToSeq()).Strict()).Strict(), Stations, 1d, gravity);
    }
}

public enum BedPressure {
    Central,
    Eccentric,
    Edge,
    Departure,
}

public readonly record struct BedThrust(int Ordinal, JointThrust Result, BedPressure Pressure, int Last) {
    [Description("The face of the bed that comes closest to opening")]
    public JointThrust Governing => Result.Governing();

    public bool IsBearing => Ordinal is 0 || Ordinal == Last;
}

public readonly record struct StoneThird(BedPressure Pressure, double Station, Seq<Complex> Inside, Seq<Complex> Outside);

public sealed class RingStability {
    private readonly Lazy<Seq<StoneThird>> _thirds;
    private readonly Lazy<Seq<(BedPressure Pressure, Seq<Complex> Points)>> _traces;

    private static readonly Seq<(ThrustBand Band, BedPressure Pressure)> s_pressure =
        [(ThrustBand.MiddleThird, BedPressure.Central), (ThrustBand.Create(0.9d), BedPressure.Eccentric), (ThrustBand.Ring, BedPressure.Edge)];

    internal static Seq<ThrustBand> Bands { get; } = s_pressure.Map(static row => row.Band).Strict();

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

    internal RingStability(ThrustAssessment assessment, RigidBlockRing ring, RingSection section, Option<WallLoad> wall, double gravity) {
        Weight = Complex.Abs(ring.Resultant) / gravity;
        (Line, SafetyFactor) = (assessment.Line, assessment.SafetyFactor);
        LeastWithin = assessment.Compression.Map(static held => held.Band);
        double downhill = double.Max(0d, ring.Resultant.Real);
        Push = (Line.Thrust + downhill) / Weight;
        PushRange = assessment.Compression.Map(held => ((held.Least.Thrust + downhill) / Weight, held.Greatest.Map(high => (high.Thrust + downhill) / Weight)));
        Wall = wall.Filter(_ => ring.Blocks.Exists(static loads => loads.Count > 1));
        Mortared = section.Ring is { Joint: > 0d, Count: > 1 };
        Beds = Line.Joints.Map((joint, ordinal) => new BedThrust(ordinal, joint,
            s_pressure.Find(row => Line.Contains(joint, row.Band)).Map(static row => row.Pressure).IfNone(BedPressure.Departure), Line.Joints.Count - 1)).Strict();
        Limiting = LeastWithin.IsSome ? Beds.Max(static bed => bed.Pressure) : BedPressure.Departure;
        _thirds = new(() => MiddleThirds(section));
        _traces = new(() => LeastWithin.IsSome ? Traced() : Seq((BedPressure.Departure, Line.Polygon.Vertices)));
    }

    public bool Stands => Limiting is not BedPressure.Departure;

    [Description("This answer where the ring stands, and the refusal to show where it falls")]
    public Fin<RingStability> Standing => Fault.Unless(Stands, MasonryReason.Unstable, (object?)null).Map(_ => this);

    public Seq<StoneThird> Thirds => _thirds.Value;

    public Seq<(BedPressure Pressure, Seq<Complex> Points)> Traces => _traces.Value;

    [Description("Where the thrust meets a line drawn across the ring: its eccentricity there, -1 at the soffit and 1 at the back, and how it presses. None where it passes by")]
    public Option<(double Eccentricity, BedPressure Pressure)> Meeting(Joint line)
        => toSeq(Traces.Bind(run => run.Points.Zip(run.Points.Tail).Choose(pair => {
            (Complex along, Complex apart) = (pair.Second - pair.First, pair.First - line.Intrados);
            double turn = line.Span.Cross(along);
            return apart.Cross(line.Span) / turn is >= -ArchProfile.Tolerance and <= 1d + ArchProfile.Tolerance
                ? Some((Eccentricity: 2d * apart.Cross(along) / turn - 1d, run.Pressure)) : None;
        })).OrderBy(static met => double.Abs(met.Eccentricity))).Head;

    private Seq<(BedPressure Pressure, Seq<Complex> Points)> Traced()
        => toSeq(Beds.Zip(Beds.Tail, static (first, last) =>
                first.Pressure.CompareTo(last.Pressure) >= 0 ? first.Pressure : last.Pressure)
            .Zip(Line.Paths, static (pressure, points) => (Pressure: pressure, Points: points))
            .GroupAdjacent(static span => span.Pressure))
            .Map(run => (run.Key, (run.First().Points + toSeq(run.Skip(1)).Bind(static span => span.Points.Tail)).Strict())).Strict();

    private Seq<StoneThird> MiddleThirds(RingSection section) {
        double third = (double)ThrustBand.MiddleThird;
        return section.Stones.Zip(section.Spans).Map((stone, index) => {
            (double from, double to) = stone.Second;
            Seq<Joint> cuts = stone.First.Beds[0].Cons(ProfileLine.Sampling(from, to, section.Shape.Profile.Bedding).Tail.Init
                .Map(at => section.Through(index, at))).Add(stone.First.Beds[1]).Strict();
            double center = (from + to) / 2d;
            BedPressure left = Beds[index].Pressure;
            BedPressure right = Beds[index + 1].Pressure;
            return new StoneThird(left.CompareTo(right) >= 0 ? left : right, double.Min(center, 2d - center),
                cuts.Map(cut => cut.At(-third)).Strict(), cuts.Map(cut => cut.At(third)).Strict());
        }).Strict();
    }
}
