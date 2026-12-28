using System.ComponentModel;
using System.Numerics;
using Arches.Placement;
using Rasm.Geometry.Curves;
using Rasm.Masonry;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Wacton.Unicolour;

namespace Arches.Viewport.Drawing;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class GuideDrawing {
    public static ColorBinding Ground { get; } = ColorBinding.Ground;
    public static ColorBinding Ink { get; } = WidgetStyleSheet.Ink;
    public static ColorBinding Active { get; } = Visible(new ColorBinding.Pair(Rgb(0, 104, 102), Rgb(111, 226, 209)), 4.5d);
    public static ColorBinding Caught { get; } = Visible(new ColorBinding.Pair(Rgb(156, 31, 108), Rgb(255, 161, 211)), 4.5d);
    public static ColorBinding Fault { get; } = WidgetStyleSheet.Refused;

    internal static DashPattern Broken { get; } = DashPattern.Of(5d, 4d);

    private static readonly WidgetStyle s_ink = new() {
        Stroke = Some<WidgetPaint>(Ink), Ink = Some<WidgetPaint>(Ink), HaloWidth = 0d, Depth = WidgetDepth.XRay,
        OccludedOpacity = 0.28d, OccludedDash = Broken, Reveal = WidgetReveal.Always,
    };

    private static readonly WidgetStyle s_struck = s_ink with { Width = Some<Scalar>(1.55d) };
    private static readonly WidgetStyle s_enclosing = s_ink.Faded(0.64d) with { Width = Some<Scalar>(1d), Dash = Broken };

    private static readonly Seq<ColorBinding> s_compass = [
        Active,
        Visible(new ColorBinding.Pair(Rgb(139, 65, 14), Rgb(240, 168, 108))),
        Visible(new ColorBinding.Pair(Rgb(77, 97, 20), Rgb(186, 206, 116))),
    ];

    // --- [PAINT]

    private static Unicolour Rgb(double red, double green, double blue) => new(ColourSpace.Rgb255, red, green, blue);

    internal static ColorBinding Visible(ColorBinding color, double ratio = 3d) => color.With(new ColorModifier.Legible(ratio));

    internal static ColorBinding Faded(ColorBinding color, double alpha) => color.With(new ColorModifier.Adjust { Alpha = alpha });

    public static Option<WidgetPaint> Wash(ColorBinding color, double light, double dark) => Some<WidgetPaint>(new ColorBinding.Pair(Faded(color, light), Faded(color, dark)));

    internal static Option<WidgetPaint> Between(Scalar at, params Seq<ColorBinding> inks)
        => Some<WidgetPaint>(WidgetPaint.Between(at, inks.Map(static (ink, index) => new GradientStop((double)index, ink)).Strict()));

    internal static HashMap<WidgetStyleState, WidgetStyle> Hot(WidgetStyle style) => HashMap((WidgetStyleState.Hover, style), (WidgetStyleState.Focused, style));

    internal static Primitive.Path Path(Seq<Point3d> points, bool closed = false) => new(points.Map(static at => (ScalarPoint)at).Strict()) { Closed = closed };

    internal static WidgetPart Trace(Primitive primitive, WidgetStyle style) => Traces(style, primitive);
    private static WidgetPart Traces(WidgetStyle style, params Seq<Primitive> paths) => new(paths) { Role = WidgetRole.Trace, Style = style };

    public static Func<Complex, ColorBinding> CompassPaints(Seq<CircularArc> arcs) {
        HashMap<Complex, ColorBinding> paints = toHashMap(toSeq(arcs.Map(static arc => arc.Center).Distinct())
            .Map(static (center, index) => (center, s_compass[index % s_compass.Count])));
        return center => paints.Find(center).IfNone(Ink);
    }

    private static WidgetPart Label(Readout readout, ScalarPoint at, Option<WidgetPaint> ink = default)
        => new(new Primitive.Label(readout, at) { Places = LabelPlace.Beside, Priority = 40, Most = 40d }) {
            Role = WidgetRole.Measure, Style = new WidgetStyle { Ink = ink, Reveal = WidgetReveal.Always },
        };

    private static WidgetPart Crossed(ScalarPoint center, WidgetStyle style) => WidgetPart.Crosshair(center, 5d) with { Style = style with { Width = Some<Scalar>(1.6d) } };

    internal static bool OnAxis(Complex center) => double.Abs(center.Real) <= ArchProfile.Tolerance;

    internal static Complex Reflect(Complex at, double side) => new(side * at.Real, at.Imaginary);

    private static WidgetStyle Mirrored(WidgetStyle style, double side, double share = 1d) => style.Faded((side > 0d ? 1d : 0.5d) * share * style.Opacity.IfNone(1d));

    // --- [SETTING_OUT]

    public static Widget SettingOutOf(Arch arch) {
        Seq<CompassStroke> strokes = arch.Shape.Compass();
        Func<Complex, ColorBinding> paint = CompassPaints(strokes.Filter(static stroke => !stroke.Enclosing).Map(static stroke => stroke.Arc));
        return Monoid.combine(arch.Shape.Marks(arch.Section).Bind(mark => (mark.Whole ? Seq(1d) : Seq(1d, -1d)).Map(side => Marked(arch, mark, side))))
            + (strokes.IsEmpty && !arch.Shape.Type.HasSkewback ? TracedProfile(arch, s_struck)
                : Monoid.combine(strokes.Map(stroke => Struck(arch, stroke, stroke.Enclosing || stroke.Arc.IsLine ? Ink : paint(stroke.Arc.Center)))));
    }

    public static Widget SettingOutBeside(Arch arch)
        => arch.Shape.Type.HasSkewback
            ? Widget.Empty
            : TracedProfile(arch, s_struck.Faded(0.7d) with { Width = Some<Scalar>(2d) });

    private static Widget TracedProfile(Arch arch, WidgetStyle style) => Trace(Path(arch.At(arch.Shape.Profile.Line.Sampled())), style);

    [Description("The plane one half of an arch is drawn in, and the place a share of the span has there. The other half lies in the same plane turned over, so both are drawn alike")]
    private static (PartFrame Frame, Func<Complex, Point3d> At) Half(Arch arch, double side)
        => (new PartFrame.Model(new Rhino.Geometry.Plane(arch.Facing.Origin, side * arch.Facing.XAxis, arch.Facing.YAxis)), at => new Point3d(at.Real * arch.Length, at.Imaginary * arch.Length, 0d));

    private static Widget Marked(Arch arch, Mark mark, double side) {
        bool front = side > 0d;
        WidgetStyle style = Mirrored(s_ink, side, mark.Minor ? 0.34d : 0.62d) with {
            Dash = mark.Line switch {
                MarkLine.Struck => None,
                MarkLine.Guide => Broken,
                MarkLine.Extension => DashPattern.Of(2d, 4d),
                MarkLine.Chain => DashPattern.Of(0.1d, 4.5d),
            },
            Width = Some<Scalar>(mark.Line is MarkLine.Chain ? 2.4d : 1.1d),
        };
        WidgetStyle shared = style.Faded(front ? 1d : 0.5d);
        (PartFrame half, Func<Complex, Point3d> at) = Half(arch, side);
        return mark switch {
            Mark.Trace { Through: var points, Length: var length } => Drawn(style, new Primitive.Path(points.Map(point => (ScalarPoint)at(point)).Strict())) + Caption(points[points.Count / 2], length),
            Mark.Point { At: var point } => (Drawn(shared with { Extent = Some<Scalar>(2.6d), Width = Some<Scalar>(1.4d) }, new Primitive.Path(at(point))) with { Role = WidgetRole.Modified })
                + Caption(point, None),
            Mark.Measure measure when (measure.To - measure.From) is var direction && direction.Magnitude is > 0.004d and var length => Measured(measure, direction / length, length),
            Mark.Measure => Widget.Empty,
            Mark.Angle angle => Opened(angle),
        };

        WidgetPart Drawn(WidgetStyle ink, params Seq<Primitive> paths) => Traces(ink, paths) with { Frame = half };

        Widget Noted(Readout words, ScalarPoint place) => front ? Label(words, place) with { Frame = half } : Widget.Empty;

        Readout Sized(string text, double length) => Readout.Of($"{text} {Readout.Length(length * arch.Length)}");

        Widget Caption(Complex point, Option<double> length)
            => mark.Subject.Map(Said).Map(text => Noted(length.Map(held => Sized(text, held)).IfNone(text), at(point))).IfNone(Widget.Empty);

        Widget Measured(Mark.Measure measure, Complex direction, double length) {
            WidgetPart start = WidgetPart.Anchored(arch.At(Reflect(measure.From, side)));
            Complex normal = Complex.ImaginaryOne * direction;
            Complex tick = double.CopySign(1d, measure.Side < 0 ? normal.Imaginary : normal.Real) * normal;
            double row = 18d * measure.Side;
            Scalar unit = start.PointLength();
            ScalarPoint Out(Complex point, double points) => ((ScalarPoint)at(point)).Offset(Rhino.Geometry.Plane.WorldXY, points * tick.Real * unit, points * tick.Imaginary * unit);
            return start + Drawn(style, [new Primitive.Path(Out(measure.From, row), Out(measure.To, row)),
                    .. Seq(measure.From, measure.To).Map<Primitive>(end => new Primitive.Path(Out(end, row - 4d), Out(end, row + 4d)))])
                + Noted(measure.Subject.Map(Said).Map(text => Sized(text, length)).IfNone(() => Readout.Length(length * arch.Length)), Out((measure.From + measure.To) / 2d, row));
        }

        Widget Opened(Mark.Angle angle) {
            Rhino.Geometry.Plane corner = Rhino.Geometry.Plane.WorldXY with { Origin = at(angle.At) };
            WidgetPart vertex = WidgetPart.Anchored(arch.At(Reflect(angle.At, side)));
            Scalar radius = (30d * vertex.PointLength()).Min(0.16d * arch.Length);
            return vertex + Drawn(shared with { Width = Some<Scalar>(1.3d) }, new Primitive.Sector(corner, radius, double.Min(angle.From, angle.To), double.Max(angle.From, angle.To)))
                + Noted(Readout.Angle(double.Abs(angle.To - angle.From)), ScalarPoint.Polar(corner, 1.75d * radius, (angle.From + angle.To) / 2d));
        }
    }

    internal static string Said(MarkSubject subject)
        => subject switch {
            MarkSubject.CenterDepth => "Center below the feet",
            MarkSubject.CenterInside => "Inside",
            MarkSubject.CenterOutside => "Outside",
            MarkSubject.Chain => "Chain",
            MarkSubject.CommonCircle => "Centers on one circle",
            MarkSubject.Difference => "Difference",
            MarkSubject.EquilateralTriangle => "Equilateral",
            MarkSubject.Focus => "Focus",
            MarkSubject.HalfDiagonal => "Half the diagonal of the span",
            MarkSubject.JointAim => "Every joint aims here",
            MarkSubject.MiddleOfSide => "Halfway up the triangle",
            MarkSubject.Pin => "Pin",
            MarkSubject.Return => "Returns",
            MarkSubject.ReturnMidway => "Turns halfway",
            MarkSubject.Reversal => "Turns over",
            MarkSubject.RightTriangle => "Sides of 3, 4 and 5",
            MarkSubject.Seat => "Crown seats here",
            MarkSubject.String => "String",
            MarkSubject.TwiceRise => "Twice the rise",
        };

    private static Widget Struck(Arch arch, CompassStroke stroke, ColorBinding paint) {
        CircularArc arc = stroke.Arc;
        return Monoid.combine(Seq((Side: 1d, Ends: stroke.FrontEnds), (Side: -1d, Ends: stroke.BackEnds)).Map(row => {
            (PartFrame half, Func<Complex, Point3d> at) = Half(arch, row.Side);
            WidgetStyle style = Mirrored((stroke.Enclosing ? s_enclosing : s_struck) with { Stroke = Some<WidgetPaint>(paint) }, row.Side);
            return arc.IsLine ? Drawn(style, new Primitive.Path(at(arc.Start), at(arc.End))) : Swung(arc.Circle);

            Widget Drawn(WidgetStyle ink, params Seq<Primitive> paths) => Traces(ink, paths) with { Frame = half };

            Widget Swung(PlanarCircle circle) {
                Rhino.Geometry.Plane pole = Rhino.Geometry.Plane.WorldXY with { Origin = at(circle.Center) };
                double radius = circle.Radius * arch.Length;
                double from = (arc.Start - circle.Center).Phase;
                double floor = double.Asin(double.Clamp((-arch.Stilt / arch.Length - circle.Center.Imaginary) / circle.Radius, -1d, 1d));
                bool apart = row.Side > 0d || !OnAxis(circle.Center);
                Widget whole = circle.Radius <= 8d && apart
                    ? Drawn(Mirrored(style, 1d, 0.32d) with { Width = Some<Scalar>(1d), Dash = Broken }, new Primitive.Sector(pole, radius, floor, double.Pi - floor)) : Widget.Empty;
                Widget radii = !stroke.CenterInReach ? Widget.Empty
                    : Drawn(Mirrored(style, 1d, 0.64d) with { Width = Some<Scalar>(1d), Dash = DashPattern.Of(2d, 3d) }, row.Ends.Map<Primitive>(end => new Primitive.Path(pole.Origin, at(end))))
                        + (row is { Side: > 0d, Ends: [var first, ..] } ? Label(Readout.Of($"R {Readout.Length(radius)}"), arch.At((circle.Center + first) / 2d), Some<WidgetPaint>(Visible(paint, 4.5d))) : Widget.Empty)
                        + (apart ? Crossed(arch.At(Reflect(circle.Center, row.Side)), style) : Widget.Empty);
                return whole + Drawn(style, new Primitive.Sector(pole, radius, double.Min(from, from + arc.Sweep), double.Max(from, from + arc.Sweep))) + radii;
            }
        }));
    }

    // --- [STONEWORK]

    public static Widget Beds(Arch arch, RingSection section)
        => Traces(s_ink with { Width = Some<Scalar>(1.3d) },
            section.Beds.Tail.Init.Map<Primitive>(along => new Primitive.Path(arch.At(section.Inner(along)), arch.At(section.Outer(along)))));

    public static Widget Joints(Arch arch)
        => arch.Section.Map(section => {
            Seq<(Complex At, Complex Foot)> guides = section.JointCenters;
            return Beds(arch, section).Styled(new WidgetStyle { Opacity = Some<Scalar>(0.8d) })
                + Traces(s_ink.Faded(0.3d) with { Width = Some<Scalar>(1d) },
                    guides.Map<Primitive>(guide => new Primitive.Path(arch.At(guide.Foot), arch.At(guide.At))))
                + new Widget(toSeq(guides.DistinctBy(static guide => guide.At)).Map(guide => Crossed(arch.At(guide.At), s_ink)));
        }).IfNone(Widget.Empty);

    public static Widget Plan(Arch arch)
        => arch.Ring.Map(_ => arch.Footprint()).Map(plan => {
            WidgetStyle edge = s_ink.Faded(0.8d) with { Width = Some<Scalar>(1.2d) };
            return new WidgetPart(new Primitive.Path(plan.Front.From, plan.Front.To, plan.Back.To, plan.Back.From) { Closed = true }) {
                Role = WidgetRole.Sweep,
                Style = new WidgetStyle { Width = Some<Scalar>(0d), Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.08d), Reveal = WidgetReveal.Always },
            }
                + Traces(edge.Faded(0.7d) with { Dash = Broken }, new Primitive.Path(plan.Front.From, plan.Back.From), new Primitive.Path(plan.Front.To, plan.Back.To))
                + Monoid.combine(Seq((Edge: plan.Front, Name: "Front"), (Edge: plan.Back, Name: "Back")).Map(row =>
                    Trace(new Primitive.Path(row.Edge.From, row.Edge.To), edge)
                    + Label(Readout.Of($"{row.Name} {Readout.Length(row.Edge.Length)}"), row.Edge.PointAt(0.5d))));
        }).IfNone(Widget.Empty);

    // --- [PLACEMENT]

    public static Widget Aimed(PointPick pick, ArchGround ground, ArchPlane placement) {
        Point3d at = ground.At(placement);
        (Vector3d along, Vector3d normal, _) = placement.Laid(ground);
        Rhino.Geometry.Plane plane = new(at, along, Vector3d.CrossProduct(normal, along));
        WidgetPart center = WidgetPart.Anchored(at);
        Scalar unit = center.PointLength();
        Widget axes = center + Traces(s_enclosing with { Stroke = Some<WidgetPaint>(Active) },
            new Primitive.Path(ScalarPoint.On(plane, -32d * unit, 0d), ScalarPoint.On(plane, 32d * unit, 0d)),
            new Primitive.Path(ScalarPoint.On(plane, 0d, -32d * unit), ScalarPoint.On(plane, 0d, 32d * unit)));
        Widget snap = pick.Snap.Bind(held => (held.At || held.Resolved).Map(marker => (Held: held, At: marker))).Map(mark =>
            (Widget)new WidgetPart(new Primitive.Path(mark.At)) {
                Role = WidgetRole.Caught,
                Style = s_ink with { Stroke = Some<WidgetPaint>(Caught), Point = PointStyle.Circle, Extent = Some<Scalar>(7d) },
            } + Label((mark.Held.Mode, mark.Held.ConstructionPoint) switch {
                (OsnapModes.None, true) => "Construction point",
                (OsnapModes.None, false) => "SmartTrack",
                (var mode, _) => mode.ToString(),
            }, mark.At, Some<WidgetPaint>(Caught))).IfNone(Widget.Empty);
        return (WidgetPart.Crosshair(at, 7d) with {
            Role = WidgetRole.Line,
            Style = s_ink.Stroked(Active, 1.25d) with { OccludedOpacity = 1d },
        }) + axes + snap;
    }

    public static Widget Opening(Arch arch) => new(arch.Stood.Map(bay => {
        Seq<Complex> roof = bay.OpeningRoof;
        return Trace(Path(bay.At(roof.Add(new Complex(roof[^1].Real, bay.Floor)).Add(new Complex(roof[0].Real, bay.Floor))), closed: true),
            s_enclosing with { Stroke = Some<WidgetPaint>(Active), Fill = WidgetStyleSheet.Tint(Active, 0.085d), OccludedOpacity = 0.55d });
    }).Strict());
}
