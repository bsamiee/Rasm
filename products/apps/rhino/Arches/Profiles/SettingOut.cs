using System.Globalization;
using System.Numerics;
using Arches.Masonry;
using MathNet.Numerics;
using Rasm.Geometry;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Wacton.Unicolour;

namespace Arches.Profiles;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class MarkDash {
    public static readonly MarkDash Solid = new(None);
    public static readonly MarkDash Drawn = new((5d, 4d));
    public static readonly MarkDash RunOn = new((2d, 4d));
    public static readonly MarkDash Beads = new((0.1d, 4.5d));

    public Option<(double On, double Off)> Pattern { get; }
}

internal closed record Mark {
    public Option<int> Tone { get; init; }
    public Option<string> Caption { get; init; }
    public MarkDash Dash { get; init; } = MarkDash.Solid;
    public Option<double> Width { get; init; }
    public bool Faint { get; init; }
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

    public static Seq<Complex> Arc(PlanarCircle circle, double from, double to)
        => toSeq(Generate.LinearSpaced(49, from, to)).Map(angle => circle.Center + Complex.FromPolarCoordinates(circle.Radius, angle)).Strict();

    public static Mark Opening(CircularArc arc) {
        (double middle, double half) = ((arc.End - arc.Center).Phase, double.Abs(arc.Sweep));
        return new Mark.Angle(arc.Center, middle - half, middle + half) { Tone = 0, Whole = true };
    }

    // --- [HORSESHOES]

    public static Seq<Mark> Rest(PlanarCircle circle)
        => [
            new Mark.Trace(Arc(circle, -Fallen(circle), Fallen(circle) - double.Pi)) { Dash = MarkDash.RunOn, Whole = true },
            Widest(circle),
            .. Returned(circle),
        ];

    public static Seq<Mark> Returning(PlanarCircle circle)
        => [
            new Mark.Trace(Arc(circle, double.Pi, double.Pi + Fallen(circle))) { Dash = MarkDash.RunOn },
            Widest(circle),
            .. Returned(circle),
        ];

    private static double Fallen(PlanarCircle circle) => double.Asin(circle.Center.Imaginary / circle.Radius);

    public static Seq<Mark> Returned(PlanarCircle circle) => [new Mark.Measure(-Strokes.Foot, new(0.5, circle.Center.Imaginary)) { Caption = "Returns", Away = 18d, Whole = true }];

    private static Mark Widest(PlanarCircle circle) => new Mark.Trace(circle.Center - circle.Radius, -Complex.Conjugate(circle.Center) + circle.Radius) { Dash = MarkDash.Drawn, Whole = true };

    // --- [GOTHIC]

    public static Seq<Mark> Offset(Complex center, string caption)
        => [
            new Mark.Trace(-double.Max(0.5, center.Real), double.Max(0.5, center.Real)) { Dash = MarkDash.Drawn, Whole = true },
            new Mark.Measure(double.Min(0.5, center.Real), double.Max(0.5, center.Real)) { Caption = caption, Away = -18d, Whole = true },
        ];

    // --- [OGEES]

    public static Seq<Mark> TurnedOver(ArchProfile profile)
        => profile.Arcs is [var haunch, var crown, ..] ? [
            new Mark.Trace(Strokes.Foot, crown.End) { Dash = MarkDash.Drawn },
            new Mark.Point(haunch.End) { Tone = 1, Caption = "Turns over" },
            new Mark.Angle(haunch.Center, double.Pi, (haunch.End - haunch.Center).Phase) { Tone = 0 },
            new Mark.Trace(crown.Center, crown.End) { Dash = MarkDash.RunOn },
        ] : [];

    // --- [THREE_CENTERED]

    public static Seq<Mark> LaidOff(ArchProfile profile) {
        Complex crown = new(0d, profile.Rise);
        Complex along = (Strokes.Foot - crown) / Complex.Abs(Strokes.Foot - crown);
        (Complex laid, Complex corner) = (crown + along * (0.5 - profile.Rise), 0.03 * along);
        Complex middle = (Strokes.Foot + laid) / 2d;
        return [
            new Mark.Trace(Strokes.Foot, crown) { Dash = MarkDash.Drawn },
            new Mark.Measure(crown, laid) { Caption = "Difference" },
            new Mark.Trace(middle + corner, middle + corner * new Complex(1d, 1d), middle + corner * Complex.ImaginaryOne),
        ];
    }

    // --- [FOILS]

    public static Seq<Mark> Wheel(ArchProfile profile, double sweep)
        => profile.Wheel.Map(wheel => (Mark)new Mark.Trace(Arc(wheel, double.Pi, double.Pi - sweep)) { Dash = MarkDash.RunOn, Caption = "Centers on one circle", Whole = true }).ToSeq();

    // --- [CURVES]

    public static Seq<Mark> Chain(ArchProfile profile)
        => [new Mark.Trace(profile.Line.Sampled().Map(Complex.Conjugate).Strict()) { Tone = 0, Dash = MarkDash.Beads, Width = 2.4d, Caption = "Chain", Length = 2d * profile.Line.Length, Whole = true }];

    public static Seq<Mark> Strings(ArchProfile profile) {
        Complex tip = new(0d, 2d * profile.Rise);
        return toSeq(Range(1, 3)).Map(quarter => (Mark)new Mark.Trace(Strokes.Foot + (tip - Strokes.Foot) * (quarter / 4d), tip + (-Strokes.Foot - tip) * (quarter / 4d)) { Tone = 0, Faint = true, Whole = true })
            + Seq<Mark>(
                new Mark.Trace(Strokes.Foot, tip) { Tone = 0, Dash = MarkDash.Drawn },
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

    // --- [FLAT]

    private static Seq<Mark> Aimed(RingSection section, Complex aim)
        => section.Beds.Map((along, joint) => (Mark)new Mark.Trace(section.Inner(along), aim) { Tone = 0, Faint = joint > 0 && joint < section.Ring.Count, Whole = true })
            + Seq<Mark>(
                new Mark.Point(aim) { Tone = 0, Caption = "Every joint aims here", Whole = true },
                new Mark.Trace(Strokes.Foot, -Strokes.Foot) { Dash = MarkDash.Drawn, Whole = true },
                new Mark.Angle(-Strokes.Foot, double.Pi, double.Pi + section.Ring.Slope) { Tone = 0, Whole = true });

    // --- [DRAWING]

    private static readonly Seq<WidgetStyle> s_tones = Seq((96d, 203d, 192d), (240d, 168d, 108d), (186d, 206d, 116d)).Map(static tone => Painted(new ColorBinding.Set(new Unicolour(ColourSpace.Rgb255, tone.Item1, tone.Item2, tone.Item3))));

    private static WidgetStyle Painted(ColorBinding color) {
        (WidgetPaint line, WidgetPaint text) = (color.With(new ColorModifier.Legible(new ThemeKey.Ground(), 3d)), color.With(new ColorModifier.Legible(new ThemeKey.Ground(), 4.5d)));
        return new WidgetStyle { Stroke = line, Fill = line, Ink = text, Reveal = WidgetReveal.Always };
    }

    private static readonly WidgetStyle s_ink = Painted(WidgetStyleSheet.Ink);

    private static WidgetStyle Toned(Option<int> tone) => tone.Map(static index => s_tones[index % s_tones.Count]).IfNone(s_ink);

    public static Widget Of(Arch arch) {
        RingSection section = arch.Section.IfNone(() => new RingSection(arch.Shape, ArchRing.Shares(arch.Shape) with { Count = 1 }));
        return section.Aim.Match(
            Some: aim => Monoid.combine(Aimed(section, aim).Map(mark => Marked(arch, mark))),
            None: () => Monoid.combine(arch.Shape.Type.Construction(arch.Shape.Profile).Map(mark => Marked(arch, mark))) + Struck(arch));
    }

    private static Widget Marked(Arch arch, Mark mark)
        => Sided(arch, mark, static at => at, captioned: true) + (mark.Whole ? Widget.Empty : Sided(arch, mark, static at => -Complex.Conjugate(at), captioned: false));

    private static Widget Sided(Arch arch, Mark mark, Func<Complex, Complex> half, bool captioned) {
        WidgetStyle style = Toned(mark.Tone).Combine(new WidgetStyle {
            Dash = mark.Dash.Pattern, Width = Some<Scalar>(mark.Width.IfNone(1.1d)), Opacity = Some<Scalar>((mark.Faint ? 0.34 : mark.Tone.IsSome ? 0.9 : 0.62) * (captioned ? 1d : 0.5)),
        });
        Func<Complex, ScalarPoint> placed = at => arch.At(half(at));
        return mark switch {
            Mark.Trace { Through: var through, Length: var length } => new WidgetPart(new Primitive.Path(through.Map(placed).Strict())) { Role = WidgetRole.Trace, Style = style }
                + (captioned ? mark.Caption.Map(caption => Said(mark, length.Map(held => Readout.Of($"{caption} {Readout.Length(held * arch.Length)}")).IfNone(caption), placed(through[through.Count / 2]), LabelPlace.Near)).IfNone(Widget.Empty) : Widget.Empty),
            Mark.Point { At: var at } => new WidgetPart(new Primitive.Path(placed(at))) { Role = WidgetRole.Modified, Style = style with { Extent = Some<Scalar>(2.6d) } }
                + (captioned ? mark.Caption.Map(caption => Said(mark, caption, placed(at), LabelPlace.Beside)).IfNone(Widget.Empty) : Widget.Empty),
            Mark.Measure { From: var from, To: var to, Away: var away } when Complex.Abs(to - from) > 0.004 => Measured(arch, mark, style, half(from), half(to), away, captioned),
            Mark.Measure => Widget.Empty,
            Mark.Angle { At: var at, From: var from, To: var to } => Opened(arch, mark, style, at, half, from, to, captioned),
        };
    }

    private static Widget Measured(Arch arch, Mark mark, WidgetStyle style, Complex from, Complex to, double away, bool captioned) {
        WidgetPart start = WidgetPart.Anchored(arch.At(from));
        Complex across = away * -Complex.ImaginaryOne * (to - from) / Complex.Abs(to - from);
        Func<Complex, ScalarPoint> moved = at => ((ScalarPoint)arch.At(at)).Offset(arch.Facing, across.Real * new Scalar.PointAt(start), across.Imaginary * new Scalar.PointAt(start));
        return start
            + new WidgetPart(new Primitive.Ruler(new Rail(new Primitive.Path(moved(from), moved(to)), 0d, 1d), []) { Labeled = false, Side = RulerSide.Both, Major = 4d }) { Role = WidgetRole.Trace, Style = style }
            + (captioned ? Said(mark, Readout.Of($"{mark.Caption.IfNone("")} {Readout.Length(Complex.Abs(to - from) * arch.Length)}"), moved((from + to) / 2d), LabelPlace.Near) : Widget.Empty);
    }

    private static Widget Opened(Arch arch, Mark mark, WidgetStyle style, Complex at, Func<Complex, Complex> half, double from, double to, bool captioned) {
        WidgetPart vertex = WidgetPart.Anchored(arch.At(half(at)));
        Scalar radius = (30d * new Scalar.PointAt(vertex)).Min(0.16 * arch.Length);
        Func<double, Scalar, ScalarPoint> on = (angle, reach) => ((ScalarPoint)arch.At(half(at))).Offset(arch.Facing, half(double.Cos(angle)).Real * reach, double.Sin(angle) * reach);
        return vertex
            + new WidgetPart(new Primitive.Path(toSeq(Generate.LinearSpaced(25, from, to)).Map(angle => on(angle, radius)).Strict())) { Role = WidgetRole.Trace, Style = style with { Width = Some<Scalar>(1.3d) } }
            + (captioned ? Said(mark, string.Create(CultureInfo.CurrentCulture, $"{double.RadiansToDegrees(double.Abs(to - from)):0}°"), on((from + to) / 2d, 1.75d * radius), LabelPlace.Near) : Widget.Empty);
    }

    // --- [STONES]

    private static readonly WidgetStyle s_bed = s_ink with { Width = Some<Scalar>(1.3d) };

    private static readonly WidgetStyle s_marked = new() { Opacity = Some<Scalar>(0.8d) };

    public static Widget Beds(Arch arch, RingSection section)
        => Monoid.combine(section.Beds.Tail.Init.Map(along => Lined(arch.At(section.Inner(along)), arch.At(section.Outer(along)), s_bed)));

    public static Widget Joints(Arch arch) => arch.Section.Map(section => Beds(arch, section).Styled(s_marked) + Centers(arch, section)).IfNone(Widget.Empty);

    private static Widget Centers(Arch arch, RingSection section) {
        Seq<(double Along, Complex At, int Tone)> aims = section.Beds.Tail.Init.Choose(along => Center(arch.Shape.Profile, section, along).Map(aim => (Along: along, aim.At, aim.Tone))).Strict();
        return Monoid.combine(aims.Map(aim => Lined(arch.At(section.Inner(aim.Along)), arch.At(aim.At), Toned(aim.Tone) with { Opacity = Some<Scalar>(0.3d) })))
            + Monoid.combine(toSeq(aims.DistinctBy(static aim => aim.At)).Map(aim => Crossed(arch.At(aim.At), Toned(aim.Tone) with { Width = Some<Scalar>(1.6d) })));
    }

    private static Option<(Complex At, int Tone)> Center(ArchProfile profile, RingSection section, double along)
        => section.Aim.Map(static aim => (At: aim, Tone: 0))
            || section.Center(along)
                .Filter(center => Near(profile.Arcs[center.Arc].Circle) && !(profile.Pointed && double.Abs(along - 1d) <= ArchProfile.Tolerance))
                .Map(static center => (center.At, Tone: center.Arc));

    public static Widget Plan(Arch arch)
        => arch.Ring.Map(ring => {
            (Point3d left, Point3d right, Vector3d along) = (arch.Span.Start, arch.Span.End, arch.Span.Frame.XAxis);
            (Point3d farLeft, Point3d farRight) = (left + arch.Inward * ring.Depth - along * (ring.Depth * double.Tan(ring.LeftJamb)), right + arch.Inward * ring.Depth + along * (ring.Depth * double.Tan(ring.RightJamb)));
            WidgetStyle jamb = s_ink with { Width = Some<Scalar>(1.2d), Opacity = Some<Scalar>(0.7d), Dash = MarkDash.Drawn.Pattern };
            return new WidgetPart(new Primitive.Path(left, right, farRight, farLeft) { Closed = true }) { Role = WidgetRole.Sweep, Style = new WidgetStyle { Width = Some<Scalar>(0d), Opacity = Some<Scalar>(0.5d), Reveal = WidgetReveal.Always } }
                + Across(left, right) + Across(farLeft, farRight) + Lined(left, farLeft, jamb) + Lined(right, farRight, jamb);
        }).IfNone(Widget.Empty);

    private static Widget Across(Point3d from, Point3d to)
        => Lined(from, to, s_ink with { Width = Some<Scalar>(1.2d), Opacity = Some<Scalar>(0.8d) })
            + new WidgetPart(new Primitive.Label(Readout.Length(from.DistanceTo(to)), new Line(from, to).PointAt(0.5)) { Places = LabelPlace.Near, Priority = 40, Most = 40d }) { Role = WidgetRole.Measure, Style = s_ink };

    private static Widget Lined(Point3d from, Point3d to, WidgetStyle style) => new WidgetPart(new Primitive.Path(from, to)) { Role = WidgetRole.Trace, Style = style };

    // --- [ARCS]

    private const double Farthest = 10d;

    private static readonly WidgetStyle s_struck = new() { Width = Some<Scalar>(2.4d) };

    private static readonly WidgetStyle s_enclosing = new() { Width = Some<Scalar>(1.2d), Dash = MarkDash.Drawn.Pattern, Opacity = Some<Scalar>(0.8d) };

    private static bool Near(PlanarCircle circle) => circle.Radius < Farthest;

    public static Widget Beside(Arch arch)
        => arch.Shape.Type.Family == ArchFamily.Flat ? Widget.Empty : Traced(arch, Toned(0) with { Width = Some<Scalar>(2d), Opacity = Some<Scalar>(0.7d) });

    private static Widget Traced(Arch arch, WidgetStyle style)
        => new WidgetPart(new Primitive.Path(arch.Shape.Profile.Line.Sampled().Map(at => (ScalarPoint)arch.At(at)).Strict())) { Role = WidgetRole.Trace, Style = style };

    private static Widget Struck(Arch arch)
        => arch.Shape.Profile switch {
            { Arcs: [] } => Traced(arch, Toned(0).Combine(s_struck)),
            { Foiled: true } profile => Centered(arch, profile.Line.Arcs, static _ => 0, s_struck, radii: 1) + Centered(arch, profile.Arcs, static _ => 1, s_enclosing, radii: 0),
            var profile => Centered(arch, profile.Arcs, static index => index, s_struck, radii: profile.Arcs.Count),
        };

    private static Widget Centered(Arch arch, Seq<CircularArc> arcs, Func<int, int> tone, WidgetStyle stroke, int radii)
        => Monoid.combine(arcs.Map((arc, index) => Monoid.combine(Seq(1d, -1d).Map(side => Arced(arch, arc, Toned(tone(index)), stroke, side, index < radii && Near(arc.Circle))))));

    private static Widget Arced(Arch arch, CircularArc arc, WidgetStyle style, WidgetStyle stroke, double side, bool radius) {
        Func<Complex, ScalarPoint> placed = at => arch.At(side > 0d ? at : -Complex.Conjugate(at));
        ScalarPoint center = placed(arc.Center);
        bool shared = side < 0d && double.Abs(arc.Center.Real) < 1e-9;
        return new WidgetPart(new Primitive.Path(toSeq(Generate.LinearSpaced(33, 0d, 1d)).Map(t => placed(arc.At(t))).Strict())) { Role = WidgetRole.Trace, Style = style.Combine(stroke) }
            + (Near(arc.Circle) && !shared ? Crossed(center, style with { Width = Some<Scalar>(1.6d), Opacity = Some<Scalar>(side > 0d ? 1d : 0.6d) }) : Widget.Empty)
            + (radius ? new WidgetPart(new Primitive.Path(placed(arc.Start), center, placed(arc.End))) { Role = WidgetRole.Trace, Style = style with { Width = Some<Scalar>(1.1d), Opacity = Some<Scalar>(side > 0d ? 0.85d : 0.42d) } } : Widget.Empty)
            + (radius && side > 0d ? new WidgetPart(new Primitive.Label(Readout.Of($"R {Readout.Length(arc.Circle.Radius * arch.Length)}"), center.Toward(placed(arc.End), 0.5d)) { Places = LabelPlace.Near, Priority = 40, Most = 40d }) { Role = WidgetRole.Measure, Style = style } : Widget.Empty);
    }

    private static Widget Crossed(ScalarPoint center, WidgetStyle style)
        => new WidgetPart(new Primitive.Path(new Point3d(-5d, 0d, 0d), new Point3d(5d, 0d, 0d)), new Primitive.Path(new Point3d(0d, -5d, 0d), new Point3d(0d, 5d, 0d))) {
            Role = WidgetRole.Trace, Style = style, Frame = new PartFrame.Facing(center),
        };

    private static Widget Said(Mark mark, Readout readout, ScalarPoint at, Seq<LabelPlace> places)
        => new WidgetPart(new Primitive.Label(readout, at) { Places = places, Priority = 40, Most = 40d }) { Role = WidgetRole.Measure, Style = new WidgetStyle { Ink = Toned(mark.Tone).Ink, Reveal = WidgetReveal.Always } };
}
