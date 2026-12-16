using System.Numerics;
using Arches.Masonry;
using Arches.Profiles;
using Rasm.Geometry;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing.Quantities;
using Rhino.DocObjects;
using SuperLinq;
using Wacton.Unicolour;

namespace Arches.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class GuideDrawing {

    // --- [PAINT]

    private static readonly Seq<WidgetStyle> s_tones = Seq(
        new Unicolour(ColourSpace.Rgb255, 96d, 203d, 192d),
        new Unicolour(ColourSpace.Rgb255, 240d, 168d, 108d),
        new Unicolour(ColourSpace.Rgb255, 186d, 206d, 116d))
        .Map(static color => Painted(new ColorBinding.Set(color)));

    private static readonly WidgetStyle s_ink = Painted(WidgetStyleSheet.Ink);

    private static readonly WidgetStyle s_struck = new() { Width = Some<Scalar>(2.4d) };

    private static readonly WidgetStyle s_enclosing = new() { Width = Some<Scalar>(1.2d), Dash = Mark.Drawn, Opacity = Some<Scalar>(0.8d) };

    private static WidgetStyle Painted(ColorBinding color) {
        WidgetPaint stroke = color.With(new ColorModifier.Legible(new ThemeKey.Ground(), 3d));
        return new WidgetStyle {
            Stroke = stroke, Fill = stroke, Ink = Some<WidgetPaint>(color.With(new ColorModifier.Legible(new ThemeKey.Ground(), 4.5d))),
            Reveal = WidgetReveal.Always,
        };
    }

    private static WidgetStyle Toned(Option<int> tone) => tone.Map(static index => s_tones[index % s_tones.Count]).IfNone(s_ink);

    private static WidgetPart Trace(Primitive primitive, WidgetStyle style) => new(primitive) { Role = WidgetRole.Trace, Style = style };

    private static WidgetPart Label(Readout readout, ScalarPoint at, WidgetStyle style, Seq<LabelPlace> places)
        => new(new Primitive.Label(readout, at) { Places = places, Priority = 40, Most = 40d }) {
            Role = WidgetRole.Measure, Style = new WidgetStyle { Ink = style.Ink, Reveal = WidgetReveal.Always },
        };

    private static WidgetPart Crossed(ScalarPoint center, WidgetStyle style)
        => new(new Primitive.Path(new Point3d(-5d, 0d, 0d), new Point3d(5d, 0d, 0d)), new Primitive.Path(new Point3d(0d, -5d, 0d), new Point3d(0d, 5d, 0d))) {
            Role = WidgetRole.Trace, Style = style with { Width = Some<Scalar>(1.6d) }, Frame = new PartFrame.Facing(center),
        };

    // --- [SETTING_OUT]

    public static Widget SettingOutOf(Arch arch) {
        (Seq<(CircularArc Arc, int Tone, bool Enclosing, Seq<Complex> FrontEnds, Seq<Complex> BackEnds)> arcs,
            Option<(Complex From, Complex To)> crown, bool traced) = SettingOut.Compass(arch);
        Widget marks = Monoid.combine(SettingOut.Marks(arch).Map(mark => Monoid.combine((mark.Whole ? Seq(1d) : Seq(1d, -1d)).Map(side => Sided(arch, mark, side)))));
        Widget struck = traced
            ? TracedProfile(arch, Toned(0).Combine(s_struck))
            : Monoid.combine(arcs.Map(row => Arced(arch, row.Arc, Toned(row.Tone), row.Enclosing ? s_enclosing : s_struck, row.FrontEnds, row.BackEnds)));
        Widget bridge = crown.Map(segment =>
            (Widget)Trace(new Primitive.Path(arch.At(segment.From), arch.At(segment.To)), Toned(arcs.Count).Combine(s_struck))).IfNone(Widget.Empty);
        return marks + struck + bridge;
    }

    public static Widget SettingOutBeside(Arch arch)
        => arch.Shape.Type.Focus.IsSome
            ? Widget.Empty
            : TracedProfile(arch, Toned(0) with { Width = Some<Scalar>(2d), Opacity = Some<Scalar>(0.7d) });

    private static Widget TracedProfile(Arch arch, WidgetStyle style)
        => Trace(new Primitive.Path(arch.Shape.Profile.Line.Sampled().Map(at => (ScalarPoint)arch.At(at)).Strict()), style);

    private static Widget Sided(Arch arch, Mark mark, double side) {
        WidgetStyle style = Toned(mark.Tone) with {
            Dash = mark.Dash,
            Width = Some<Scalar>(mark.Width),
            Opacity = Some<Scalar>(mark.Opacity.IfNone(mark.Tone.IsSome ? 0.9d : 0.62d) * (side > 0d ? 1d : 0.5d)),
            HaloWidth = mark.Opacity.Map(static _ => 0d),
        };
        ScalarPoint At(Complex at) => arch.At(SettingOut.Reflect(at, side));
        return mark switch {
            Mark.Trace { Through: var through, Length: var length } =>
                Trace(new Primitive.Path(through.Map(At).Strict()), style)
                + (side > 0d ? mark.Caption.Map(caption => (Widget)Label(
                    length.Map(held => Readout.Of($"{caption} {Readout.Length(held * arch.Length)}")).IfNone(caption),
                    At(through[through.Count / 2]), style, LabelPlace.Near)).IfNone(Widget.Empty) : Widget.Empty),
            Mark.Point { At: var at } =>
                new WidgetPart(new Primitive.Path(At(at))) {
                    Role = WidgetRole.Modified,
                    Style = style with { Extent = Some<Scalar>(2.6d), Width = Some<Scalar>(1.4d), Opacity = Some<Scalar>(side > 0d ? 1d : 0.5d) },
                }
                + (side > 0d ? mark.Caption.Map(caption => (Widget)Label(caption, At(at), style, LabelPlace.Beside)).IfNone(Widget.Empty) : Widget.Empty),
            Mark.Measure measure => Measured(arch, measure, style, side),
            Mark.Angle angle => Opened(arch, angle, style, side),
        };
    }

    private static Widget Measured(Arch arch, Mark.Measure mark, WidgetStyle style, double side) {
        Complex direction = mark.To - mark.From;
        double length = Complex.Abs(direction);
        if (length <= 0.004d)
            return Widget.Empty;

        WidgetPart start = WidgetPart.Anchored(arch.At(SettingOut.Reflect(mark.From, side)));
        Complex normal = Complex.ImaginaryOne * direction / length;
        double across = mark.Away < 0d ? normal.Imaginary : normal.Real;
        Complex shift = SettingOut.Reflect(mark.Away * double.CopySign(1d, across) * normal, side);
        Scalar unit = new Scalar.PointAt(start);
        ScalarPoint At(Complex at) => ((ScalarPoint)arch.At(SettingOut.Reflect(at, side))).Offset(arch.Facing, shift.Real * unit, shift.Imaginary * unit);
        return start
            + Trace(new Primitive.Ruler(new Rail(new Primitive.Path(At(mark.From), At(mark.To)), 0d, 1d), []) { Labeled = false, Side = RulerSide.Both, Major = 4d }, style)
            + (side > 0d ? Label(mark.Caption.Map(text => Readout.Of($"{text} {Readout.Length(length * arch.Length)}"))
                .IfNone(() => Readout.Length(length * arch.Length)),
                At((mark.From + mark.To) / 2d), style, LabelPlace.Near) : Widget.Empty);
    }

    private static Widget Opened(Arch arch, Mark.Angle mark, WidgetStyle style, double side) {
        Rhino.Geometry.Plane plane = arch.Facing with { Origin = arch.At(SettingOut.Reflect(mark.At, side)) };
        WidgetPart vertex = WidgetPart.Anchored(plane.Origin);
        Scalar radius = (30d * new Scalar.PointAt(vertex)).Min(0.16d * arch.Length);
        double from = side > 0d ? mark.From : double.Pi - mark.From;
        double to = side > 0d ? mark.To : double.Pi - mark.To;
        return vertex
            + Trace(new Primitive.Sector(plane, radius, double.Min(from, to), double.Max(from, to)),
                style with { Width = Some<Scalar>(1.3d), Opacity = Some<Scalar>(side > 0d ? 1d : 0.5d) })
            + (side > 0d ? Label(
                new Readout(new ReadoutRun.Value(double.Abs(to - from), new Notation.Angle { Places = 0 })),
                ScalarPoint.Polar(plane, 1.75d * radius, (from + to) / 2d), style, LabelPlace.Near) : Widget.Empty);
    }

    private static Widget Arced(Arch arch, CircularArc arc, WidgetStyle paint, WidgetStyle stroke, Seq<Complex> front, Seq<Complex> back) {
        PlanarCircle circle = arc.Circle;
        WidgetStyle style = paint.Combine(stroke);
        return Monoid.combine(Seq((Side: 1d, Ends: front), (Side: -1d, Ends: back)).Map(row => {
            Complex pole = SettingOut.Reflect(circle.Center, row.Side);
            Rhino.Geometry.Plane plane = arch.Facing with { Origin = arch.At(pole) };
            double from = SettingOut.Reflect(arc.Start - circle.Center, row.Side).Phase;
            double to = from + row.Side * arc.Sweep;
            Widget curve = Trace(new Primitive.Sector(plane, circle.Radius * arch.Length, double.Min(from, to), double.Max(from, to)), style);
            return SettingOut.Near(circle.Radius) ? curve + Radii(arch, circle, paint, row.Side, row.Ends) : curve;
        }));
    }

    private static Widget Radii(Arch arch, PlanarCircle circle, WidgetStyle style, double side, Seq<Complex> ends) {
        ScalarPoint At(Complex at) => arch.At(SettingOut.Reflect(at, side));
        ScalarPoint center = At(circle.Center);
        return Monoid.combine(ends.Map(end => (Widget)Trace(new Primitive.Path(center, At(end)),
                   style with { Width = Some<Scalar>(1.1d), Opacity = Some<Scalar>(side > 0d ? 0.85d : 0.42d) })))
             + (side > 0d && ends is [var first, ..] ? Label(Readout.Of($"R {Readout.Length(circle.Radius * arch.Length)}"),
                 center.Toward(At(first), 0.5d), style, LabelPlace.Beside) : Widget.Empty)
             + (side > 0d || !SettingOut.Axis(circle.Center) ? Crossed(center, style with { Opacity = Some<Scalar>(side > 0d ? 1d : 0.6d) }) : Widget.Empty);
    }

    // --- [JOINTS_AND_PLAN]

    public static Widget Beds(Arch arch, RingSection section)
        => new(SettingOut.Beds(section).Map(bed => Trace(new Primitive.Path(arch.At(bed.Inner), arch.At(bed.Outer)),
            s_ink with { Width = Some<Scalar>(1.3d) })).Strict());

    public static Widget Joints(Arch arch)
        => arch.Section.Map(section => {
            Seq<(Complex At, int Tone, Complex Foot)> guides = SettingOut.JointCenters(arch, section);
            return Beds(arch, section).Styled(new WidgetStyle { Opacity = Some<Scalar>(0.8d) })
                + new Widget(guides.Map(guide => Trace(new Primitive.Path(arch.At(guide.Foot), arch.At(guide.At)),
                        Toned(guide.Tone) with { Width = Some<Scalar>(1d), Opacity = Some<Scalar>(0.3d), HaloWidth = 0d }))
                    + toSeq(guides.DistinctBy(static guide => guide.At)).Map(guide => Crossed(arch.At(guide.At), Toned(guide.Tone))));
        }).IfNone(Widget.Empty);

    public static Widget Plan(Arch arch)
        => SettingOut.Footprint(arch).Map(plan => {
            WidgetStyle edge = s_ink with { Width = Some<Scalar>(1.2d), Opacity = Some<Scalar>(0.8d) };
            WidgetStyle jamb = edge with { Opacity = Some<Scalar>(0.7d), Dash = Mark.Drawn };
            return new WidgetPart(new Primitive.Path(plan.Front.From, plan.Front.To, plan.Back.To, plan.Back.From) { Closed = true }) {
                Role = WidgetRole.Sweep,
                Style = new WidgetStyle { Width = Some<Scalar>(0d), Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.08d), Reveal = WidgetReveal.Always },
            }
                + Trace(new Primitive.Path(plan.Front.From, plan.Back.From), jamb)
                + Trace(new Primitive.Path(plan.Front.To, plan.Back.To), jamb)
                + Monoid.combine(Seq(plan.Front, plan.Back).Map(line => Trace(new Primitive.Path(line.From, line.To), edge)
                    + Label(Readout.Length(line.Length), line.PointAt(0.5d), s_ink, LabelPlace.Near)));
        }).IfNone(Widget.Empty);

    // --- [THRUST]

    private const double Leeway = 2e-3;

    private const double Edged = 0.93;

    private static readonly Seq<(double Most, ColorBinding Paint, double Fill)> s_strains = [
        ((double)ThrustBand.MiddleThird + Leeway, WidgetStyleSheet.Ink, 0d),
        ((double)ThrustBand.Ring + 0.01d, new ColorBinding.Set(new Unicolour(ColourSpace.Rgb255, 245d, 184d, 61d)), 0d),
        (double.PositiveInfinity, WidgetStyleSheet.Refused, 1d),
    ];

    private static readonly WidgetStyle s_thrust = new() { Width = Some<Scalar>(2.4d), Reveal = WidgetReveal.Always };

    private static readonly WidgetStyle s_band = new() { Width = Some<Scalar>(0d), Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.13d), Reveal = WidgetReveal.Always };

    private static (double Most, ColorBinding Paint, double Fill) Strained(double strain) => s_strains.Find(row => strain <= row.Most).IfNone(s_strains[^1]);

    public static Widget ThrustOf(Standing standing, Arch arch) {
        Seq<(double Strain, Point3d At)> joints = standing.Line.Joints.Map(joint => (Strain: double.Abs(joint.Eccentricity), At: arch.At(joint.At))).Strict();
        using Curve? curve = joints.Count < 4 ? null : Curve.CreateInterpolatedCurve(joints.Map(static joint => joint.At), 3);
        Widget line = curve is null
            ? new Widget(joints.Zip(joints.Tail, static (start, end) => new WidgetPart(new Primitive.Path(start.At, end.At)) {
                Role = WidgetRole.Line, Style = s_thrust with { Stroke = Some<WidgetPaint>(Strained((start.Strain + end.Strain) / 2d).Paint) },
            }))
            : TracedThrust(curve, joints);
        return new WidgetPart(new Primitive.Path(standing.Band.Map(at => (ScalarPoint)arch.At(at)).Strict()) { Closed = true }) { Role = WidgetRole.Sweep, Style = s_band }
            + line
            + new Widget(joints.Filter(static joint => joint.Strain > Edged).Map(static joint => {
                (_, ColorBinding paint, double fill) = Strained(joint.Strain);
                return new WidgetPart(new Primitive.Path(joint.At)) {
                    Role = WidgetRole.Modified,
                    Style = new WidgetStyle {
                        Stroke = Some<WidgetPaint>(paint), Fill = WidgetStyleSheet.Tint(paint, fill),
                        Width = Some<Scalar>(1.5d), Extent = Some<Scalar>(2.8d),
                    },
                };
            }).Strict());
    }

    private static Widget TracedThrust(Curve line, Seq<(double Strain, Point3d At)> joints) {
        Seq<(double Strain, double Station)> stations = joints.Map(joint =>
            (joint.Strain, Station: line.ClosestPoint(joint.At, out double station) ? station : line.Domain.T0)).Strict();
        return new Widget(toSeq(stations.Zip(stations.Tail, static (near, far) => (Strained((near.Strain + far.Strain) / 2d).Paint, Start: near.Station, End: far.Station))
                .GroupAdjacent(static span => span.Paint))
            .Choose(run => Optional(line.Trim(run.First().Start, run.Last().End)).Map(piece => new WidgetPart(new Primitive.Geometry(piece)) {
                Role = WidgetRole.Line, Style = s_thrust with { Stroke = Some<WidgetPaint>(run.Key) },
            }))
            .Strict());
    }

    public static Widget ThrustPush(Standing standing, Arch bay) {
        JointThrust last = standing.Line.Joints[^1];
        Point3d springing = bay.At(last.At);
        WidgetPart foot = WidgetPart.Anchored(springing);
        ScalarPoint tip = ((ScalarPoint)springing).Offset(bay.Span.Frame, double.Clamp(80d * standing.Push, 8d, 46d) * new Scalar.PointAt(foot), -36d * new Scalar.PointAt(foot));
        Readout thrust = Readout.Of($"{(Scalar)standing.Push} of its weight").Weighted(Font.FontWeight.Semibold) + "\npush at each foot";
        return foot
            + new WidgetPart(new Primitive.Path(springing, tip) { End = DimensionStyle.ArrowType.SolidTriangle }) {
                Role = WidgetRole.Line, Style = s_thrust with { Width = Some<Scalar>(2d), Stroke = Some<WidgetPaint>(Strained(double.Abs(last.Eccentricity)).Paint) },
            }
            + new WidgetPart(new Primitive.Label(thrust, tip) { Places = LabelPlace.Near, Priority = 4, Most = 80d }) {
                Role = WidgetRole.Readout,
            };
    }

    // --- [PLACEMENT]

    public static Widget Aimed(PointMove move, string prompt)
        => new WidgetPart(new Primitive.Path(new Point3d(-7d, 0d, 0d), new Point3d(7d, 0d, 0d)), new Primitive.Path(new Point3d(0d, -7d, 0d), new Point3d(0d, 7d, 0d))) {
            Role = WidgetRole.Line, Frame = new PartFrame.Facing(move.At),
            Style = new WidgetStyle { Width = Some<Scalar>(1.2d), OccludedOpacity = 1d, Reveal = WidgetReveal.Always },
        }
            + new WidgetPart(new Primitive.Label(
                move.Face.Filter(static hit => WallOpening.Walled(hit.Object, hit.Plane))
                    .Map(static hit => Readout.Of($"On the wall, {Readout.Length(WallOpening.Thickness(hit.Object, hit.Frame))} thick")).IfNone(prompt),
                move.At) {
                Places = [new LabelPlace(new Vector2d(18d, -16d)) { Horizontal = TextHorizontalAlignment.Left, Vertical = TextVerticalAlignment.Top }],
            }) { Role = WidgetRole.Readout };
}
