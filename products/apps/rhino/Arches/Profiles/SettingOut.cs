using System.Numerics;
using Arches.Masonry;
using MathNet.Numerics;
using Rasm.Geometry;

namespace Arches.Profiles;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record Mark {
    public static (double On, double Off) Drawn { get; } = (5d, 4d);
    public static (double On, double Off) RunOn { get; } = (2d, 4d);

    public Option<int> Tone { get; init; }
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
        return new Mark.Angle(arc.Center, middle - half, middle + half) { Tone = 0, Whole = true };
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

    private static Mark.Trace Widest(PlanarCircle circle)
        => new(circle.Center - circle.Radius, -Complex.Conjugate(circle.Center) + circle.Radius) { Dash = Mark.Drawn, Whole = true };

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
            new Mark.Point(haunch.End) { Tone = 1, Caption = "Turns over" },
            new Mark.Angle(haunch.Center, double.Pi, (haunch.End - haunch.Center).Phase) { Tone = 0 },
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
            { Tone = 0, Dash = (0.1d, 4.5d), Width = 2.4d, Caption = "Chain", Length = 2d * profile.Line.Length, Whole = true }];

    public static Seq<Mark> Strings(ArchProfile profile) {
        Complex tip = new(0d, 2d * profile.Rise);
        return toSeq(Range(1, 3)).Map<Mark>(quarter => new Mark.Trace(
            Strokes.Foot + (tip - Strokes.Foot) * (quarter / 4d), tip + (-Strokes.Foot - tip) * (quarter / 4d)) { Tone = 0, Opacity = 0.34d, Whole = true })
            + Seq<Mark>(
                new Mark.Trace(Strokes.Foot, tip) { Tone = 0, Dash = Mark.Drawn },
                new Mark.Point(tip) { Caption = "Twice the rise", Whole = true },
                new Mark.Point(new(0d, profile.Rise - 1d / (16d * profile.Rise))) { Tone = 1, Caption = "Focus", Whole = true });
    }

    public static Seq<Mark> Pins(ArchProfile profile) {
        Complex pin = Complex.Sqrt(0.25 - profile.Rise * profile.Rise);
        Complex held = profile.Line.At(0.4);
        return [
            new Mark.Trace(-pin, held) { Tone = 0, Width = 1.4d, Whole = true },
            new Mark.Trace(held, pin) { Tone = 0, Width = 1.4d, Caption = "String", Length = 2d * double.Max(0.5, profile.Rise), Whole = true },
            new Mark.Point(-pin) { Tone = 0, Caption = "Pin", Whole = true },
            new Mark.Point(pin) { Tone = 0, Caption = "Pin", Whole = true },
            new Mark.Point(held) { Tone = 0, Whole = true },
        ];
    }

    // --- [GUIDES]

    public static Seq<Mark> Marks(Arch arch) {
        if (arch.Shape.Type.Focus.IsNone)
            return arch.Shape.Type.Construction(arch.Shape.Profile);

        RingSection section = arch.Section.IfNone(() => new RingSection(arch.Shape, ArchRing.Shares(arch.Shape) with { Count = 1 }));
        return section.Aim.Map(aim =>
            section.Beds.Map<Mark>((along, joint) => new Mark.Trace(section.Inner(along), aim) {
                Tone = 0, Opacity = joint > 0 && joint < section.Ring.Count ? Some(0.34d) : None, Whole = true,
            })
            + Seq<Mark>(
                new Mark.Point(aim) { Tone = 0, Caption = "Every joint aims here", Whole = true },
                new Mark.Trace(Strokes.Foot, -Strokes.Foot) { Dash = Mark.Drawn, Whole = true },
                new Mark.Angle(-Strokes.Foot, double.Pi, double.Pi + section.Ring.Slope) { Tone = 0, Whole = true })).IfNone([]);
    }

    public static (
        Seq<(CircularArc Arc, int Tone, bool Enclosing, Seq<Complex> FrontEnds, Seq<Complex> BackEnds)> Arcs,
        Option<(Complex From, Complex To)> Crown,
        bool Traced) Compass(Arch arch) {
        if (arch.Shape.Type.Focus.IsSome)
            return ([], None, false);

        ArchProfile profile = arch.Shape.Profile;
        return (profile switch {
            { Arcs: [] } => [],
            { Foiled: true } =>
                profile.Line.Arcs.Map(static (arc, index) => (arc, 0, false, index is 0 ? Seq(arc.Start) : [], Seq<Complex>())).Strict()
                + profile.Arcs.Map(static arc => (arc, 1, true, Seq<Complex>(), Seq<Complex>())).Strict(),
            _ => profile.Arcs.Map((arc, index) => (arc, index, false, Seq(arc.End, arc.Start),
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

    public static Seq<(Complex At, int Tone, Complex Foot)> JointCenters(Arch arch, RingSection section) {
        ArchProfile profile = arch.Shape.Profile;
        return section.Beds.Tail.Init.Choose(along =>
            (section.Aim.Map(static aim => (At: aim, Tone: 0))
            || section.Center(along)
                .Filter(center => Near(profile.Arcs[center.Arc].Radius) && !(profile.Pointed && double.Abs(along - 1d) <= ArchProfile.Tolerance))
                .Map(static center => (center.At, Tone: center.Arc)))
            .Map(aim => (aim.At, aim.Tone, section.Inner(along)))).Strict();
    }

    public static Option<(Line Front, Line Back)> Footprint(Arch arch)
        => arch.Ring.Map(ring => {
            Transform deep = arch.Deep(ring.Depth);
            Vector3d stilt = arch.Up * arch.Stilt;
            Line front = new(arch.Span.Start, arch.Span.End);
            Line back = new(deep * (front.From + stilt) - stilt, deep * (front.To + stilt) - stilt);
            return (front, back);
        });
}
