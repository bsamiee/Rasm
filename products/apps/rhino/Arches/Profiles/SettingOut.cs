using System.Numerics;
using Arches.Masonry;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using MathNet.Numerics;
using Rasm.Geometry;
using Rasm.Presentation.Editing.Quantities;
using SuperLinq;

namespace Arches.Profiles;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record Mark {
    public static (double On, double Off) Drawn { get; } = (5d, 4d);
    public static (double On, double Off) RunOn { get; } = (2d, 4d);

    public Option<string> Caption { get; init; }
    public Option<(double On, double Off)> Dash { get; init; }
    public double Width { get; init; } = 1.1d;
    public Option<double> Opacity { get; init; }
    public bool Whole { get; init; }

    public sealed record Trace(params Seq<Complex> Through) : Mark {
        public Option<double> Length { get; init; } = Through is [var from, var to] ? Some(Complex.Abs(to - from)) : None;
    }

    public sealed record Point(Complex At) : Mark;

    public sealed record Measure(Complex From, Complex To) : Mark {
        public double Away { get; init; }
    }

    public sealed record Angle(Complex At, double From, double To) : Mark;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SettingOut {

    // --- [TURNS]

    public static bool Near(double radius) => radius <= 10d;

    public static bool Axis(Complex center) => double.Abs(center.Real) <= ArchProfile.Tolerance;

    public static Complex Reflect(Complex at, double side) => new(side * at.Real, at.Imaginary);

    public static Seq<Complex> Arc(PlanarCircle circle, double from, double to)
        => toSeq(Generate.LinearSpaced(49, from, to)).Map(angle => circle.Center + Complex.FromPolarCoordinates(circle.Radius, angle)).Strict();

    public static Mark Opening(CircularArc arc) {
        (double middle, double half) = ((arc.End - arc.Center).Phase, double.Abs(arc.Sweep));
        return new Mark.Angle(arc.Center, middle - half, middle + half) { Whole = true };
    }

    // --- [HORSESHOES]

    public static Seq<Mark> Rest(PlanarCircle circle)
        => [
            new Mark.Trace(Arc(circle, -Fallen(circle), Fallen(circle) - double.Pi)) { Dash = Mark.RunOn, Whole = true },
            Widest(circle),
            .. Returned(circle),
        ];

    public static Seq<Mark> Returning(PlanarCircle circle)
        => [
            .. circle.Center.Imaginary > ArchProfile.Tolerance
                ? Seq<Mark>(new Mark.Trace(Arc(circle, double.Pi, double.Pi + Fallen(circle))) { Dash = Mark.RunOn })
                : [],
            Widest(circle),
            .. Returned(circle),
        ];

    private static double Fallen(PlanarCircle circle) => double.Asin(double.Clamp(circle.Center.Imaginary / circle.Radius, -1d, 1d));

    public static Seq<Mark> Returned(PlanarCircle circle) => [new Mark.Measure(-Strokes.Foot, new(0.5, circle.Center.Imaginary)) { Caption = "Returns", Away = 18d, Whole = true }];

    private static Mark.Trace Widest(PlanarCircle circle) => new(circle.Center - circle.Radius, -Complex.Conjugate(circle.Center) + circle.Radius) { Dash = Mark.Drawn, Whole = true };

    // --- [GOTHIC]

    public static Seq<Mark> Offset(CircularArc arc, string caption) {
        double foot = -Strokes.Foot.Real;
        double center = arc.Center.Real;
        bool near = Near(arc.Radius);
        double reach = near ? double.Max(foot, center) : foot;
        return [
            new Mark.Trace(-reach, reach) { Dash = Mark.Drawn, Whole = true },
            .. near
                ? Seq<Mark>(new Mark.Measure(double.Min(foot, center), reach) { Caption = caption, Away = -18d, Whole = true })
                : [],
        ];
    }

    // --- [OGEES]

    public static Seq<Mark> TurnedOver(ArchProfile profile)
        => profile.Arcs is [var haunch, var crown, ..] ? [
            new Mark.Trace(Strokes.Foot, crown.End) { Dash = Mark.Drawn },
            new Mark.Point(haunch.End) { Caption = "Turns over" },
            new Mark.Angle(haunch.Center, double.Pi, (haunch.End - haunch.Center).Phase),
            new Mark.Trace(crown.Center, crown.End) { Dash = Mark.RunOn },
        ] : [];

    // --- [THREE_CENTERED]

    public static Seq<Mark> LaidOff(ArchProfile profile) {
        Complex crown = new(0d, profile.Rise);
        Complex along = (Strokes.Foot - crown) / Complex.Abs(Strokes.Foot - crown);
        (Complex laid, Complex corner) = (crown + along * (0.5 - profile.Rise), 0.03 * along);
        Complex middle = (Strokes.Foot + laid) / 2d;
        return [
            new Mark.Trace(Strokes.Foot, crown) { Dash = Mark.Drawn },
            new Mark.Measure(crown, laid) { Caption = "Difference" },
            new Mark.Trace(middle + corner, middle + corner * new Complex(1d, 1d), middle + corner * Complex.ImaginaryOne),
        ];
    }

    // --- [FOILS]

    public static Seq<Mark> Wheel(ArchProfile profile, Option<double> sweep = default)
        => profile.Wheel.Map<Mark>(wheel => new Mark.Trace(Arc(wheel, double.Pi,
            double.Pi - sweep.IfNone(() => wheel.Center.Real is 0d ? double.Pi / 2d : double.Pi / 3d))) {
            Dash = Mark.RunOn, Caption = "Centers on one circle", Whole = sweep.IsSome,
        }).ToSeq();

    // --- [CURVES]

    public static Seq<Mark> Chain(ArchProfile profile)
        => [new Mark.Trace(profile.Line.Sampled().Map(Complex.Conjugate).Strict())
            { Dash = (0.1d, 4.5d), Width = 2.4d, Caption = "Chain", Length = 2d * profile.Line.Length, Whole = true }];

    public static Seq<Mark> Strings(ArchProfile profile) {
        Complex tip = new(0d, 2d * profile.Rise);
        return toSeq(Range(1, 3)).Map<Mark>(quarter => new Mark.Trace(
            Strokes.Foot + (tip - Strokes.Foot) * (quarter / 4d), tip + (-Strokes.Foot - tip) * (quarter / 4d)) { Opacity = 0.34d, Whole = true })
            + Seq<Mark>(
                new Mark.Trace(Strokes.Foot, tip) { Dash = Mark.Drawn },
                new Mark.Point(tip) { Caption = "Twice the rise", Whole = true },
                new Mark.Point(Focus(profile.Rise)) { Caption = "Focus", Whole = true });
    }

    public static Seq<Mark> Pins(ArchProfile profile) {
        Complex pin = Pin(profile.Rise);
        Complex held = profile.Line.At(0.4);
        return [
            new Mark.Trace(-pin, held) { Width = 1.4d, Whole = true },
            new Mark.Trace(held, pin) { Width = 1.4d, Caption = "String", Length = 2d * double.Max(0.5, profile.Rise), Whole = true },
            new Mark.Point(-pin) { Caption = "Pin", Whole = true },
            new Mark.Point(pin) { Caption = "Pin", Whole = true },
            new Mark.Point(held) { Whole = true },
        ];
    }

    // --- [LOCI]

    private static readonly ICache<(ArchType Type, ArchCrown Crown, int Lobes, double Low, double High, Seq<double> Landmarks),
        Seq<(double Rise, Complex Center)>> s_loci = new ConcurrentLruBuilder<
            (ArchType Type, ArchCrown Crown, int Lobes, double Low, double High, Seq<double> Landmarks), Seq<(double Rise, Complex Center)>>()
        .WithCapacity(64).WithAtomicGetOrAdd().Build();

    private static Option<Complex> Visible(Option<Complex> center) => center.Filter(static at => at.Magnitude < 1.36);

    public static Seq<(double Rise, Complex Center)> Centers(ArchShape shape, Scale range) {
        double rise = double.Abs(shape.Rise);
        return !shape.Profile.Foiled && shape.Type.Focus.IsNone && rise >= range.Low.At && rise <= range.High.At
            ? Visible(shape.Type.Pin(rise, () => shape.Profile)).Map(live => Locus(shape, range, rise, live)).IfNone([])
            : [];
    }

    private static Seq<(double Rise, Complex Center)> Locus(ArchShape shape, Scale range, double rise, Complex live) {
        double reach = double.Min(range.High.At, double.Max(2d, double.Ceiling(rise) + 1d));
        Seq<(double Rise, Complex Center)> locus = s_loci.GetOrAdd(
            (shape.Type, shape.Crown, shape.Lobes, range.Low.At, reach, range.Landmarks.Map(static mark => mark.At).Strict()),
            static key => toSeq(Generate.LinearSpaced(81, key.Low, key.High).Concat(key.Landmarks)
                    .Where(at => at >= key.Low && at <= key.High).Distinct().Order())
                .Choose(at => {
                    ArchType type = key.Type.At(at);
                    return Visible(type.Pin(at, () => type.Struck(key.Crown, key.Lobes, at))).Map(center => (at, center));
                }).Strict());
        Seq<Seq<(double Rise, Complex Center)>> runs = toSeq(locus.Filter(sample => sample.Rise != rise).Add((rise, live))
            .OrderBy(static sample => sample.Rise).GroupAdjacent(static sample => Axis(sample.Center))
            .Select(static run => toSeq(run).Strict())).Strict();
        return runs.Map(static (run, index) => (Run: run, Index: index))
            .Find(row => row.Run.Exists(sample => sample.Rise == rise))
            .Map(row => Axis(row.Run[0].Center)
                ? row.Run
                : (row.Index > 0 ? runs[row.Index - 1].Last.ToSeq() : []) + row.Run + (row.Index + 1 < runs.Count ? runs[row.Index + 1].Head.ToSeq() : []))
            .IfNone([]);
    }

    public static Complex Focus(double rise) => new(0d, rise - 1d / (16d * rise));

    public static Complex Pin(double rise) => Complex.Sqrt(0.25 - rise * rise);

    // --- [GUIDES]

    public static Seq<Mark> Marks(Arch arch) {
        return arch.Shape.Type.Focus.IsSome ? RadialStones()
            : arch.Shape.Type.Construction(arch.Shape.Profile);

        Seq<Mark> RadialStones() {
            RingSection section = arch.Section.IfNone(() => new RingSection(arch.Shape, ArchRing.Shares(arch.Shape) with { Count = 1 }));
            return section.Aim.Map(aim =>
                section.Beds.Map<Mark>((along, joint) => new Mark.Trace(section.Inner(along), aim) {
                    Opacity = joint > 0 && joint < section.Ring.Count ? Some(0.34d) : None, Whole = true,
                })
                + Seq<Mark>(
                    new Mark.Point(aim) { Caption = "Every joint aims here", Whole = true },
                    new Mark.Trace(Strokes.Foot, -Strokes.Foot) { Dash = Mark.Drawn, Whole = true },
                    new Mark.Angle(-Strokes.Foot, double.Pi, double.Pi + section.Ring.Slope) { Whole = true })).IfNone([]);
        }
    }

    public static (
        Seq<(CircularArc Arc, bool Enclosing, Seq<Complex> FrontEnds, Seq<Complex> BackEnds)> Arcs,
        Option<(Complex From, Complex To)> Crown,
        bool Traced) Compass(Arch arch) {
        ArchProfile profile = arch.Shape.Profile;
        return arch.Shape.Type.Focus.IsSome ? ([], None, false) : (profile switch {
            { Arcs: [] } => [],
            { Foiled: true } =>
                profile.Line.Arcs.Map(static (arc, index) => (arc, false, index is 0 ? Seq(arc.Start) : [], Seq<Complex>())).Strict()
                + profile.Arcs.Map(static arc => (arc, true, Seq<Complex>(), Seq<Complex>())).Strict(),
            _ => profile.Arcs.Map((arc, index) => (arc, false, Seq(arc.End, arc.Start),
                (Axis(arc.Center) && index == profile.Arcs.Count - 1, profile.Arcs.Count) switch {
                    (true, 1) => Seq<Complex>(),
                    (true, _) => Seq(arc.Start),
                    _ => Seq(arc.End, arc.Start),
                })).Strict(),
        },
        profile.Line is ProfileLine.Struck { TangentEnd.IsSome: true, Half.End: var shoulder }
            ? Some((shoulder, Reflect(shoulder, -1d)))
            : None,
        profile.Arcs.IsEmpty);
    }

    public static Seq<(Complex Inner, Complex Outer)> Beds(RingSection section) => section.Beds.Tail.Init.Map(along => (section.Inner(along), section.Outer(along))).Strict();

    public static Seq<(Complex At, Complex Foot)> JointCenters(Arch arch, RingSection section) {
        ArchProfile profile = arch.Shape.Profile;
        return section.Beds.Tail.Init.Choose(along =>
            (section.Aim
            || section.Center(along)
                .Filter(center => Near(profile.Arcs[center.Arc].Radius) && !(profile.Pointed && double.Abs(along - 1d) <= ArchProfile.Tolerance))
                .Map(static center => center.At))
            .Map(aim => (aim, section.Inner(along)))).Strict();
    }

    public static Option<(Line Front, Line Back)> Footprint(Arch arch, bool outsideRing = false)
        => arch.Ring.Map(ring => {
            double span = arch.Length;
            Vector3d extension = outsideRing
                ? arch.Span.Frame.XAxis * arch.Section.Map(section => double.Max(0d, Strokes.Foot.Real - section.JambAt(-arch.Stilt / span).Real) * span).IfNone(0d)
                : Vector3d.Zero;
            Line front = new(arch.Span.Start - extension, arch.Span.End + extension);
            Transform deep = arch.Deep(ring.Depth, belowSpringing: true);
            return (front, new Line(deep * front.From, deep * front.To));
        });
}
