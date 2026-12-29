using System.Numerics;
using System.Text.Json.Serialization;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using MathNet.Numerics;
using SuperLinq;

namespace Rasm.Masonry;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RiseRange(double Low, double High) {
    public Option<MasonryReason> Below { get; init; }
    public Option<MasonryReason> Above { get; init; }
    public Seq<ArchName> Proportions { get; init; }

    public bool Varies => Low < High;

    public bool Holds(double rise) => Low <= rise && rise <= High;

    public double Nearest(double rise) => double.Clamp(rise, Low, High);
}

public sealed record ArchShape {
    public const int MaximumLobes = 4096;

    private static readonly ICache<(ArchType Type, ArchCrown Crown, int Lobes, double Rise, double Slope), ArchProfile> s_profiles =
        new ConcurrentLruBuilder<(ArchType Type, ArchCrown Crown, int Lobes, double Rise, double Slope), ArchProfile>().WithCapacity(128).WithAtomicGetOrAdd().Build();

    private static readonly ICache<(ArchType Type, ArchCrown Crown, int Lobes, RiseRange Range, int Intervals), Seq<(double Rise, Complex Center)>> s_loci =
        new ConcurrentLruBuilder<(ArchType Type, ArchCrown Crown, int Lobes, RiseRange Range, int Intervals), Seq<(double Rise, Complex Center)>>()
            .WithCapacity(64).WithAtomicGetOrAdd().Build();

    public ArchType Type { get; }
    public ArchCrown Crown { get; }
    public int Lobes { get; }
    public double Rise { get; }

    public double Slope { get; init; }

    [JsonConstructor]
    private ArchShape(ArchType type, ArchCrown crown, int lobes, double rise) {
        double held = double.IsFinite(rise) ? rise : type.Start;
        Type = type;
        Crown = type.Crowns.Find(crown.Equals).IfNone(type.Crowns[0]);
        Lobes = type.Lobes.IsNone ? 1 : int.Clamp(lobes, 2, MaximumLobes);
        Rise = double.CopySign(type.Rises.Map(range => range.Nearest(double.Abs(held))).IfNone(() => ProfileAt(0d).Rise), held);
    }

    public static Fin<ArchShape> Of(string name) => ArchName.Search(name).Head.Map(static found => found.Shape).ToFin(Fault.Of(MasonryReason.NameUnknown, name));

    public static Fin<ArchShape> Of(ArchType type, Option<double> rise = default, Option<ArchCrown> crown = default, Option<int> lobes = default, double slope = 0d) {
        (double stated, ArchCrown crowned, int count) = (rise.IfNone(type.Start), crown.IfNone(type.Crowns[0]), lobes.IfNone(type.Lobes.IfNone(1)));
        ArchShape nearest = new(type, crowned, count, stated) { Slope = slope };
        double height = double.Abs(stated);
        return from finite in Fault.Unless(double.IsFinite(stated), MasonryReason.RiseMissing, stated)
               from ramp in Fault.Unless(double.IsFinite(slope), MasonryReason.SlopeMissing, slope)
               from headed in Fault.Unless(nearest.Crown == crowned, MasonryReason.CrownFixed, crowned)
               from lobed in Fault.Unless(nearest.Lobes == count,
                   type.Lobes.IsNone ? MasonryReason.LobesFixed : count < 2 ? MasonryReason.LobesFew : MasonryReason.LobesMany, count)
               from reached in Fault.Unless(rise.IsNone || double.Abs(height - double.Abs(nearest.Rise)) <= ArchProfile.Tolerance,
                   type.Rises.Bind(range => height < range.Low ? range.Below : range.Above).IfNone(MasonryReason.RiseFixed), stated)
               select nearest;
    }

    public static ArchShape First(ArchType type) => new(type, type.Crowns[0], type.Lobes.IfNone(1), type.Start);

    [JsonIgnore]
    public ArchProfile Profile => ProfileAt(Type.Rises.IsSome ? double.Abs(Rise) : 0d);

    private ArchProfile ProfileAt(double rise)
        => s_profiles.GetOrAdd((Type, Crown, Lobes, rise, Slope), static key => key.Type.Struck(key.Crown, key.Lobes, key.Rise).Inclined(key.Slope));

    public ArchShape Taking(ArchType type, Option<double> rise = default)
        => new(type, Crown, type.Lobes.Exists(_ => Lobes > 1) ? Lobes : type.Lobes.IfNone(1),
            rise.IfNone(() => double.CopySign(type.Rises.Exists(range => range.Holds(double.Abs(Rise))) ? double.Abs(Rise) : type.Start, Rise))) { Slope = Slope };

    public ArchShape Risen(double rise) => new(Type.At(double.Abs(rise)), Crown, Lobes, rise) { Slope = Slope };

    public ArchShape Oriented(double sign) => new(Type, Crown, Lobes, double.CopySign(Rise, sign)) { Slope = Slope };

    public ArchShape Crowned(ArchCrown crown) => new(Type, crown, Lobes, Rise) { Slope = Slope };

    public ArchShape Lobed(int lobes) => new(Type, Crown, lobes, Rise) { Slope = Slope };

    // --- [NAMES]

    public Seq<(ArchName Name, ArchShape Shape, double Apart)> Named(double within = ArchProfile.Tolerance) {
        ProfileLine line = Profile.Line.Level;
        return toSeq(ArchName.All.Filter(row => double.Abs(row.Shape.Rise - double.Abs(Rise)) <= within)
            .Map(row => (row.Name, row.Shape, Apart: Apart(row.Shape.Profile.Line)))
            .Filter(row => row.Apart <= within).OrderBy(static row => row.Apart))
            .Map(row => (row.Name, Slope is 0d ? row.Shape : row.Shape with { Slope = Slope }, row.Apart)).Strict();

        double Apart(ProfileLine other) => ProfileLine.Sampling(0d, 1d, line, other)
            .FoldWhile(0d, (apart, at) => double.Max(apart, Complex.Abs(line.At(at) - other.At(at))), pair => pair.State <= within);
    }

    // --- [SETTING_OUT]

    private static bool OnAxis(Complex center) => double.Abs(center.Real) <= ArchProfile.Tolerance;

    public Seq<Mark> Marks(Option<RingSection> section = default) {
        ArchProfile profile = Profile;
        return Type.Aim(section.Map(static held => held.Ring.Slope).IfNone(ArchRing.DefaultSlope)).Map(aim => {
            Seq<Complex> beds = section.Map(static held => held.Beds.Map(held.Inner).Strict()).IfNone(() => [profile.Line.At(0d), profile.Line.At(2d)]);
            return beds.Map<Mark>((bed, joint) => new Mark.Trace(bed, aim) { Minor = joint > 0 && joint < beds.Count - 1, Whole = true }) + Seq<Mark>(
                new Mark.Point(aim) { Subject = MarkSubject.JointAim, Whole = true },
                new Mark.Trace(beds[0], beds[^1]) { Line = MarkLine.Guide, Whole = true },
                new Mark.Angle(beds[^1], double.Pi + double.Atan(Slope), double.Pi + (beds[^1] - aim).Phase) { Whole = true });
        }).IfNone(() => Slope is 0d ? Type.Marking(profile) : SettingOut.Ramp(profile));
    }

    public Seq<CompassStroke> Compass() {
        ArchProfile profile = Profile;
        return (profile.Foiled ? profile.Line.Arcs.Map(static (arc, index) => new CompassStroke(arc) { FrontEnds = index is 0 ? Seq(arc.Start) : [] })
                + profile.Arcs.Map(static arc => new CompassStroke(arc) { Enclosing = true })
            : profile.Arcs.Map((arc, index) => new CompassStroke(arc) {
                FrontEnds = Seq(arc.End, arc.Start),
                BackEnds = (OnAxis(arc.Center) && index == profile.Arcs.Count - 1, profile.Arcs.Count) switch {
                    (true, 1) => [],
                    (true, _) => Seq(arc.Start),
                    _ => Seq(arc.End, arc.Start),
                },
            })).Strict();
    }

    public Seq<(double Rise, Complex Center)> Centers(RiseRange range, double reach = 1.36, int intervals = 80) {
        double rise = double.Abs(Rise);
        return Slope is 0d && !Profile.Foiled && !Type.HasSkewback && range.Holds(rise)
            ? Type.Pin(rise, () => Profile).Filter(at => at.Magnitude < reach).Map(live => Locus(range, rise, live, reach, intervals)).IfNone([])
            : [];
    }

    private Seq<(double Rise, Complex Center)> Locus(RiseRange range, double rise, Complex live, double reach, int intervals) {
        double high = double.Min(range.High, double.Max(2d, double.Ceiling(rise) + 1d));
        Seq<(double Rise, Complex Center)> locus = s_loci.GetOrAdd(
            (Type, Crown, Lobes, range with { High = high }, intervals),
            static key => toSeq(Generate.LinearSpaced(key.Intervals + 1, key.Range.Low, key.Range.High).Concat(key.Range.Proportions.Map(static name => name.Rise))
                    .Where(key.Range.Holds).Distinct().Order())
                .Choose(at => {
                    ArchType type = key.Type.At(at);
                    return type.Pin(at, () => type.Struck(key.Crown, key.Lobes, at)).Map(center => (at, center));
                }).Strict());
        Seq<Seq<(double Rise, Complex Center)>> runs = toSeq(locus.Filter(sample => sample.Rise != rise && sample.Center.Magnitude < reach).Add((rise, live))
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
