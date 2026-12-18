using System.Globalization;
using System.Numerics;
using Arches.Masonry;
using Arches.Profiles;
using Rasm.Geometry;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rhino.Display;
using Rhino.DocObjects;
using SuperLinq;
using Wacton.Unicolour;

namespace Arches.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class GuideDrawing {

    // --- [PAINT]

    private static ColorBinding.Set Rgb(double red, double green, double blue) => new(new Unicolour(ColourSpace.Rgb255, red, green, blue));

    public static ColorBinding Mint { get; } = new ColorBinding.Pair(Rgb(0, 104, 102), Rgb(111, 226, 209));
    public static ColorBinding Ink { get; } = WidgetStyleSheet.Ink;
    public static ColorBinding Caught { get; } = WidgetStyleSheet.Captured.With(new ColorModifier.Legible(new ThemeKey.Ground(), 4.5d));
    public static ColorBinding Fault { get; } = new ColorBinding.Pair(Rgb(181, 31, 45), Rgb(255, 111, 106));

    public static Option<WidgetPaint> Wash(ColorBinding color, double light, double dark)
        => Some<WidgetPaint>(new ColorBinding.Pair(
            color.With(new ColorModifier.Adjust(ColorChannel.Alpha, light)),
            color.With(new ColorModifier.Adjust(ColorChannel.Alpha, dark))));

    private static readonly WidgetStyle s_ink = new() { Stroke = Some<WidgetPaint>(Ink), Ink = Some<WidgetPaint>(Ink), HaloWidth = 0d, Reveal = WidgetReveal.Always };
    private static readonly WidgetStyle s_struck = s_ink with { Stroke = Some<WidgetPaint>(Mint), Width = Some<Scalar>(1.55d) };
    private static readonly WidgetStyle s_enclosing = s_ink with { Width = Some<Scalar>(1d), Dash = Mark.Drawn, Opacity = Some<Scalar>(0.64d) };
    private static readonly Seq<ColorBinding> s_compass = [
        Mint,
        new ColorBinding.Pair(Rgb(139, 65, 14), Rgb(240, 168, 108)),
        new ColorBinding.Pair(Rgb(77, 97, 20), Rgb(186, 206, 116)),
    ];

    private static WidgetPart Trace(Primitive primitive, WidgetStyle style) => new(primitive) { Role = WidgetRole.Trace, Style = style };

    public static HashMap<Complex, ColorBinding> CompassPaints(Seq<CircularArc> arcs)
        => toHashMap(toSeq(arcs.Map(static arc => arc.Center).Distinct()).Map(static (center, index) => (center, s_compass[index % s_compass.Count])));

    private static WidgetPart Label(Readout readout, ScalarPoint at, Seq<LabelPlace> places, Option<WidgetPaint> ink = default)
        => new(new Primitive.Label(readout, at) { Places = places, Priority = 40, Most = 40d }) {
            Role = WidgetRole.Measure, Style = new WidgetStyle { Ink = ink, Reveal = WidgetReveal.Always },
        };

    private static WidgetPart Crossed(ScalarPoint center, WidgetStyle style) => WidgetPart.Crosshair(center, 5d) with { Style = style with { Width = Some<Scalar>(1.6d) } };

    // --- [SETTING_OUT]

    public static Widget SettingOutOf(Arch arch) {
        (Seq<(CircularArc Arc, bool Enclosing, Seq<Complex> FrontEnds, Seq<Complex> BackEnds)> arcs,
            Option<(Complex From, Complex To)> crown, bool traced) = SettingOut.Compass(arch);
        HashMap<Complex, ColorBinding> paints = CompassPaints(arcs.Filter(static row => !row.Enclosing).Map(static row => row.Arc));
        Widget marks = Monoid.combine(SettingOut.Marks(arch).Map(mark => Monoid.combine((mark.Whole ? Seq(1d) : Seq(1d, -1d)).Map(side => Sided(arch, mark, side)))));
        Widget struck = traced
            ? TracedProfile(arch, s_struck)
            : Monoid.combine(arcs.Map(row => Arced(arch, row.Arc,
                row.Enclosing ? s_enclosing : s_struck with { Stroke = Some<WidgetPaint>(paints.Find(row.Arc.Center).IfNone(Mint)) },
                row.FrontEnds, row.BackEnds)));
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
            Mark.Trace { Through: var through, Length: var length } =>
                Trace(new Primitive.Path(through.Map(At).Strict()), style)
                + (side > 0d ? mark.Caption.Map(caption => (Widget)Label(
                    length.Map(held => Readout.Of($"{caption} {Readout.Length(held * arch.Length)}")).IfNone(caption),
                    At(through[through.Count / 2]), LabelPlace.Beside)).IfNone(Widget.Empty) : Widget.Empty),
            Mark.Point { At: var at } =>
                new WidgetPart(new Primitive.Path(At(at))) {
                    Role = WidgetRole.Modified,
                    Style = style with { Extent = Some<Scalar>(2.6d), Width = Some<Scalar>(1.4d), Opacity = Some<Scalar>(side > 0d ? 1d : 0.5d) },
                }
                + (side > 0d ? mark.Caption.Map(caption => (Widget)Label(caption, At(at), LabelPlace.Beside)).IfNone(Widget.Empty) : Widget.Empty),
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

    private static Widget Arced(Arch arch, CircularArc arc, WidgetStyle style, Seq<Complex> front, Seq<Complex> back) {
        PlanarCircle circle = arc.Circle;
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
                    s_ink with { Width = Some<Scalar>(1d), Stroke = Wash(Ink, 0.36d, 0.32d) })
                : Widget.Empty;
            return continuation + curve + (SettingOut.Near(circle.Radius) ? Radii(arch, circle, half, row.Side, row.Ends) : Widget.Empty);
        }));
    }

    private static Widget Radii(Arch arch, PlanarCircle circle, WidgetStyle style, double side, Seq<Complex> ends) {
        ScalarPoint At(Complex at) => arch.At(SettingOut.Reflect(at, side));
        ScalarPoint center = At(circle.Center);
        return Monoid.combine(ends.Map(end => (Widget)Trace(new Primitive.Path(center, At(end)),
                   style with { Width = Some<Scalar>(1d), Dash = (2d, 3d), Opacity = Some(0.64d * style.Opacity.IfNone(1d)) })))
             + (side > 0d && ends is [var first, ..] ? Label(Readout.Of($"R {Readout.Length(circle.Radius * arch.Length)}"),
                 center.Toward(At(first), 0.5d), LabelPlace.Beside, style.Stroke) : Widget.Empty)
             + (side > 0d || !SettingOut.Axis(circle.Center) ? Crossed(center, style) : Widget.Empty);
    }

    // --- [JOINTS_AND_PLAN]

    public static Widget Beds(Arch arch, RingSection section)
        => new(SettingOut.Beds(section).Map(bed => Trace(new Primitive.Path(arch.At(bed.Inner), arch.At(bed.Outer)),
            s_ink with { Width = Some<Scalar>(1.3d) })).Strict());

    public static Widget Joints(Arch arch)
        => arch.Section.Map(section => {
            Seq<(Complex At, Complex Foot)> guides = SettingOut.JointCenters(arch, section);
            return Beds(arch, section).Styled(new WidgetStyle { Opacity = Some<Scalar>(0.8d) })
                + new Widget(guides.Map(guide => Trace(new Primitive.Path(arch.At(guide.Foot), arch.At(guide.At)),
                        s_ink with { Width = Some<Scalar>(1d), Opacity = Some<Scalar>(0.3d), HaloWidth = 0d }))
                    + toSeq(guides.DistinctBy(static guide => guide.At)).Map(guide => Crossed(arch.At(guide.At), s_ink)));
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
                    + Label(Readout.Length(line.Length), line.PointAt(0.5d), LabelPlace.Beside)));
        }).IfNone(Widget.Empty);

    // --- [THRUST]

    private const double Leeway = 2e-3;

    private const double Edged = 0.93;

    private static readonly Seq<(double Most, ColorBinding.Set Paint, double Fill)> s_strains = [
        ((double)ThrustBand.MiddleThird + Leeway, Rgb(31, 83, 140), 0d),
        ((double)ThrustBand.Ring + 0.01d, Rgb(153, 82, 19), 0d),
        (double.PositiveInfinity, Rgb(189, 31, 55), 1d),
    ];

    private static readonly WidgetStyle s_thrust = new() {
        Width = Some<Scalar>(1.7d), Halo = WidgetStyleSheet.Tint(Rgb(247, 250, 255), 0.8d), HaloWidth = 0.75d, Reveal = WidgetReveal.Always,
    };

    private static readonly WidgetStyle s_band = new() { Width = Some<Scalar>(0d), Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0.13d), Reveal = WidgetReveal.Always };

    private static readonly ColorBinding s_forcePole = new ColorBinding.Pair(Rgb(26, 72, 151), Rgb(148, 197, 255));

    public static (double Most, ColorBinding.Set Paint, double Fill) Strained(double strain) => s_strains.Find(row => strain <= row.Most).IfNone(s_strains[^1]);

    public static Widget ThrustOf(Standing standing, Arch arch) {
        Widget line = new(TracedThrust(standing, arch).Map(static segment => new WidgetPart(new Primitive.Geometry(segment.Line)) {
            Role = WidgetRole.Line, Style = s_thrust with { Stroke = Some<WidgetPaint>(segment.Paint) },
        }).Strict());
        return new WidgetPart(new Primitive.Path(standing.Band.Map(at => (ScalarPoint)arch.At(at)).Strict()) { Closed = true }) { Role = WidgetRole.Sweep, Style = s_band }
            + line
            + new Widget(standing.Line.Joints.Filter(static joint => joint.Normal <= 0d || double.Abs(joint.Eccentricity) > Edged).Map(joint => {
                (_, ColorBinding.Set paint, double fill) = Strained(joint.Normal <= 0d ? double.PositiveInfinity : double.Abs(joint.Eccentricity));
                return new WidgetPart(new Primitive.Path(arch.At(joint.At))) {
                    Role = WidgetRole.Modified,
                    Style = new WidgetStyle {
                        Point = fill is 0d ? PointStyle.Circle : PointStyle.RoundDot,
                        Stroke = Some<WidgetPaint>(paint), Fill = WidgetStyleSheet.Tint(paint, fill),
                        Width = Some<Scalar>(1.5d), Extent = Some<Scalar>(2.8d),
                    },
                };
            }).Strict());
    }

    public static Seq<(ColorBinding.Set Paint, Curve Line)> TracedThrust(Standing standing, Arch arch) {
        using PolylineCurve line = new(standing.Line.Polygon.Vertices.Map(arch.At));
        Seq<(JointThrust Joint, double Station)> stations = standing.Line.Joints.Choose(joint =>
            line.ClosestPoint(arch.At(joint.At), out double station) ? Some((joint, station)) : None).Strict();
        return toSeq(stations.Zip(stations.Tail, static (near, far) => (
                Strained(double.Min(near.Joint.Normal, far.Joint.Normal) <= 0d ? double.PositiveInfinity
                    : (double.Abs(near.Joint.Eccentricity) + double.Abs(far.Joint.Eccentricity)) / 2d).Paint,
                Start: near.Station, End: far.Station))
            .GroupAdjacent(static span => span.Paint))
            .Choose(run => Optional(line.Trim(run.First().Start, run.Last().End)).Map(piece => (run.Key, piece))).Strict();
    }

    public static Widget ThrustPush(Standing standing, Arch arch, Scalar shown) {
        Seq<JointThrust> joints = standing.Line.Joints;
        Seq<Arch> bays = arch.Stood;
        Readout ratio = Readout.Of(double.Abs(standing.Push), Scale.Percent.Notation);
        Readout thrust = standing.Push < 0d ? Readout.Of($"Horizontal pull {ratio} of weight") : Readout.Of($"Horizontal push {ratio} of weight");
        double scale = 68d / double.Max(standing.Weight, double.Max(Complex.Abs(joints[0].Force), Complex.Abs(joints[^1].Force)));
        Widget bearings = Monoid.combine(Seq((Bay: bays[0], Joint: joints[0], Side: -1d), (Bay: bays[^1], Joint: joints[^1], Side: 1d)).Map(row => {
            Rhino.Geometry.Plane face = row.Bay.Facing;
            Point3d springing = row.Bay.At(row.Joint.At);
            Complex force = row.Side * row.Joint.Force;
            Vector3d direction = force.Real * face.XAxis + force.Imaginary * face.YAxis;
            Rhino.Geometry.Plane bearing = new(springing, direction, Vector3d.CrossProduct(face.ZAxis, direction));
            ScalarPoint tip = new(scale * Complex.Abs(force), 0d, 0d);
            return new WidgetPart(new Primitive.Path(ScalarPoint.Origin, tip) { End = DimensionStyle.ArrowType.SolidTriangle }) {
                Frame = new PartFrame.Sized(bearing), Role = WidgetRole.Line,
                Style = s_ink with { Width = Some<Scalar>(1.5d), Stroke = Some<WidgetPaint>(ForcePaint(row.Joint)), Extent = Some<Scalar>(6d) },
            } + (Label(thrust, ScalarPoint.Origin, [
                new LabelPlace(new Vector2d(13d * row.Side, 8d)) {
                    Horizontal = row.Side < 0d ? TextHorizontalAlignment.Right : TextHorizontalAlignment.Left, Vertical = TextVerticalAlignment.Bottom,
                },
                .. LabelPlace.Beside,
            ]) with { Frame = new PartFrame.Facing(springing) });
        }));
        (Widget plot, Scalar near) = standing.Push is 0d
            ? (Widget.Empty, (Scalar)0d)
            : Polygon(standing, bays[0], bays.Count > 1);
        Widget line = Monoid.combine(bays.Map(bay => ThrustOf(standing, bay)));
        return (line + bearings + plot).While(shown.Max(near));
    }

    private static ColorBinding ForcePaint(JointThrust joint)
        => Strained(joint.Normal <= 0d ? double.PositiveInfinity : double.Abs(joint.Eccentricity)).Paint.With(new ColorModifier.Legible(new ThemeKey.Ground(), 3d));

    private static (Widget Plot, Scalar Near) Polygon(Standing standing, Arch arch, bool repeated) {
        Seq<JointThrust> joints = standing.Line.Joints;
        Rhino.Geometry.Plane face = arch.Facing;
        WidgetPart foot = WidgetPart.Anchored(face.Origin);
        WidgetPart crown = WidgetPart.Anchored(arch.Top);
        WidgetPart extrados = WidgetPart.Anchored(arch.Section.Map(section => arch.At(section.Outer(1d))).IfNone(arch.Top));
        WidgetPart left = WidgetPart.Anchored(face.PointAt(-arch.Length / 2d, 0d));
        WidgetPart right = WidgetPart.Anchored(face.PointAt(arch.Length / 2d, 0d));
        ScalarPoint start = ScalarPoint.OnScreen(foot);
        ScalarPoint apex = ScalarPoint.OnScreen(crown);
        Scalar top = ScalarPoint.OnScreen(extrados).Y;
        Scalar rise = (start.Y - apex.Y).Max(apex.Y - start.Y);
        Scalar room = ScalarPoint.OnScreen(left).Distance(ScalarPoint.OnScreen(right));
        ScalarPoint topLeft = ScalarPoint.AtViewport(UnitPoint.Start);
        ScalarPoint bottomRight = ScalarPoint.AtViewport(UnitPoint.BottomTrailing);
        Scalar available = (bottomRight.X - topLeft.X - 56d).Max(0d);
        Scalar height = (rise * 0.43d).Max(room * 0.18d).Min(132d).Min((room * 0.84d).Min(available) / double.Abs(standing.Push));
        Scalar width = height * standing.Push;
        Scalar reach = (height * double.Abs(standing.Push) / 2d + 10d).Max(76d);
        ScalarPoint inside = start.Toward(apex, 0.43d);
        Scalar below = start.Y.Max(apex.Y).Max(top) + height / 2d + 20d;
        Scalar above = start.Y.Min(apex.Y).Min(top) - height / 2d - 42d;
        Scalar outside = (below + height / 2d + 46d <= bottomRight.Y).Choose(below, above);
        Scalar centerX = inside.X.Max(topLeft.X + reach + 12d).Min(bottomRight.X - reach - 12d);
        Scalar centerY = (rise >= height + 54d).Choose(inside.Y, outside);
        Scalar shown = (height >= 18d) * (room >= 96d) * (centerX - reach >= topLeft.X + 12d)
            * (centerY - height / 2d >= topLeft.Y + 30d) * (centerY + height / 2d + 46d <= bottomRight.Y);
        Scalar x = centerX - start.X;
        Scalar y = start.Y - centerY;
        PartFrame frame = new PartFrame.Facing(face.Origin);
        ColorBinding ground = new ColorBinding.Inherit(new ThemeKey.Ground(), []);
        ColorBinding quiet = Ink.With(new ColorModifier.Mix(ground, 0.22d));
        double bottom = double.Min(joints[0].Force.Imaginary, joints[^1].Force.Imaginary);
        double total = double.Max(joints[0].Force.Imaginary, joints[^1].Force.Imaginary) - bottom;
        Scalar Ordinate(double vertical) => y - height / 2d + height * ((vertical - bottom) / total);
        ScalarPoint pole = new(x - width / 2d, Ordinate(0d), 0d);
        ScalarPoint Edge(double vertical) => new(x + width / 2d, Ordinate(vertical), 0d);
        Seq<ColorBinding> paints = joints.Map(ForcePaint).Strict();
        Seq<WidgetPart> anchors = joints.Zip(paints, (joint, paint) => WidgetPart.Anchored(arch.At(joint.At)) with {
            Style = s_ink with { Stroke = Some<WidgetPaint>(paint), Fill = WidgetStyleSheet.Tint(paint, 0d) },
        }).Strict();
        Seq<PlotPoint> points = joints.Map((joint, index) => {
            string station = index == joints.Count - 1 ? "Right bearing" : index is 0 ? "Left bearing" : string.Create(CultureInfo.CurrentCulture, $"Joint {index}");
            Readout magnitude = Readout.Of($"{station}  {Readout.Of(Complex.Abs(joint.Force) / standing.Weight, Scale.Percent.Notation)} of weight");
            Readout offset = (joint.Normal, double.Abs(joint.Eccentricity)) switch {
                ( <= 0d, _) => "No compression",
                (_, var eccentricity) when eccentricity > (double)ThrustBand.Ring => "Thrust outside bed",
                (_, <= Leeway) => "Centered in bed",
                (_, var eccentricity) => Readout.Of($"{Readout.Of(eccentricity / 2d, Scale.Percent.Notation)} toward {(joint.Eccentricity < 0d ? "intrados" : "extrados")}"),
            };
            return new PlotPoint(Edge(joint.Force.Imaginary), (anchors[index], magnitude + "\n" + offset));
        }).Strict();
        ViewportPlot plot = new(frame, points) {
            HoverRadius = 42d,
            Marker = Some<Func<WidgetPart, Scalar, WidgetPart>>((anchor, lit) => new(new Primitive.Path(ScalarPoint.Of(anchor))) {
                Role = WidgetRole.Modified,
                Style = anchor.Style with { Point = PointStyle.Circle, Extent = Some(8d + 3d * lit), Width = Some<Scalar>(1.5d) },
            }),
            Caption = Some<(Readout, Func<Readout, WidgetPart>)>((repeated ? "Joint forces per bay" : "Joint forces", caption =>
                new(new Primitive.Label(caption, new ScalarPoint(x, y - height / 2d - 16d, 0d)) { Places = LabelPlace.Near, Priority = 40, Most = 40d }) {
                    Role = WidgetRole.Content, Style = new WidgetStyle { FontSize = Some<Scalar>(11.5d), Weight = Font.FontWeight.Normal },
                })),
        };
        Widget rays = plot.Draw((point, index, lit) => {
            ColorBinding paint = paints[index];
            bool bearing = index is 0 || index == points.Count - 1;
            Scalar opacity = bearing ? 0.86d + 0.14d * lit : 0.38d + 0.62d * lit;
            return [
                new(new Primitive.Path(pole, point.At)) {
                    Style = s_ink with { Stroke = Some<WidgetPaint>(paint), Width = Some((bearing ? 1.5d : 0.9d) + 1.4d * lit), Opacity = Some(opacity), OccludedOpacity = 1d },
                },
                new(new Primitive.Path(point.At)) {
                    Role = WidgetRole.Modified,
                    Style = s_ink with {
                        Point = bearing ? PointStyle.Diamond : PointStyle.RoundDot, Stroke = Some<WidgetPaint>(paint), Fill = Some<WidgetPaint>(paint),
                        Extent = Some((bearing ? 6d : 3.5d) + 3d * lit), Opacity = Some(opacity), OccludedOpacity = 1d,
                    },
                },
            ];
        });
        ScalarPoint center = new(x, y, 0d);
        WidgetPart backdrop = new(new Primitive.Path(
            new ScalarPoint(x - reach, y - height / 2d - 32d, 0d), new ScalarPoint(x + reach, y - height / 2d - 32d, 0d),
            new ScalarPoint(x + reach, y + height / 2d + 12d, 0d), new ScalarPoint(x - reach, y + height / 2d + 12d, 0d)) { Closed = true }) {
            Frame = frame,
            Style = new WidgetStyle { Width = Some<Scalar>(0d), Fill = Wash(ground, 0.70d, 0.58d), HaloWidth = 0d, Reveal = WidgetReveal.Always, OccludedOpacity = 1d },
        };
        Scalar distance = new Scalar.Proximity(backdrop) { At = center };
        Widget diagram = new Widget(Seq(foot, crown, extrados, left, right) + anchors)
            + (backdrop + new WidgetPart(new Primitive.Path(points[0].At, points[^1].At)) {
                Frame = frame, Style = s_ink with { Stroke = Some<WidgetPaint>(quiet), Width = Some<Scalar>(1.15d), Opacity = Some<Scalar>(0.64d), OccludedOpacity = 1d },
            } + rays + new WidgetPart(new Primitive.Path(pole)) {
                Frame = frame, Role = WidgetRole.Modified,
                Style = s_ink with {
                    Point = PointStyle.RoundDot,
                    Stroke = Some<WidgetPaint>(s_forcePole),
                    Fill = Some<WidgetPaint>(s_forcePole),
                    Extent = Some<Scalar>(4.8d),
                    OccludedOpacity = 1d,
                },
            }).While(shown);
        return (diagram, shown * (distance < reach.Max(height / 2d) + plot.HoverRadius / 2d));
    }

    // --- [PLACEMENT]

    public static Widget Aimed(PointMove move, string prompt)
        => (WidgetPart.Crosshair(move.At, 7d) with {
            Role = WidgetRole.Line,
            Style = new WidgetStyle { Width = Some<Scalar>(1.2d), OccludedOpacity = 1d, Reveal = WidgetReveal.Always },
        })
            + new WidgetPart(new Primitive.Label(
                move.Face.Filter(static hit => WallOpening.Walled(hit.Object, hit.Plane))
                    .Map(static hit => Readout.Of($"On the wall, {Readout.Length(WallOpening.Thickness(hit.Object, hit.Frame))} thick")).IfNone(prompt),
                move.At) {
                Places = [new LabelPlace(new Vector2d(18d, -16d)) { Horizontal = TextHorizontalAlignment.Left, Vertical = TextVerticalAlignment.Top }],
            }) { Role = WidgetRole.Readout };
}
