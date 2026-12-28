using System.Numerics;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using MathNet.Numerics;
using Rasm.Geometry.Curves;
using SuperLinq;

namespace Rasm.Masonry.Arches;

// --- [TYPES] ---------------------------------------------------------------------------

public enum MarkLine {
    Struck,
    Guide,
    Extension,
    Chain,
}

public closed record Mark {
    public sealed record Trace(params Seq<Complex> Through) : Mark {
        public Option<double> Length { get; init; } = Through is [var from, var to] ? Some(Complex.Abs(to - from)) : None;
    }

    public sealed record Point(Complex At) : Mark;

    public sealed record Measure(Complex From, Complex To) : Mark {
        public int Side { get; init; }
    }

    public sealed record Angle(Complex At, double From, double To) : Mark;

    public Option<string> Caption { get; init; }
    public MarkLine Line { get; init; }
    public bool Minor { get; init; }
    public bool Whole { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SettingOut {
    private const double CompassReach = 10d;

    private static readonly ICache<(ArchType Type, ArchCrown Crown, int Lobes, double Low, double High, Seq<double> Proportions),
        Seq<(double Rise, Complex Center)>> s_loci = new ConcurrentLruBuilder<
            (ArchType Type, ArchCrown Crown, int Lobes, double Low, double High, Seq<double> Proportions), Seq<(double Rise, Complex Center)>>()
        .WithCapacity(64).WithAtomicGetOrAdd().Build();

    public static bool Reaches(double radius) => radius <= CompassReach;

    private static bool OnAxis(Complex center) => double.Abs(center.Real) <= ArchProfile.Tolerance;

    // --- [MARKS]

    internal static Seq<Complex> Arc(PlanarCircle circle, double from, double to)
        => toSeq(Generate.LinearSpacedMap(49, from, to, angle => circle.Center + Complex.FromPolarCoordinates(circle.Radius, angle)));

    internal static Mark Opening(CircularArc arc) {
        (double middle, double half) = ((arc.End - arc.Center).Phase, double.Abs(arc.Sweep));
        return new Mark.Angle(arc.Center, middle - half, middle + half) { Whole = true };
    }

    internal static Seq<Mark> Horseshoe(PlanarCircle circle, bool pointed = false) {
        double fall = double.Asin(double.Clamp(circle.Center.Imaginary / circle.Radius, -1d, 1d));
        return [
            .. !pointed || circle.Center.Imaginary > ArchProfile.Tolerance ? Seq<Mark>(new Mark.Trace(pointed
                ? Arc(circle, double.Pi, double.Pi + fall) : Arc(circle, -fall, fall - double.Pi)) { Line = MarkLine.Extension, Whole = !pointed }) : [],
            new Mark.Trace(circle.Center - circle.Radius, -Complex.Conjugate(circle.Center) + circle.Radius) { Line = MarkLine.Guide, Whole = true },
            .. Returned(circle),
        ];
    }

    internal static Seq<Mark> Returned(PlanarCircle circle)
        => [new Mark.Measure(-ArchProfile.Foot, new(-ArchProfile.Foot.Real, circle.Center.Imaginary)) { Caption = "Returns", Side = 1, Whole = true }];

    internal static Seq<Mark> Offset(CircularArc arc, string caption) {
        double foot = -ArchProfile.Foot.Real;
        double center = arc.Center.Real;
        bool near = Reaches(arc.Radius);
        double reach = near ? double.Max(foot, center) : foot;
        return [
            new Mark.Trace(-reach, reach) { Line = MarkLine.Guide, Whole = true },
            .. near
                ? Seq<Mark>(new Mark.Measure(double.Min(foot, center), reach) { Caption = caption, Side = -1, Whole = true })
                : [],
        ];
    }

    internal static Seq<Mark> TurnedOver(ArchProfile profile)
        => profile.Arcs is [var haunch, var crown, ..] ? [
            new Mark.Trace(ArchProfile.Foot, crown.End) { Line = MarkLine.Guide },
            new Mark.Point(haunch.End) { Caption = "Turns over" },
            new Mark.Angle(haunch.Center, double.Pi, (haunch.End - haunch.Center).Phase),
            new Mark.Trace(crown.Center, crown.End) { Line = MarkLine.Extension },
        ] : [];

    internal static Seq<Mark> LaidOff(ArchProfile profile) {
        Complex crown = new(0d, profile.Rise);
        Complex along = (ArchProfile.Foot - crown) / Complex.Abs(ArchProfile.Foot - crown);
        (Complex laid, Complex corner) = (crown + along * (0.5 - profile.Rise), 0.03 * along);
        Complex middle = (ArchProfile.Foot + laid) / 2d;
        return [
            new Mark.Trace(ArchProfile.Foot, crown) { Line = MarkLine.Guide },
            new Mark.Measure(crown, laid) { Caption = "Difference" },
            new Mark.Trace(middle + corner, middle + corner * new Complex(1d, 1d), middle + corner * Complex.ImaginaryOne),
        ];
    }

    internal static Seq<Mark> FoilCircle(ArchProfile profile, Option<double> sweep = default)
        => profile.FoilCenters.Map<Mark>(centers => new Mark.Trace(Arc(centers, double.Pi,
            double.Pi - sweep.IfNone(() => centers.Center.Real is 0d ? double.Pi / 2d : double.Pi / 3d))) {
            Line = MarkLine.Extension, Caption = "Centers on one circle", Whole = sweep.IsSome,
        }).ToSeq();

    internal static Seq<Mark> Chain(ArchProfile profile)
        => [new Mark.Trace(profile.Line.Sampled().Map(Complex.Conjugate).Strict())
            { Line = MarkLine.Chain, Caption = "Chain", Length = 2d * profile.Line.Length, Whole = true }];

    internal static Seq<Mark> Strings(ArchProfile profile) {
        Complex tip = new(0d, 2d * profile.Rise);
        return toSeq(Range(1, 3)).Map<Mark>(quarter => new Mark.Trace(
            ArchProfile.Foot + (tip - ArchProfile.Foot) * (quarter / 4d), tip + (-ArchProfile.Foot - tip) * (quarter / 4d)) { Minor = true, Whole = true })
            + Seq<Mark>(
                new Mark.Trace(ArchProfile.Foot, tip) { Line = MarkLine.Guide },
                new Mark.Point(tip) { Caption = "Twice the rise", Whole = true },
                new Mark.Point(Focus(profile.Rise)) { Caption = "Focus", Whole = true });
    }

    internal static Seq<Mark> Pins(ArchProfile profile) {
        Complex pin = Pin(profile.Rise);
        Complex held = profile.Line.At(0.4);
        return [
            new Mark.Trace(-pin, held) { Whole = true },
            new Mark.Trace(held, pin) { Caption = "String", Length = 2d * double.Max(0.5, profile.Rise), Whole = true },
            new Mark.Point(-pin) { Caption = "Pin", Whole = true },
            new Mark.Point(pin) { Caption = "Pin", Whole = true },
            new Mark.Point(held) { Whole = true },
        ];
    }

    // --- [CENTERS]

    internal static Complex Focus(double rise) => new(0d, rise - 1d / (16d * rise));

    internal static Complex Pin(double rise) => Complex.Sqrt(0.25 - rise * rise);

    private static Option<Complex> Visible(Option<Complex> center) => center.Filter(static at => at.Magnitude < 1.36);

    public static Seq<(double Rise, Complex Center)> Centers(ArchShape shape, RiseRange range) {
        double rise = double.Abs(shape.Rise);
        return !shape.Profile.Foiled && !shape.Type.HasSkewback && range.Holds(rise)
            ? Visible(shape.Type.Pin(rise, () => shape.Profile)).Map(live => Locus(shape, range, rise, live)).IfNone([])
            : [];
    }

    private static Seq<(double Rise, Complex Center)> Locus(ArchShape shape, RiseRange range, double rise, Complex live) {
        double reach = double.Min(range.High.Rise, double.Max(2d, double.Ceiling(rise) + 1d));
        Seq<(double Rise, Complex Center)> locus = s_loci.GetOrAdd(
            (shape.Type, shape.Crown, shape.Lobes, range.Low.Rise, reach, range.Proportions.Map(static mark => mark.Rise).Strict()),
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

    // --- [GUIDES]

    public static Seq<Mark> Marks(ArchShape shape, Option<RingSection> section)
        => shape.Type.HasSkewback ? Radial(section.IfNone(() => new RingSection(shape, new ArchRing(0.1, 0.25) { Count = 1 }))) : shape.Type.Marking(shape.Profile);

    private static Seq<Mark> Radial(RingSection section)
        => section.Aim.Map(aim => section.Beds.Map<Mark>((along, joint) => new Mark.Trace(section.Inner(along), aim) {
            Minor = joint > 0 && joint < section.Ring.Count, Whole = true,
        }) + Seq<Mark>(
            new Mark.Point(aim) { Caption = "Every joint aims here", Whole = true },
            new Mark.Trace(ArchProfile.Foot, -ArchProfile.Foot) { Line = MarkLine.Guide, Whole = true },
            new Mark.Angle(-ArchProfile.Foot, double.Pi, double.Pi + section.Ring.Slope) { Whole = true })).IfNone([]);

    public static (
        Seq<(CircularArc Arc, bool Enclosing, Seq<Complex> FrontEnds, Seq<Complex> BackEnds)> Arcs,
        Option<(Complex From, Complex To)> Crown,
        bool Traced) Compass(ArchShape shape) {
        ArchProfile profile = shape.Profile;
        return shape.Type.HasSkewback ? ([], None, false) : (profile switch {
            { Arcs: [] } => [],
            { Foiled: true } =>
                profile.Line.Arcs.Map(static (arc, index) => (arc, false, index is 0 ? Seq(arc.Start) : [], Seq<Complex>())).Strict()
                + profile.Arcs.Map(static arc => (arc, true, Seq<Complex>(), Seq<Complex>())).Strict(),
            _ => profile.Arcs.Map((arc, index) => (arc, false, Seq(arc.End, arc.Start),
                (OnAxis(arc.Center) && index == profile.Arcs.Count - 1, profile.Arcs.Count) switch {
                    (true, 1) => Seq<Complex>(),
                    (true, _) => Seq(arc.Start),
                    _ => Seq(arc.End, arc.Start),
                })).Strict(),
        },
        profile.Line is ProfileLine.Struck { TangentEnd.IsSome: true, Half.End: var shoulder }
            ? Some((shoulder, -Complex.Conjugate(shoulder)))
            : None,
        profile.Arcs.IsEmpty);
    }

    public static Seq<(Complex At, Complex Foot)> JointCenters(RingSection section) {
        ArchProfile profile = section.Shape.Profile;
        return section.Beds.Tail.Init.Choose(along =>
            (section.Aim
            || section.Center(along)
                .Filter(center => Reaches(profile.Arcs[center.Arc].Radius) && !(profile.Pointed && double.Abs(along - 1d) <= ArchProfile.Tolerance))
                .Map(static center => center.At))
            .Map(aim => (aim, section.Inner(along)))).Strict();
    }
}
