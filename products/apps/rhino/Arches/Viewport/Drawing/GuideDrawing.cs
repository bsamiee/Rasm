using Rasm.RhinoCommon.Widgets.Drawing;
using System.Numerics;
using Arches.Masonry;
using Arches.Placement;
using Arches.Profiles;
using Rasm.Geometry.Curves;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Wacton.Unicolour;

namespace Arches.Viewport;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class GuideDrawing {

    // --- [PAINT]

    private static ColorBinding.Set Rgb(double red, double green, double blue) => new(new Unicolour(ColourSpace.Rgb255, red, green, blue));

    public static ColorBinding Ground { get; } = new ColorBinding.Inherit(new ThemeKey.Ground(), []);
    public static ColorBinding Ink { get; } = WidgetStyleSheet.Ink;
    public static ColorBinding Active { get; } = Visible(WidgetStyleSheet.Captured.With(new ColorModifier.Tint(
        new Unicolour(ColourSpace.Rgb255, 254d, 170d, 232d), new Unicolour(ColourSpace.Rgb255, 200d, 60d, 160d))), 4.5d);
    public static ColorBinding Fault { get; } = WidgetStyleSheet.Refused;

    internal static ColorBinding Visible(ColorBinding color, double ratio = 3d) => color.With(new ColorModifier.Legible(new ThemeKey.Ground(), ratio));

    internal static ColorBinding Faded(ColorBinding color, double alpha) => color.With(new ColorModifier.Adjust(ColorChannel.Alpha, alpha));

    public static Option<WidgetPaint> Wash(ColorBinding color, double light, double dark)
        => Some<WidgetPaint>(new ColorBinding.Pair(
            Faded(color, light),
            Faded(color, dark)));

    private static readonly WidgetStyle s_ink = new() {
        Stroke = Some<WidgetPaint>(Ink), Ink = Some<WidgetPaint>(Ink), HaloWidth = 0d, Depth = WidgetDepth.XRay,
        OccludedOpacity = 0.28d, OccludedDash = Mark.Drawn, Reveal = WidgetReveal.Always,
    };
    private static readonly WidgetStyle s_struck = s_ink with { Width = Some<Scalar>(1.55d) };
    private static readonly WidgetStyle s_enclosing = s_ink with { Width = Some<Scalar>(1d), Dash = Mark.Drawn, Opacity = Some<Scalar>(0.64d) };
    private static readonly Seq<ColorBinding> s_compass = [
        Visible(new ColorBinding.Pair(Rgb(0, 104, 102), Rgb(96, 203, 192))),
        Visible(new ColorBinding.Pair(Rgb(139, 65, 14), Rgb(240, 168, 108))),
        Visible(new ColorBinding.Pair(Rgb(77, 97, 20), Rgb(186, 206, 116))),
    ];

    private static WidgetPart Trace(Primitive primitive, WidgetStyle style) => Traces(style, primitive);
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

    // --- [SETTING_OUT]

    public static Widget SettingOutOf(Arch arch) {
        (Seq<(CircularArc Arc, bool Enclosing, Seq<Complex> FrontEnds, Seq<Complex> BackEnds)> arcs,
            Option<(Complex From, Complex To)> crown, bool traced) = SettingOut.Compass(arch);
        Func<Complex, ColorBinding> paint = CompassPaints(arcs.Filter(static row => !row.Enclosing).Map(static row => row.Arc));
        Widget marks = Monoid.combine(SettingOut.Marks(arch).Bind(mark =>
            (mark.Whole ? Seq(1d) : Seq(1d, -1d)).Map(side => Sided(arch, mark, side))));
        Widget struck = traced
            ? TracedProfile(arch, s_struck)
            : Monoid.combine(arcs.Map(row => Arced(arch, row.Arc, row.Enclosing ? Ink : paint(row.Arc.Center), row.Enclosing, row.FrontEnds, row.BackEnds)));
        Widget bridge = crown.Map(segment =>
            (Widget)Trace(new Primitive.Path(arch.At(segment.From), arch.At(segment.To)), s_struck)).IfNone(Widget.Empty);
        return marks + struck + bridge;
    }

    public static Widget SettingOutBeside(Arch arch)
        => arch.Shape.Type.Focus.IsSome
            ? Widget.Empty
            : TracedProfile(arch, s_struck with { Width = Some<Scalar>(2d), Opacity = Some<Scalar>(0.7d) });

    private static Widget TracedProfile(Arch arch, WidgetStyle style) => Trace(new Primitive.Path(arch.Shape.Profile.Line.Sampled().Map(at => (ScalarPoint)arch.At(at)).Strict()), style);

    private static Widget Sided(Arch arch, Mark mark, double side) {
        WidgetStyle style = s_ink with {
            Dash = mark.Dash,
            Width = Some<Scalar>(mark.Width),
            Opacity = Some<Scalar>(mark.Opacity.IfNone(0.62d) * (side > 0d ? 1d : 0.5d)),
            HaloWidth = mark.Opacity.Map(static _ => 0d),
        };
        ScalarPoint At(Complex at) => arch.At(SettingOut.Reflect(at, side));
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
            => mark.Caption.Filter(_ => side > 0d).Map(text => (Widget)Label(
                length.Map(held => Readout.Of($"{text} {Readout.Length(held * arch.Length)}")).IfNone(text), at, LabelPlace.Beside)).IfNone(Widget.Empty);
    }

    private static Widget Measured(Arch arch, Mark.Measure mark, WidgetStyle style, double side, Complex direction, double length) {
        WidgetPart start = WidgetPart.Anchored(arch.At(SettingOut.Reflect(mark.From, side)));
        Complex normal = Complex.ImaginaryOne * direction;
        double across = mark.Away < 0d ? normal.Imaginary : normal.Real;
        Complex tick = SettingOut.Reflect(double.CopySign(1d, across) * normal, side);
        Complex shift = mark.Away * tick;
        Scalar unit = new Scalar.PointAt(start);
        ScalarPoint At(Complex at, double end = 0d) => ((ScalarPoint)arch.At(SettingOut.Reflect(at, side)))
            .Offset(arch.Facing, (shift.Real + tick.Real * end) * unit, (shift.Imaginary + tick.Imaginary * end) * unit);
        WidgetPart spine = Traces(style, [new Primitive.Path(At(mark.From), At(mark.To)),
            .. Seq(mark.From, mark.To).Map<Primitive>(end => new Primitive.Path(At(end, -4d), At(end, 4d)))]);
        return start + spine
            + (side > 0d ? Label(mark.Caption.Map(text => Readout.Of($"{text} {Readout.Length(length * arch.Length)}"))
                .IfNone(() => Readout.Length(length * arch.Length)),
                At((mark.From + mark.To) / 2d), LabelPlace.Beside) : Widget.Empty);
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
                Readout.Angle(double.Abs(to - from)),
                ScalarPoint.Polar(plane, 1.75d * radius, (from + to) / 2d), LabelPlace.Beside) : Widget.Empty);
    }

    private static Widget Arced(Arch arch, CircularArc arc, ColorBinding paint, bool enclosing, Seq<Complex> front, Seq<Complex> back) {
        PlanarCircle circle = arc.Circle;
        WidgetStyle style = (enclosing ? s_enclosing : s_struck) with { Stroke = Some<WidgetPaint>(paint) };
        double start = double.Asin(double.Clamp((-arch.Stilt / arch.Length - circle.Center.Imaginary) / circle.Radius, -1d, 1d));
        return Monoid.combine(Seq((Side: 1d, Ends: front), (Side: -1d, Ends: back)).Map(row => {
            Complex pole = SettingOut.Reflect(circle.Center, row.Side);
            Rhino.Geometry.Plane plane = arch.Facing with { Origin = arch.At(pole) };
            double from = SettingOut.Reflect(arc.Start - circle.Center, row.Side).Phase;
            double to = from + row.Side * arc.Sweep;
            WidgetStyle half = row.Side > 0d ? style : style with { Opacity = Some(0.5d * style.Opacity.IfNone(1d)) };
            Widget curve = Trace(new Primitive.Sector(plane, circle.Radius * arch.Length, double.Min(from, to), double.Max(from, to)), half);
            Widget continuation = circle.Radius <= 8d && (row.Side > 0d || !SettingOut.Axis(pole))
                ? Trace(new Primitive.Sector(plane, circle.Radius * arch.Length, start, double.Pi - start),
                    half with { Width = Some<Scalar>(1d), Dash = Mark.Drawn, Opacity = Some(0.32d * half.Opacity.IfNone(1d)) })
                : Widget.Empty;
            return continuation + curve + (SettingOut.Near(circle.Radius) ? Radii(arch, circle, half, paint, row.Side, row.Ends) : Widget.Empty);
        }));
    }

    private static Widget Radii(Arch arch, PlanarCircle circle, WidgetStyle style, ColorBinding paint, double side, Seq<Complex> ends) {
        ScalarPoint At(Complex at) => arch.At(SettingOut.Reflect(at, side));
        ScalarPoint center = At(circle.Center);
        return Traces(style with { Width = Some<Scalar>(1d), Dash = DashPattern.Of(2d, 3d), Opacity = Some(0.64d * style.Opacity.IfNone(1d)) },
                   ends.Map<Primitive>(end => new Primitive.Path(center, At(end))))
             + (side > 0d && ends is [var first, ..] ? Label(Readout.Of($"R {Readout.Length(circle.Radius * arch.Length)}"),
                 center.Toward(At(first), 0.5d), LabelPlace.Beside, Some<WidgetPaint>(Visible(paint, 4.5d))) : Widget.Empty)
             + (side > 0d || !SettingOut.Axis(circle.Center) ? Crossed(center, style) : Widget.Empty);
    }

    // --- [JOINTS_AND_PLAN]

    public static Widget Beds(Arch arch, RingSection section)
        => Traces(s_ink with { Width = Some<Scalar>(1.3d) },
            SettingOut.Beds(section).Map<Primitive>(bed => new Primitive.Path(arch.At(bed.Inner), arch.At(bed.Outer))));

    public static Widget Joints(Arch arch)
        => arch.Section.Map(section => {
            Seq<(Complex At, Complex Foot)> guides = SettingOut.JointCenters(arch, section);
            return Beds(arch, section).Styled(new WidgetStyle { Opacity = Some<Scalar>(0.8d) })
                + Traces(s_ink with { Width = Some<Scalar>(1d), Opacity = Some<Scalar>(0.3d), HaloWidth = 0d },
                    guides.Map<Primitive>(guide => new Primitive.Path(arch.At(guide.Foot), arch.At(guide.At))))
                + new Widget(toSeq(guides.DistinctBy(static guide => guide.At)).Map(guide => Crossed(arch.At(guide.At), s_ink)));
        }).IfNone(Widget.Empty);

    public static Widget Plan(Arch arch)
        => SettingOut.Footprint(arch).Map(plan => {
            WidgetStyle edge = s_ink with { Width = Some<Scalar>(1.2d), Opacity = Some<Scalar>(0.8d) };
            WidgetStyle jamb = edge with { Opacity = Some<Scalar>(0.7d), Dash = Mark.Drawn };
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
                Style = s_ink with { Stroke = Some<WidgetPaint>(Active), Point = PointStyle.Circle, Extent = Some<Scalar>(7d) },
            } + Label((mark.Held.Mode, mark.Held.ConstructionPoint) switch {
                (OsnapModes.None, true) => "Construction point",
                (OsnapModes.None, false) => "SmartTrack",
                (var mode, _) => mode.ToString(),
            }, mark.At, LabelPlace.Beside, Some<WidgetPaint>(Active))).IfNone(Widget.Empty);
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
