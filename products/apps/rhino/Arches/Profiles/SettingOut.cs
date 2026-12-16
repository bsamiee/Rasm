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

    public static Mark Opening(CircularArc arc)
        => (Middle: (arc.End - arc.Center).Phase, Half: double.Abs(arc.Sweep)) switch { var (middle, half) => new Mark.Angle(arc.Center, middle - half, middle + half) { Tone = 0, Whole = true } };

    // --- [HORSESHOES]

    public static Seq<Mark> Rest(PlanarCircle circle)
        => [
            new Mark.Trace(Arc(circle, -Fallen(circle), Fallen(circle) - double.Pi)) { Dash = MarkDash.RunOn, Whole = true },
            Widest(circle.Center, circle.Center),
            .. Returned(circle),
        ];

    public static Seq<Mark> Returning(PlanarCircle circle)
        => [
            new Mark.Trace(Arc(circle, double.Pi, double.Pi + Fallen(circle))) { Dash = MarkDash.RunOn },
            Widest(circle.Center, -Complex.Conjugate(circle.Center)),
            .. Returned(circle),
        ];

    private static double Fallen(PlanarCircle circle) => double.Asin(circle.Center.Imaginary / circle.Radius);

    public static Seq<Mark> Returned(PlanarCircle circle) => [new Mark.Measure(-Strokes.Foot, new(0.5, circle.Center.Imaginary)) { Caption = "Returns", Away = 18d, Whole = true }];

    private static Mark Widest(Complex left, Complex right) => new Mark.Trace(left - 0.5, right + 0.5) { Dash = MarkDash.Drawn, Whole = true };

    // --- [GOTHIC]

    public static Seq<Mark> Offset(Complex center, string caption)
        => double.Max(0.5, center.Real) switch {
            var end => [
                new Mark.Trace(-end, end) { Dash = MarkDash.Drawn, Whole = true },
                new Mark.Measure(double.Min(0.5, center.Real), end) { Caption = caption, Away = -18d, Whole = true },
            ],
        };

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
        => [new Mark.Trace(profile.Soffit.Map(Complex.Conjugate).Strict()) { Tone = 0, Dash = MarkDash.Beads, Width = 2.4d, Caption = "Chain", Length = 2d * profile.Line.Length, Whole = true }];

    public static Seq<Mark> Strings(ArchProfile profile)
        => new Complex(0d, 2d * profile.Rise) switch {
            var tip => toSeq(Range(1, 3)).Map(quarter => (Mark)new Mark.Trace(Strokes.Foot + (tip - Strokes.Foot) * (quarter / 4d), tip + (-Strokes.Foot - tip) * (quarter / 4d)) { Tone = 0, Faint = true, Whole = true })
                + Seq<Mark>(
                    new Mark.Trace(Strokes.Foot, tip) { Tone = 0, Dash = MarkDash.Drawn },
                    new Mark.Point(tip) { Caption = "Twice the rise", Whole = true },
                    new Mark.Point(new(0d, profile.Rise - 1d / (16d * profile.Rise))) { Tone = 1, Caption = "Focus", Whole = true }),
        };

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

    private static Seq<Mark> Aimed(Arch arch)
        => arch.Section.IfNone(() => new RingSection(arch.Shape, new ArchRing(0.1, 0d) { Count = 1 })) switch {
            var section => section.Aim.Map(aim => section.Beds.Map((along, joint) => (Mark)new Mark.Trace(section.Inner(along), aim) { Tone = 0, Faint = joint > 0 && joint < section.Ring.Count, Whole = true })
                + Seq<Mark>(
                    new Mark.Point(aim) { Tone = 0, Caption = "Every joint aims here", Whole = true },
                    new Mark.Trace(Strokes.Foot, -Strokes.Foot) { Dash = MarkDash.Drawn, Whole = true },
                    new Mark.Angle(-Strokes.Foot, double.Pi, double.Pi + section.Ring.Slope) { Tone = 0, Whole = true })).IfNone([]),
        };

    // --- [DRAWING]

    private static readonly Seq<WidgetStyle> s_tones = Seq((96d, 203d, 192d), (240d, 168d, 108d), (186d, 206d, 116d)).Map(static tone => Painted(new ColorBinding.Set(new Unicolour(ColourSpace.Rgb255, tone.Item1, tone.Item2, tone.Item3))));

    private static WidgetStyle Painted(ColorBinding color) {
        (WidgetPaint line, WidgetPaint text) = (color.With(new ColorModifier.Legible(new ThemeKey.Ground(), 3d)), color.With(new ColorModifier.Legible(new ThemeKey.Ground(), 4.5d)));
        return new WidgetStyle { Stroke = line, Fill = line, Ink = text, Reveal = WidgetReveal.Always };
    }

    private static readonly WidgetStyle s_ink = Painted(WidgetStyleSheet.Ink);

    private static WidgetStyle Toned(Option<int> tone) => tone.Map(static index => s_tones[index % s_tones.Count]).IfNone(s_ink);

    public static Widget Of(Arch arch)
        => (arch.Shape.Type.Family == ArchFamily.Flat ? Aimed(arch) : arch.Shape.Type.Construction(arch.Shape.Profile)).Fold(Widget.Empty, (widget, mark) => widget + Marked(arch, mark))
            + (arch.Shape.Type.Family == ArchFamily.Flat ? Widget.Empty : Struck(arch));

    private static Widget Marked(Arch arch, Mark mark)
        => (mark.Whole ? Seq(1d) : Seq(1d, -1d)).Fold(Widget.Empty, (widget, side) => widget + Sided(arch, mark, at => side > 0d ? at : -Complex.Conjugate(at), side > 0d));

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
        Func<double, Scalar, ScalarPoint> on = (angle, reach) => half(Complex.FromPolarCoordinates(1d, angle)) switch { var away => ((ScalarPoint)arch.At(half(at))).Offset(arch.Facing, away.Real * reach, away.Imaginary * reach) };
        return vertex
            + new WidgetPart(new Primitive.Path(toSeq(Generate.LinearSpaced(25, from, to)).Map(angle => on(angle, radius)).Strict())) { Role = WidgetRole.Trace, Style = style with { Width = Some<Scalar>(1.3d) } }
            + (captioned ? Said(mark, string.Create(System.Globalization.CultureInfo.CurrentCulture, $"{double.RadiansToDegrees(double.Abs(to - from)):0}°"), on((from + to) / 2d, 1.75d * radius), LabelPlace.Near) : Widget.Empty);
    }

    // --- [STONES]

    public static Widget Joints(Arch arch)
        => arch.Section.Map(section => section.Beds.Tail.Init.Fold(Widget.Empty, (widget, along) => widget
            + Lined(arch.At(section.Inner(along)), arch.At(section.Outer(along)), s_ink with { Width = Some<Scalar>(1.3d), Opacity = Some<Scalar>(0.8d) })
            + (section.Aim.Map(static aim => (At: aim, Arc: 0)) || section.Center(along)).Filter(aim => Complex.Abs(aim.At) < 10d).Map(aim =>
                Lined(arch.At(section.Inner(along)), arch.At(aim.At), Toned(aim.Arc) with { Opacity = Some<Scalar>(0.3d) })
                + Crossed(arch.At(aim.At), Toned(aim.Arc) with { Width = Some<Scalar>(1.6d) })).IfNone(Widget.Empty))).IfNone(Widget.Empty);

    public static Widget Plan(Arch arch)
        => arch.Ring.Map(ring => {
            (Point3d left, Point3d right, Vector3d along) = (arch.Span.Start, arch.Span.End, arch.Span.Frame.XAxis);
            (Point3d farLeft, Point3d farRight) = (left + arch.Inward * ring.Depth - along * (ring.Depth * double.Tan(ring.LeftJamb)), right + arch.Inward * ring.Depth + along * (ring.Depth * double.Tan(ring.RightJamb)));
            WidgetStyle jamb = s_ink with { Width = Some<Scalar>(1.2d), Opacity = Some<Scalar>(0.7d), Dash = MarkDash.Drawn.Pattern };
            return new WidgetPart(new Primitive.Path(left, right, farRight, farLeft) { Closed = true }) { Role = WidgetRole.Sweep, Style = new WidgetStyle { Width = Some<Scalar>(0d), Opacity = Some<Scalar>(0.5d), Reveal = WidgetReveal.Always } }
                + Seq((left, right), (farLeft, farRight)).Fold(Widget.Empty, (widget, edge) => widget + Lined(edge.Item1, edge.Item2, s_ink with { Width = Some<Scalar>(1.2d), Opacity = Some<Scalar>(0.8d) })
                    + new WidgetPart(new Primitive.Label(Readout.Length(edge.Item1.DistanceTo(edge.Item2)), new Line(edge.Item1, edge.Item2).PointAt(0.5)) { Places = LabelPlace.Near, Priority = 40, Most = 40d }) { Role = WidgetRole.Measure, Style = s_ink })
                + Lined(left, farLeft, jamb) + Lined(right, farRight, jamb);
        }).IfNone(Widget.Empty);

    private static Widget Lined(Point3d from, Point3d to, WidgetStyle style) => new WidgetPart(new Primitive.Path(from, to)) { Role = WidgetRole.Trace, Style = style };

    // --- [ARCS]

    private static Widget Struck(Arch arch)
        => arch.Shape.Profile switch {
            { Arcs: [] } profile => new WidgetPart(new Primitive.Path(profile.Soffit.Map(at => (ScalarPoint)arch.At(at)).Strict())) { Role = WidgetRole.Trace, Style = Toned(0) with { Width = Some<Scalar>(2.4d) } },
            { Foiled: true } profile => Centered(arch, ArchProfile.Struck(profile.Line), static _ => 0, radii: 1) + Centered(arch, profile.Arcs, static _ => 1, radii: 0),
            var profile => Centered(arch, profile.Arcs, static index => index, radii: profile.Arcs.Count),
        };

    private static Widget Centered(Arch arch, Seq<CircularArc> arcs, Func<int, int> tone, int radii)
        => arcs.Map((arc, index) => (Arc: arc, Index: index)).Fold(Widget.Empty, (widget, row) => widget
            + Seq(1d, -1d).Fold(Widget.Empty, (both, side) => both + Arced(arch, row.Arc, Toned(tone(row.Index)), side, row.Index < radii && row.Arc.Circle.Radius < 10d, row.Index is 0 || radii > 1)));

    private static Widget Arced(Arch arch, CircularArc arc, WidgetStyle style, double side, bool radius, bool captioned) {
        Func<Complex, ScalarPoint> placed = at => arch.At(side > 0d ? at : -Complex.Conjugate(at));
        ScalarPoint center = placed(arc.Center);
        bool shared = side < 0d && double.Abs(arc.Center.Real) < 1e-9;
        return new WidgetPart(new Primitive.Path(toSeq(Generate.LinearSpaced(33, 0d, 1d)).Map(t => placed(arc.At(t))).Strict())) { Role = WidgetRole.Trace, Style = style with { Width = Some<Scalar>(2.4d) } }
            + (arc.Circle.Radius < 10d && !shared ? Crossed(center, style with { Width = Some<Scalar>(1.6d), Opacity = Some<Scalar>(side > 0d ? 1d : 0.6d) }) : Widget.Empty)
            + (radius ? new WidgetPart(new Primitive.Path(placed(arc.Start), center, placed(arc.End))) { Role = WidgetRole.Trace, Style = style with { Width = Some<Scalar>(1.1d), Opacity = Some<Scalar>(side > 0d ? 0.85d : 0.42d) } } : Widget.Empty)
            + (radius && captioned && side > 0d ? new WidgetPart(new Primitive.Label(Readout.Of($"R {Readout.Length(arc.Circle.Radius * arch.Length)}"), center.Toward(placed(arc.End), 0.5d)) { Places = LabelPlace.Near, Priority = 40, Most = 40d }) { Role = WidgetRole.Measure, Style = style } : Widget.Empty);
    }

    private static Widget Crossed(ScalarPoint center, WidgetStyle style)
        => new WidgetPart(new Primitive.Path(new Point3d(-5d, 0d, 0d), new Point3d(5d, 0d, 0d)), new Primitive.Path(new Point3d(0d, -5d, 0d), new Point3d(0d, 5d, 0d))) {
            Role = WidgetRole.Trace, Style = style, Frame = new PartFrame.Facing(center),
        };

    private static Widget Said(Mark mark, Readout readout, ScalarPoint at, Seq<LabelPlace> places)
        => new WidgetPart(new Primitive.Label(readout, at) { Places = places, Priority = 40, Most = 40d }) { Role = WidgetRole.Measure, Style = new WidgetStyle { Ink = Toned(mark.Tone).Ink, Reveal = WidgetReveal.Always } };
}
