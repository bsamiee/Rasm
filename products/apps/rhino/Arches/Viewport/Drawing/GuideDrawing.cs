using System.Numerics;
using Arches.Placement;
using Rasm.Geometry.Curves;
using Rasm.Masonry.Arches;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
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
    private static readonly WidgetStyle s_enclosing = s_ink with { Width = Some<Scalar>(1d), Dash = Broken, Opacity = Some<Scalar>(0.64d) };

    private static readonly Seq<ColorBinding> s_compass = [
        Active,
        Visible(new ColorBinding.Pair(Rgb(139, 65, 14), Rgb(240, 168, 108))),
        Visible(new ColorBinding.Pair(Rgb(77, 97, 20), Rgb(186, 206, 116))),
    ];

    // --- [PAINT]

    private static Unicolour Rgb(double red, double green, double blue) => new(ColourSpace.Rgb255, red, green, blue);

    internal static ColorBinding Visible(ColorBinding color, double ratio = 3d) => color.With(new ColorModifier.Legible(ratio));

    internal static ColorBinding Faded(ColorBinding color, double alpha) => color.With(new ColorModifier.Adjust { Alpha = alpha });

    public static Option<WidgetPaint> Wash(ColorBinding color, double light, double dark)
        => Some<WidgetPaint>(new ColorBinding.Pair(
            Faded(color, light),
            Faded(color, dark)));

    internal static WidgetPart Trace(Primitive primitive, WidgetStyle style) => Traces(style, primitive);
    private static WidgetPart Traces(WidgetStyle style, params Seq<Primitive> paths) => new(paths) { Role = WidgetRole.Trace, Style = style };

    public static Func<Complex, ColorBinding> CompassPaints(Seq<CircularArc> arcs) {
        HashMap<Complex, ColorBinding> paints = toHashMap(toSeq(arcs.Map(static arc => arc.Center).Distinct())
            .Map(static (center, index) => (center, s_compass[index % s_compass.Count])));
        return center => paints.Find(center).IfNone(Ink);
    }

    private static WidgetPart Label(Readout readout, ScalarPoint at, Seq<LabelPlace> places, Option<WidgetPaint> ink = default)
        => new(new Primitive.Label(readout, at) { Places = places, Priority = 40, Most = 40d }) {
            Role = WidgetRole.Measure, Style = new WidgetStyle { Ink = ink, Reveal = WidgetReveal.Always },
        };

    private static WidgetPart Crossed(ScalarPoint center, WidgetStyle style) => WidgetPart.Crosshair(center, 5d) with { Style = style with { Width = Some<Scalar>(1.6d) } };

    internal static bool OnAxis(Complex center) => double.Abs(center.Real) <= ArchProfile.Tolerance;

    internal static Complex Reflect(Complex at, double side) => new(side * at.Real, at.Imaginary);

    // --- [SETTING_OUT]

    public static Widget SettingOutOf(Arch arch) {
        (Seq<CompassStroke> strokes, Option<(Complex From, Complex To)> crown, bool traced) = arch.Shape.Compass();
        Func<Complex, ColorBinding> paint = CompassPaints(strokes.Filter(static stroke => !stroke.Enclosing).Map(static stroke => stroke.Arc));
        Widget marks = Monoid.combine(arch.Shape.Marks(arch.Section).Bind(mark =>
            (mark.Whole ? Seq(1d) : Seq(1d, -1d)).Map(side => Sided(arch, mark, side))));
        Widget struck = traced
            ? TracedProfile(arch, s_struck)
            : Monoid.combine(strokes.Map(stroke => stroke.Straight ? Snapped(arch, stroke) : Arced(arch, stroke, stroke.Enclosing ? Ink : paint(stroke.Arc.Center))));
        Widget bridge = crown.Map(segment =>
            (Widget)Trace(new Primitive.Path(arch.At(segment.From), arch.At(segment.To)), s_struck)).IfNone(Widget.Empty);
        return marks + struck + bridge;
    }

    public static Widget SettingOutBeside(Arch arch)
        => arch.Shape.Type.HasSkewback
            ? Widget.Empty
            : TracedProfile(arch, s_struck with { Width = Some<Scalar>(2d), Opacity = Some<Scalar>(0.7d) });

    private static Widget TracedProfile(Arch arch, WidgetStyle style) => Trace(new Primitive.Path(arch.Shape.Profile.Line.Sampled().Map(at => (ScalarPoint)arch.At(at)).Strict()), style);

    private static Widget Sided(Arch arch, Mark mark, double side) {
        WidgetStyle style = s_ink with {
            Dash = mark.Line switch {
                MarkLine.Struck => None,
                MarkLine.Guide => Broken,
                MarkLine.Extension => DashPattern.Of(2d, 4d),
                MarkLine.Chain => DashPattern.Of(0.1d, 4.5d),
            },
            Width = Some<Scalar>(mark.Line is MarkLine.Chain ? 2.4d : 1.1d),
            Opacity = Some<Scalar>((mark.Minor ? 0.34d : 0.62d) * (side > 0d ? 1d : 0.5d)),
        };
        ScalarPoint At(Complex at) => arch.At(Reflect(at, side));
        return mark switch {
            Mark.Trace { Through: var points, Length: var length } => Trace(new Primitive.Path(points.Map(At).Strict()), style)
                + Caption(At(points[points.Count / 2]), length),
            Mark.Point { At: var at } => new WidgetPart(new Primitive.Path(At(at))) {
                Role = WidgetRole.Modified,
                Style = style with { Extent = Some<Scalar>(2.6d), Width = Some<Scalar>(1.4d), Opacity = Some<Scalar>(side > 0d ? 1d : 0.5d) },
            } + Caption(At(at)),
            Mark.Measure measure when (measure.To - measure.From) is var direction && direction.Magnitude is > 0.004d and var length
                => Measured(arch, measure, style, side, direction / length, length),
            Mark.Measure => Widget.Empty,
            Mark.Angle angle => Opened(arch, angle, style, side),
        };

        Widget Caption(ScalarPoint at, Option<double> length = default)
            => mark.Subject.Filter(_ => side > 0d).Map(Said).Map(text => (Widget)Label(
                length.Map(held => Readout.Of($"{text} {Readout.Length(held * arch.Length)}")).IfNone(text), at, LabelPlace.Beside)).IfNone(Widget.Empty);
    }

    private static string Said(MarkSubject subject)
        => subject switch {
            MarkSubject.CenterDepth => "Center below the springing",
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

    private static Widget Measured(Arch arch, Mark.Measure mark, WidgetStyle style, double side, Complex direction, double length) {
        WidgetPart start = WidgetPart.Anchored(arch.At(Reflect(mark.From, side)));
        Complex normal = Complex.ImaginaryOne * direction;
        double across = mark.Side < 0 ? normal.Imaginary : normal.Real;
        Complex tick = Reflect(double.CopySign(1d, across) * normal, side);
        Complex shift = 18d * mark.Side * tick;
        Scalar unit = new Scalar.PointAt(start);
        ScalarPoint At(Complex at, double end = 0d) => ((ScalarPoint)arch.At(Reflect(at, side)))
            .Offset(arch.Facing, (shift.Real + tick.Real * end) * unit, (shift.Imaginary + tick.Imaginary * end) * unit);
        WidgetPart spine = Traces(style, [new Primitive.Path(At(mark.From), At(mark.To)),
            .. Seq(mark.From, mark.To).Map<Primitive>(end => new Primitive.Path(At(end, -4d), At(end, 4d)))]);
        return start + spine
            + (side > 0d ? Label(mark.Subject.Map(Said).Map(text => Readout.Of($"{text} {Readout.Length(length * arch.Length)}"))
                .IfNone(() => Readout.Length(length * arch.Length)),
                At((mark.From + mark.To) / 2d), LabelPlace.Beside) : Widget.Empty);
    }

    private static Widget Opened(Arch arch, Mark.Angle mark, WidgetStyle style, double side) {
        Rhino.Geometry.Plane plane = arch.Facing with { Origin = arch.At(Reflect(mark.At, side)) };
        WidgetPart vertex = WidgetPart.Anchored(plane.Origin);
        Scalar radius = (30d * new Scalar.PointAt(vertex)).Min(0.16d * arch.Length);
        double from = side > 0d ? mark.From : double.Pi - mark.From;
        double to = side > 0d ? mark.To : double.Pi - mark.To;
        return vertex
            + Trace(new Primitive.Sector(plane, radius, double.Min(from, to), double.Max(from, to)),
                style with { Width = Some<Scalar>(1.3d), Opacity = Some<Scalar>(side > 0d ? 1d : 0.5d) })
            + (side > 0d ? Label(
                Readout.Angle(double.Abs(to - from)),
                ScalarPoint.Polar(plane, 1.75d * radius, (from + to) / 2d), LabelPlace.Beside) : Widget.Empty);
    }

    private static Widget Snapped(Arch arch, CompassStroke stroke) {
        WidgetStyle style = stroke.Enclosing ? s_enclosing : s_struck;
        return Monoid.combine(Seq(1d, -1d).Map(side => (Widget)Trace(new Primitive.Path(arch.At(Reflect(stroke.Arc.Start, side)), arch.At(Reflect(stroke.Arc.End, side))),
            side > 0d ? style : style with { Opacity = Some(0.5d * style.Opacity.IfNone(1d)) })));
    }

    private static Widget Arced(Arch arch, CompassStroke stroke, ColorBinding paint) {
        CircularArc arc = stroke.Arc;
        PlanarCircle circle = arc.Circle;
        WidgetStyle style = (stroke.Enclosing ? s_enclosing : s_struck) with { Stroke = Some<WidgetPaint>(paint) };
        double start = double.Asin(double.Clamp((-arch.Stilt / arch.Length - circle.Center.Imaginary) / circle.Radius, -1d, 1d));
        return Monoid.combine(Seq((Side: 1d, Ends: stroke.FrontEnds), (Side: -1d, Ends: stroke.BackEnds)).Map(row => {
            Complex pole = Reflect(circle.Center, row.Side);
            Rhino.Geometry.Plane plane = arch.Facing with { Origin = arch.At(pole) };
            double from = Reflect(arc.Start - circle.Center, row.Side).Phase;
            double to = from + row.Side * arc.Sweep;
            WidgetStyle half = row.Side > 0d ? style : style with { Opacity = Some(0.5d * style.Opacity.IfNone(1d)) };
            Widget curve = Trace(new Primitive.Sector(plane, circle.Radius * arch.Length, double.Min(from, to), double.Max(from, to)), half);
            Widget continuation = circle.Radius <= 8d && (row.Side > 0d || !OnAxis(pole))
                ? Trace(new Primitive.Sector(plane, circle.Radius * arch.Length, start, double.Pi - start),
                    half with { Width = Some<Scalar>(1d), Dash = Broken, Opacity = Some(0.32d * half.Opacity.IfNone(1d)) })
                : Widget.Empty;
            return continuation + curve + (stroke.CenterInReach ? Radii(arch, circle, half, paint, row.Side, row.Ends) : Widget.Empty);
        }));
    }

    private static Widget Radii(Arch arch, PlanarCircle circle, WidgetStyle style, ColorBinding paint, double side, Seq<Complex> ends) {
        ScalarPoint At(Complex at) => arch.At(Reflect(at, side));
        ScalarPoint center = At(circle.Center);
        return Traces(style with { Width = Some<Scalar>(1d), Dash = DashPattern.Of(2d, 3d), Opacity = Some(0.64d * style.Opacity.IfNone(1d)) },
                   ends.Map<Primitive>(end => new Primitive.Path(center, At(end))))
             + (side > 0d && ends is [var first, ..] ? Label(Readout.Of($"R {Readout.Length(circle.Radius * arch.Length)}"),
                 center.Toward(At(first), 0.5d), LabelPlace.Beside, Some<WidgetPaint>(Visible(paint, 4.5d))) : Widget.Empty)
             + (side > 0d || !OnAxis(circle.Center) ? Crossed(center, style) : Widget.Empty);
    }

    // --- [STONEWORK]

    public static Widget Beds(Arch arch, RingSection section)
        => Traces(s_ink with { Width = Some<Scalar>(1.3d) },
            section.Beds.Tail.Init.Map<Primitive>(along => new Primitive.Path(arch.At(section.Inner(along)), arch.At(section.Outer(along)))));

    public static Widget Joints(Arch arch)
        => arch.Section.Map(section => {
            Seq<(Complex At, Complex Foot)> guides = section.JointCenters;
            return Beds(arch, section).Styled(new WidgetStyle { Opacity = Some<Scalar>(0.8d) })
                + Traces(s_ink with { Width = Some<Scalar>(1d), Opacity = Some<Scalar>(0.3d), HaloWidth = 0d },
                    guides.Map<Primitive>(guide => new Primitive.Path(arch.At(guide.Foot), arch.At(guide.At))))
                + new Widget(toSeq(guides.DistinctBy(static guide => guide.At)).Map(guide => Crossed(arch.At(guide.At), s_ink)));
        }).IfNone(Widget.Empty);

    public static Widget Plan(Arch arch)
        => arch.Footprint().Map(plan => {
            WidgetStyle edge = s_ink with { Width = Some<Scalar>(1.2d), Opacity = Some<Scalar>(0.8d) };
            WidgetStyle jamb = edge with { Opacity = Some<Scalar>(0.7d), Dash = Broken };
            return new WidgetPart(new Primitive.Path(plan.Front.From, plan.Front.To, plan.Back.To, plan.Back.From) { Closed = true }) {
                Role = WidgetRole.Sweep,
                Style = new WidgetStyle { Width = Some<Scalar>(0d), Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.08d), Reveal = WidgetReveal.Always },
            }
                + Traces(jamb, new Primitive.Path(plan.Front.From, plan.Back.From), new Primitive.Path(plan.Front.To, plan.Back.To))
                + Monoid.combine(Seq((Edge: plan.Front, Name: "Front"), (Edge: plan.Back, Name: "Back")).Map(row =>
                    Trace(new Primitive.Path(row.Edge.From, row.Edge.To), edge)
                    + Label(Readout.Of($"{row.Name} {Readout.Length(row.Edge.Length)}"), row.Edge.PointAt(0.5d), LabelPlace.Beside)));
        }).IfNone(Widget.Empty);

    // --- [PLACEMENT]

    public static Widget Aimed(PointMove move, ArchGround ground, ArchPlane placement) {
        Point3d at = ground.At(placement);
        (Vector3d along, Vector3d normal, _) = placement.Laid(ground);
        Rhino.Geometry.Plane plane = new(at, along, Vector3d.CrossProduct(normal, along));
        WidgetStyle ink = s_enclosing with { Stroke = Some<WidgetPaint>(Active) };
        WidgetPart center = WidgetPart.Anchored(at);
        Scalar unit = new Scalar.PointAt(center);
        Widget axes = center + Trace(new Primitive.Path(ScalarPoint.On(plane, -32d * unit, 0d), ScalarPoint.On(plane, 32d * unit, 0d)), ink)
            + Trace(new Primitive.Path(ScalarPoint.On(plane, 0d, -32d * unit), ScalarPoint.On(plane, 0d, 32d * unit)), ink);
        Widget snap = move.Snap.Bind(held => (held.At || held.Resolved).Map(marker => (Held: held, At: marker))).Map(mark =>
            (Widget)new WidgetPart(new Primitive.Path(mark.At)) {
                Role = WidgetRole.Caught,
                Style = s_ink with { Stroke = Some<WidgetPaint>(Caught), Point = PointStyle.Circle, Extent = Some<Scalar>(7d) },
            } + Label((mark.Held.Mode, mark.Held.ConstructionPoint) switch {
                (OsnapModes.None, true) => "Construction point",
                (OsnapModes.None, false) => "SmartTrack",
                (var mode, _) => mode.ToString(),
            }, mark.At, LabelPlace.Beside, Some<WidgetPaint>(Caught))).IfNone(Widget.Empty);
        return (WidgetPart.Crosshair(at, 7d) with {
            Role = WidgetRole.Line,
            Style = s_ink with { Stroke = Some<WidgetPaint>(Active), Width = Some<Scalar>(1.25d), OccludedOpacity = 1d },
        }) + axes + snap;
    }

    public static Widget Opening(Arch arch) => new(arch.Stood.Map(bay => {
        Seq<Complex> roof = bay.OpeningRoof;
        double floor = -bay.Stilt / bay.Length;
        Seq<ScalarPoint> outline = roof.Add(new Complex(roof[^1].Real, floor)).Add(new Complex(roof[0].Real, floor))
            .Map(at => (ScalarPoint)bay.At(at)).Strict();
        return Trace(new Primitive.Path(outline) { Closed = true }, s_enclosing with {
            Stroke = Some<WidgetPaint>(Active),
            Fill = WidgetStyleSheet.Tint(Active, 0.085d),
            OccludedOpacity = 0.55d,
        });
    }).Strict());
}
