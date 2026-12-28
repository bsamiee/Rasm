using System.ComponentModel;
using System.Numerics;
using System.Text.Json.Serialization;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using MathNet.Numerics;
using SuperLinq;

namespace Rasm.Masonry.Arches;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct RiseLimit(double Rise, Option<MasonryReason> Refusal = default) {
    public static implicit operator RiseLimit(double rise) => new(rise);
}

public sealed record RiseRange(RiseLimit Low, RiseLimit High) {
    public Seq<ArchName> Proportions { get; init; }

    public bool Varies => Low.Rise < High.Rise;

    public bool Holds(double rise) => Low.Rise <= rise && rise <= High.Rise;

    public double Nearest(double rise) => double.Clamp(rise, Low.Rise, High.Rise);
}

public sealed record ArchShape {
    public const int MaximumLobes = 4096;

    private static readonly ICache<(ArchType Type, ArchCrown Crown, int Lobes, double Rise), ArchProfile> s_profiles =
        new ConcurrentLruBuilder<(ArchType Type, ArchCrown Crown, int Lobes, double Rise), ArchProfile>().WithCapacity(128).WithAtomicGetOrAdd().Build();

    private static readonly ICache<(ArchType Type, ArchCrown Crown, int Lobes, double Low, double High, Seq<double> Proportions), Seq<(double Rise, Complex Center)>> s_loci =
        new ConcurrentLruBuilder<(ArchType Type, ArchCrown Crown, int Lobes, double Low, double High, Seq<double> Proportions), Seq<(double Rise, Complex Center)>>()
            .WithCapacity(64).WithAtomicGetOrAdd().Build();

    public ArchType Type { get; }
    public ArchCrown Crown { get; }
    public int Lobes { get; }
    public double Rise { get; }

    [JsonConstructor]
    private ArchShape(ArchType type, ArchCrown crown, int lobes, double rise) {
        double held = double.IsFinite(rise) ? rise : type.Start;
        Type = type;
        Crown = type.Crowns.Find(crown.Equals).IfNone(type.Crowns[0]);
        Lobes = type.Lobes.IsNone ? 1 : int.Clamp(lobes, 2, MaximumLobes);
        Rise = double.CopySign(type.Rises.Map(range => range.Nearest(double.Abs(held))).IfNone(() => ProfileAt(0d).Rise), held);
    }

    [Description("An arch as stated, turned over where the rise is below 0. Refused where its type has no such rise, crown or lobes")]
    public static Fin<ArchShape> Of(ArchType type, double rise, Option<ArchCrown> crown = default, Option<int> lobes = default) {
        ArchShape nearest = new(type, crown.IfNone(type.Crowns[0]), lobes.IfNone(type.Lobes.IfNone(1)), rise);
        double height = double.Abs(rise);
        return from risen in Fault.Unless(double.IsFinite(rise), MasonryReason.RiseMissing, rise)
               from crowned in Fault.Unless(crown.ForAll(nearest.Crown.Equals), MasonryReason.CrownFixed, crown)
               from lobed in Fault.Unless(lobes.ForAll(nearest.Lobes.Equals),
                   type.Lobes.IsNone ? MasonryReason.LobesFixed : lobes.Exists(static count => count < 2) ? MasonryReason.LobesFew : MasonryReason.LobesMany, lobes)
               from reached in Fault.Unless(double.Abs(height - double.Abs(nearest.Rise)) <= ArchProfile.Tolerance,
                   type.Rises.Bind(range => (height < range.Low.Rise ? range.Low : range.High).Refusal).IfNone(MasonryReason.RiseFixed), rise)
               select nearest;
    }

    public static ArchShape First(ArchType type) => new(type, type.Crowns[0], type.Lobes.IfNone(1), type.Start);

    [JsonIgnore]
    public ArchProfile Profile => ProfileAt(Type.Rises.IsSome ? double.Abs(Rise) : 0d);

    private ArchProfile ProfileAt(double rise)
        => s_profiles.GetOrAdd((Type, Crown, Lobes, rise), static key => key.Type.Struck(key.Crown, key.Lobes, key.Rise));

    [Description("The same arch as another type, with the crown, lobes and rise that type can take. A rise given is brought to the nearest it can take")]
    public ArchShape Taking(ArchType type, Option<double> rise = default)
        => new(type, Crown, type.Lobes.Exists(_ => Lobes > 1) ? Lobes : type.Lobes.IfNone(1),
            rise.IfNone(() => double.CopySign(type.Rises.Exists(range => range.Holds(double.Abs(Rise))) ? double.Abs(Rise) : type.Start, Rise)));

    [Description("The arch of its family at that rise, or at the nearest the family reaches")]
    public ArchShape Risen(double rise) => new(Type.At(double.Abs(rise)), Crown, Lobes, rise);

    public ArchShape Oriented(double sign) => new(Type, Crown, Lobes, double.CopySign(Rise, sign));

    public ArchShape Crowned(ArchCrown crown) => new(Type, crown, Lobes, Rise);

    public ArchShape Lobed(int lobes) => new(Type, Crown, lobes, Rise);

    // --- [NAMES]

    [Description("Arches whose curve lies within a share of the span of this one, the nearest first. An arch set out here has become each one named, and a measured arch takes a wider share")]
    public Seq<(ArchName Name, ArchShape Shape, double Apart)> Named(double within = ArchProfile.Tolerance)
        => toSeq(ArchName.All.Filter(row => double.Abs(row.Shape.Rise - double.Abs(Rise)) <= within)
            .Map(row => (row.Name, row.Shape, Apart: toSeq(Range(1, 16)).Map(step => Complex.Abs(row.Shape.Profile.Line.At(step / 16d) - Profile.Line.At(step / 16d))).Max(0d)))
            .Filter(row => row.Apart <= within).OrderBy(static row => row.Apart)).Strict();

    // --- [SETTING_OUT]

    private static bool OnAxis(Complex center) => double.Abs(center.Real) <= ArchProfile.Tolerance;

    private static Option<Complex> Visible(Option<Complex> center) => center.Filter(static at => at.Magnitude < 1.36);

    public Seq<Mark> Marks(Option<RingSection> section = default)
        => Type.HasSkewback ? Radial(section.IfNone(() => new RingSection(this, new ArchRing(0.1, 0.25) { Count = 1 }))) : Type.Marking(Profile);

    private static Seq<Mark> Radial(RingSection section)
        => section.Aim.Map(aim => section.Beds.Map<Mark>((along, joint) => new Mark.Trace(section.Inner(along), aim) {
            Minor = joint > 0 && joint < section.Ring.Count, Whole = true,
        }) + Seq<Mark>(
            new Mark.Point(aim) { Subject = MarkSubject.JointAim, Whole = true },
            new Mark.Trace(ArchProfile.Foot, -ArchProfile.Foot) { Line = MarkLine.Guide, Whole = true },
            new Mark.Angle(-ArchProfile.Foot, double.Pi, double.Pi + section.Ring.Slope) { Whole = true })).IfNone([]);

    public (Seq<CompassStroke> Strokes, Option<(Complex From, Complex To)> Crown, bool Traced) Compass() {
        ArchProfile profile = Profile;
        return Type.HasSkewback ? ([], None, false) : (profile switch {
            { Arcs: [] } => [],
            { Foiled: true } => profile.Line.Arcs.Map(static (arc, index) => new CompassStroke(arc) { FrontEnds = index is 0 ? Seq(arc.Start) : [] }).Strict()
                + profile.Arcs.Map(static arc => new CompassStroke(arc) { Enclosing = true }).Strict(),
            _ => profile.Arcs.Map((arc, index) => new CompassStroke(arc) {
                FrontEnds = Seq(arc.End, arc.Start),
                BackEnds = (OnAxis(arc.Center) && index == profile.Arcs.Count - 1, profile.Arcs.Count) switch {
                    (true, 1) => [],
                    (true, _) => Seq(arc.Start),
                    _ => Seq(arc.End, arc.Start),
                },
            }).Strict(),
        },
        profile.Line is ProfileLine.Struck { TangentEnd.IsSome: true, Half.End: var shoulder } ? Some((shoulder, -Complex.Conjugate(shoulder))) : None,
        profile.Arcs.IsEmpty);
    }

    public Seq<(double Rise, Complex Center)> Centers(RiseRange range) {
        double rise = double.Abs(Rise);
        return !Profile.Foiled && !Type.HasSkewback && range.Holds(rise)
            ? Visible(Type.Pin(rise, () => Profile)).Map(live => Locus(range, rise, live)).IfNone([])
            : [];
    }

    private Seq<(double Rise, Complex Center)> Locus(RiseRange range, double rise, Complex live) {
        double reach = double.Min(range.High.Rise, double.Max(2d, double.Ceiling(rise) + 1d));
        Seq<(double Rise, Complex Center)> locus = s_loci.GetOrAdd(
            (Type, Crown, Lobes, range.Low.Rise, reach, range.Proportions.Map(static mark => mark.Rise).Strict()),
            static key => toSeq(Generate.LinearSpaced(81, key.Low, key.High).Concat(key.Proportions)
                    .Where(at => at >= key.Low && at <= key.High).Distinct().Order())
                .Choose(at => {
                    ArchType type = key.Type.At(at);
                    return Visible(type.Pin(at, () => type.Struck(key.Crown, key.Lobes, at))).Map(center => (at, center));
                }).Strict());
        Seq<Seq<(double Rise, Complex Center)>> runs = toSeq(locus.Filter(sample => sample.Rise != rise).Add((rise, live))
            .OrderBy(static sample => sample.Rise).GroupAdjacent(static sample => OnAxis(sample.Center))
            .Select(static run => toSeq(run).Strict())).Strict();
        return runs.Map(static (run, index) => (Run: run, Index: index))
            .Find(row => row.Run.Exists(sample => sample.Rise == rise))
            .Map(row => OnAxis(row.Run[0].Center)
                ? row.Run
                : (row.Index > 0 ? runs[row.Index - 1].Last.ToSeq() : []) + row.Run + (row.Index + 1 < runs.Count ? runs[row.Index + 1].Head.ToSeq() : []))
            .IfNone([]);
    }
}
