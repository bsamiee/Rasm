using System.Numerics;
using Arches.Masonry;
using Arches.Profiles;
using Rasm.Geometry;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using SuperLinq;
using Wacton.Unicolour;

namespace Arches.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class GuideDrawing {

    // --- [PAINT]

    private static ColorBinding.Set Rgb(double red, double green, double blue) => new(new Unicolour(ColourSpace.Rgb255, red, green, blue));

    public static ColorBinding Ground { get; } = new ColorBinding.Inherit(new ThemeKey.Ground(), []);
    public static ColorBinding Ink { get; } = WidgetStyleSheet.Ink;
    public static ColorBinding Active { get; } = Visible(WidgetStyleSheet.Captured.With(new ColorModifier.Tint(
        new Unicolour(ColourSpace.Rgb255, 254d, 170d, 232d), new Unicolour(ColourSpace.Rgb255, 200d, 60d, 160d))), 4.5d);
    public static ColorBinding Compression { get; } = Visible(new ColorBinding.Pair(Rgb(27, 83, 152), Rgb(116, 182, 255)));
    public static ColorBinding Fault { get; } = WidgetStyleSheet.Refused;

    private static ColorBinding Visible(ColorBinding color, double ratio = 3d) => color.With(new ColorModifier.Legible(new ThemeKey.Ground(), ratio));

    public static Option<WidgetPaint> Wash(ColorBinding color, double light, double dark)
        => Some<WidgetPaint>(new ColorBinding.Pair(
            color.With(new ColorModifier.Adjust(ColorChannel.Alpha, light)),
            color.With(new ColorModifier.Adjust(ColorChannel.Alpha, dark))));

    private static readonly WidgetStyle s_ink = new() { Stroke = Some<WidgetPaint>(Ink), Ink = Some<WidgetPaint>(Ink), HaloWidth = 0d, Reveal = WidgetReveal.Always };
    private static readonly WidgetStyle s_struck = s_ink with { Width = Some<Scalar>(1.55d) };
    private static readonly WidgetStyle s_enclosing = s_ink with { Width = Some<Scalar>(1d), Dash = Mark.Drawn, Opacity = Some<Scalar>(0.64d) };
    private static readonly Seq<ColorBinding> s_compass = [
        Visible(new ColorBinding.Pair(Rgb(0, 104, 102), Rgb(96, 203, 192))),
        Visible(new ColorBinding.Pair(Rgb(139, 65, 14), Rgb(240, 168, 108))),
        Visible(new ColorBinding.Pair(Rgb(77, 97, 20), Rgb(186, 206, 116))),
    ];

    private static WidgetPart Trace(Primitive primitive, WidgetStyle style) => new(primitive) { Role = WidgetRole.Trace, Style = style };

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
        Widget marks = Monoid.combine(SettingOut.Marks(arch).Map(mark => Monoid.combine((mark.Whole ? Seq(1d) : Seq(1d, -1d)).Map(side => Sided(arch, mark, side)))));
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
        return Monoid.combine(ends.Map(end => (Widget)Trace(new Primitive.Path(center, At(end)),
                   style with { Width = Some<Scalar>(1d), Dash = (2d, 3d), Opacity = Some(0.64d * style.Opacity.IfNone(1d)) })))
             + (side > 0d && ends is [var first, ..] ? Label(Readout.Of($"R {Readout.Length(circle.Radius * arch.Length)}"),
                 center.Toward(At(first), 0.5d), LabelPlace.Beside, Some<WidgetPaint>(Visible(paint, 4.5d))) : Widget.Empty)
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

    private static readonly Seq<(double Most, ColorBinding Paint)> s_strains = [
        ((double)ThrustBand.MiddleThird + Leeway, Compression),
        ((double)ThrustBand.Ring + Leeway, Visible(new ColorBinding.Pair(Rgb(135, 83, 0), Rgb(245, 184, 61)))),
        (double.PositiveInfinity, Fault),
    ];

    private static readonly WidgetStyle s_thrust = s_ink with {
        Width = Some<Scalar>(1.45d),
        OccludedOpacity = 0.94d,
    };

    private static readonly WidgetStyle s_band = s_ink with {
        Stroke = Some<WidgetPaint>(Compression),
        Width = Some<Scalar>(0.7d),
        Dash = (2d, 3d),
        Opacity = Some<Scalar>(0.53d),
        OccludedOpacity = 1d,
    };

    private static readonly Key s_thrustPulse = new Key.Named(nameof(ThrustOf));
    private static readonly MotionCycle s_pulse = MotionCycle.Validated(NodaTime.Duration.FromSeconds(1.75d), repetitions: 2).ThrowIfFail();

    public static (double Most, ColorBinding Paint) Strained(double strain) => s_strains.Find(row => strain <= row.Most).IfNone(s_strains[^1]);

    public static Widget UnavailableThrust(Arch arch, Error error)
        => arch.Section.Map(section =>
            Label(Standing.Unavailable(arch, error), arch.Top, LabelPlace.Beside)
            + new Widget(Seq(section.Sections[0], section.Sections[^1]).Map(bed =>
                Trace(new Primitive.Path(arch.At(bed.Middle)), s_ink with {
                    Point = PointStyle.Diamond,
                    Width = Some<Scalar>(1.2d),
                    Extent = Some<Scalar>(6d),
                })).Strict())).IfNone(Widget.Empty);

    public static Widget ThrustOf(Standing standing, Arch arch) {
        int half = standing.Band.Count / 2;
        Seq<ScalarPoint> profile = standing.Band.Map(at => (ScalarPoint)arch.At(at)).Strict();
        Widget guides = new(Trace(new Primitive.Path(profile.Take(half).Strict()), s_band), Trace(new Primitive.Path(profile.Skip(half).Strict()), s_band));
        Widget line = new(TracedThrust(standing, arch).Map(segment => new WidgetPart(new Primitive.Geometry(segment.Line)) {
            Role = WidgetRole.Line, Style = s_thrust with {
                Stroke = Some<WidgetPaint>(segment.Paint),
                Dash = standing.Stands ? None : Some((4d, 3d)),
            },
        }).Strict());
        return guides + line + new Widget(standing.Line.Joints
            .Filter(joint => standing.Departures.Contains(joint) || double.Abs(joint.Eccentricity) > Edged)
            .Map(joint => {
                bool failed = standing.Departures.Contains(joint);
                ColorBinding paint = ForcePaint(standing, joint);
                Complex point = failed ? joint.Joint.At(double.Clamp(joint.Eccentricity, -1d, 1d)) : joint.At;
                return new WidgetPart(new Primitive.Path(arch.At(point))) {
                    Role = WidgetRole.Modified,
                    Style = s_thrust with {
                        Point = failed ? PointStyle.X : PointStyle.Circle,
                        Stroke = Some<WidgetPaint>(paint),
                        Fill = WidgetStyleSheet.Tint(paint, 0d),
                        Extent = Some<Scalar>(5d),
                    },
                };
            }).Strict());
    }

    public static Seq<(ColorBinding Paint, Curve Line)> TracedThrust(Standing standing, Arch arch) {
        using PolylineCurve line = new(standing.Line.Polygon.Vertices.Map(arch.At));
        Seq<(JointThrust Joint, double Station)> stations = standing.Line.Joints.Choose(joint =>
            line.ClosestPoint(arch.At(joint.At), out double station) ? Some((joint, station)) : None).Strict();
        return toSeq(stations.Zip(stations.Tail, (near, far) => (
                Paint: standing.Departures.Contains(near.Joint) || standing.Departures.Contains(far.Joint)
                    ? Fault : Strained(double.Max(double.Abs(near.Joint.Eccentricity), double.Abs(far.Joint.Eccentricity))).Paint,
                Start: near.Station, End: far.Station))
            .GroupAdjacent(static span => span.Paint))
            .Choose(run => Optional(line.Trim(run.First().Start, run.Last().End)).Map(piece => (run.Key, piece))).Strict();
    }

    private static Widget Pulse(Standing standing, Arch arch, double phase) {
        using PolylineCurve line = new(standing.Line.Polygon.Vertices.Map(arch.At));
        double length = line.GetLength();
        return length is > 0d && line.ClosestPoint(arch.Top, out double crown) && RhinoMath.IsValidDouble(crown)
            ? Pass(line.GetLength(new Interval(line.Domain.T0, crown)) / length)
            : Widget.Empty;

        Widget Pass(double crownShare)
            => new(Seq(0d, 1d).Choose(end => {
                double start = double.Lerp(crownShare, end, double.Max(0d, phase - 0.08d));
                double stop = double.Lerp(crownShare, end, phase);
                using Curve? stroke = line.NormalizedLengthParameter(double.Min(start, stop), out double low)
                    && line.NormalizedLengthParameter(double.Max(start, stop), out double high) && RhinoMath.IsValidDouble(low) && RhinoMath.IsValidDouble(high)
                    && low < high ? line.Trim(low, high) : null;
                return stroke is not null && stroke.TryGetPolyline(out Polyline path)
                    ? Some(Trace(new Primitive.Path(toSeq(path).Map(static point => (ScalarPoint)point).Strict()), s_thrust with {
                        Stroke = Some<WidgetPaint>(Compression),
                        Width = Some<Scalar>(2.8d),
                        Opacity = Some<Scalar>(0.68d * double.Sin(double.Pi * phase)),
                    }))
                    : None;
            }).Strict());
    }

    public static Widget ThrustPush(Standing standing, Arch arch, Scalar shown, WidgetState<ArchState> state) {
        Seq<JointThrust> joints = standing.Line.Joints;
        Seq<Arch> bays = arch.Stood;
        Readout ratio = Readout.Of(double.Abs(standing.Push), Scale.Percent.Notation);
        Readout thrust = standing.Push < 0d ? Readout.Of($"Horizontal pull {ratio} of weight") : Readout.Of($"Horizontal push {ratio} of weight");
        Readout criterion = standing.LeastWithin.Map<Readout>(static band => band switch {
            var limit when limit == ThrustBand.MiddleThird => "Minimum within the middle third",
            var limit when limit == ThrustBand.Ring => "Minimum within the beds",
            var limit => Readout.Of($"Minimum within the central {Readout.Of((double)limit, Scale.Percent.Notation)} of the beds"),
        }).IfNone("Closest trial line");
        double scale = 68d / double.Max(standing.Weight, double.Max(Complex.Abs(joints[0].Force), Complex.Abs(joints[^1].Force)));
        Widget bearings = standing.Stands ? Monoid.combine(Seq((Bay: bays[0], Joint: joints[0], Side: -1d), (Bay: bays[^1], Joint: joints[^1], Side: 1d)).Map(row => {
            Rhino.Geometry.Plane face = row.Bay.Facing;
            Point3d springing = row.Bay.At(row.Joint.At);
            Complex force = row.Side * row.Joint.Force;
            Vector3d direction = force.Real * face.XAxis + force.Imaginary * face.YAxis;
            Rhino.Geometry.Plane bearing = new(springing, direction, Vector3d.CrossProduct(face.ZAxis, direction));
            ScalarPoint tip = new(scale * Complex.Abs(force), 0d, 0d);
            WidgetPart arrow = new(new Primitive.Path(ScalarPoint.Origin, tip) { End = DimensionStyle.ArrowType.OpenArrow }) {
                Frame = new PartFrame.Sized(bearing), Role = WidgetRole.Line,
                Style = s_thrust with { Stroke = Some<WidgetPaint>(ForcePaint(standing, row.Joint)), Extent = Some<Scalar>(6d) },
            };
            return arrow + (row.Side < 0d ? Widget.Empty : Label(thrust + "\n" + criterion, ScalarPoint.Origin, [
                new LabelPlace(new Vector2d(13d, 8d)) {
                    Horizontal = TextHorizontalAlignment.Left, Vertical = TextVerticalAlignment.Bottom,
                },
                .. LabelPlace.Beside,
            ]) with { Frame = new PartFrame.Facing(springing) });
        })) : Label(Standing.Sentence(arch, standing), arch.Top, LabelPlace.Beside);
        double bottom = double.Min(0d, joints.Min(static joint => joint.Force.Imaginary));
        double range = double.Max(0d, joints.Max(static joint => joint.Force.Imaginary)) - bottom;
        (Widget plot, Scalar near) = state.Theme.Filter(_ => range is > 0d and < double.PositiveInfinity)
            .Map(theme => Polygon(standing, bays[0], bays.Count > 1, state, theme, (bottom, range)))
            .IfNone((Widget.Empty, (Scalar)0d));
        Widget line = Monoid.combine(bays.Map(bay => ThrustOf(standing, bay)));
        Widget pulse = state.Value.Thrust && standing.Stands
            ? state.Sampled(s_thrustPulse, s_pulse, NodaTime.Duration.FromTimeSpan(ArchesPlugIn.Clock.GetElapsedTime(0L)))
                .Map(phase => Monoid.combine(bays.Map(bay => Pulse(standing, bay, (float)phase)))).IfNone(Widget.Empty)
            : Widget.Empty;
        return (line + bearings + plot + pulse).While(shown.Max(near));
    }

    private static ColorBinding ForcePaint(Standing standing, JointThrust joint)
        => standing.Departures.Contains(joint) ? Fault : Strained(double.Abs(joint.Eccentricity)).Paint;

    private static (Widget Plot, Scalar Near) Polygon(Standing standing, Arch arch, bool repeated, WidgetState<ArchState> state, SolvedTheme theme,
        (double Bottom, double Range) load) {
        Seq<JointThrust> joints = standing.Line.Joints;
        double ratio = standing.Line.Thrust / load.Range;
        QuantityFormat format = theme.Host.Format;
        string idle = (standing.Stands, repeated) switch {
            (true, true) => "Joint forces per bay",
            (true, false) => "Joint forces",
            (false, true) => "Trial joint forces per bay",
            (false, false) => "Trial joint forces",
        };
        Seq<string> captions = joints.Map((joint, index) => {
            string station = index == joints.Count - 1 ? "Right bearing" : index is 0 ? "Left bearing" : string.Create(format.Culture, $"Joint {index}");
            string magnitude = format.Write(Scale.Percent.Notation, Complex.Abs(joint.Force) / standing.Weight);
            string offset = (joint.Normal, standing.Departures.Contains(joint), double.Abs(joint.Eccentricity)) switch {
                ( < 0d, _, _) => "Tension required",
                (0d, _, _) => "No compression across bed",
                (_, true, _) => "Thrust outside bed",
                (_, _, <= Leeway) => "Compression at bed center",
                (_, _, var eccentricity) => $"Compression · {format.Write(Scale.Percent.Notation, eccentricity / 2d)} toward {(joint.Eccentricity < 0d ? "intrados" : "extrados")}",
            };
            return $"{station}  {magnitude} of weight\n{offset}";
        }).Strict();
        double size = theme.Typed(TypeRole.Note).Size;
        WidgetStyle captionStyle = new() { FontSize = Some<Scalar>(size), Weight = Font.FontWeight.Normal };
        double text = idle.Cons(captions).Max(caption => state.Width(caption, size, captionStyle));
        double gap = theme.Points(new Metric.Gaps(Gap.Cell));
        double margin = theme.Points(new Metric.Gaps(Gap.Float));
        double footer = 2.5d * size + gap;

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
        Scalar across = bottomRight.X - topLeft.X - 2d * margin;
        Scalar down = bottomRight.Y - topLeft.Y - 2d * margin;
        Scalar height = (rise * 0.48d).Max(room * 0.18d).Max(4d * size).Min(10d * size).Min(down - footer - 2d * gap);
        Scalar fit = ratio is 0d ? height : height.Min((across - 2d * gap) / double.Abs(ratio));
        Scalar width = fit * ratio;
        Scalar reach = (fit * double.Abs(ratio)).Max(text) / 2d + gap;
        Scalar head = fit / 2d + gap;
        Scalar tail = head + footer;
        ScalarPoint inside = start.Toward(apex, 0.43d);
        Scalar below = start.Y.Max(apex.Y).Max(top) + head + gap;
        Scalar above = start.Y.Min(apex.Y).Min(top) - tail - gap;
        Scalar outside = (below + tail <= bottomRight.Y - margin).Choose(below, above);
        Scalar centerX = inside.X.Max(topLeft.X + reach + margin).Min(bottomRight.X - reach - margin);
        Scalar centerY = (rise >= head + tail + gap).Choose(inside.Y, outside)
            .Max(topLeft.Y + head + margin).Min(bottomRight.Y - tail - margin);
        Scalar shown = (fit >= size) * (across >= 2d * reach);
        Scalar x = centerX - start.X;
        Scalar y = start.Y - centerY;
        PartFrame frame = new PartFrame.Facing(face.Origin);
        ColorBinding quiet = Ink.With(new ColorModifier.Mix(Ground, 0.22d));
        Scalar Ordinate(double vertical) => y - fit / 2d + fit * ((vertical - load.Bottom) / load.Range);
        ScalarPoint pole = new(x - width / 2d, Ordinate(0d), 0d);
        ScalarPoint Edge(double vertical) => new(x + width / 2d, Ordinate(vertical), 0d);
        Seq<ColorBinding> paints = joints.Map(joint => ForcePaint(standing, joint)).Strict();
        Seq<WidgetPart> anchors = joints.Map(joint => WidgetPart.Anchored(arch.At(
            standing.Departures.Contains(joint) ? joint.Joint.At(double.Clamp(joint.Eccentricity, -1d, 1d)) : joint.At))).Strict();
        Seq<PlotPoint> points = joints.Map((joint, index) => new PlotPoint(Edge(joint.Force.Imaginary), (anchors[index], captions[index]))).Strict();
        ViewportPlot plot = new(frame, points) {
            HoverRadius = theme.Control,
            Marker = Some<Func<WidgetPart, Scalar, WidgetPart>>((anchor, lit) => new(new Primitive.Path(ScalarPoint.Of(anchor))) {
                Role = WidgetRole.Modified,
                Style = s_thrust with {
                    Point = PointStyle.Circle,
                    Stroke = Some<WidgetPaint>(Active),
                    Fill = WidgetStyleSheet.Tint(Active, 0d),
                    Extent = Some(8d + 3d * lit),
                    Width = Some<Scalar>(1.5d),
                },
            }),
            Caption = Some<(Readout, Func<Readout, WidgetPart>)>((idle, caption =>
                new(new Primitive.Label(caption, new ScalarPoint(x, y - fit / 2d - footer / 2d - gap / 2d, 0d)) { Priority = 40 }) {
                    Role = WidgetRole.Content, Style = captionStyle,
                })),
        };
        Widget rays = plot.Draw((point, index, lit) => {
            ColorBinding paint = paints[index];
            bool bearing = index is 0 || index == points.Count - 1;
            JointThrust joint = joints[index];
            PointStyle mark = (standing.Departures.Contains(joint), bearing, double.Abs(joint.Eccentricity)) switch {
                (true, _, _) => PointStyle.X,
                (_, true, _) => PointStyle.Diamond,
                (_, _, > Edged) => PointStyle.Circle,
                _ => PointStyle.RoundDot,
            };
            Scalar opacity = bearing ? 0.86d + 0.14d * lit : 0.38d + 0.62d * lit;
            return [
                new(new Primitive.Path(pole, point.At)) {
                    Style = s_ink with { Stroke = Some<WidgetPaint>(paint), Width = Some((bearing ? 1.5d : 0.9d) + 1.4d * lit), Opacity = Some(opacity), OccludedOpacity = 1d },
                },
                new(new Primitive.Path(point.At)) {
                    Role = WidgetRole.Modified,
                    Style = s_ink with {
                        Point = mark, Stroke = Some<WidgetPaint>(paint), Fill = WidgetStyleSheet.Tint(paint, mark is PointStyle.Circle ? 0d : 1d),
                        Extent = Some((bearing ? 6d : 3.5d) + 3d * lit), Opacity = Some(opacity), OccludedOpacity = 1d,
                    },
                },
            ];
        });
        ScalarPoint center = new(x, y - footer / 2d, 0d);
        WidgetPart plate = Handles.Plate(face.Origin, center, (2d * reach, head + tail));
        WidgetPart backdrop = plate with {
            Role = WidgetRole.Trace,
            Style = plate.Style with {
                Corners = Corners.Round((float)gap).ThrowIfFail(),
                Fill = Wash(Ground, 0.84d, 0.76d),
                HaloWidth = 0d,
                OccludedOpacity = 1d,
            },
        };
        Scalar distance = new Scalar.Proximity(backdrop) { At = center };
        Widget diagram = new Widget(Seq(foot, crown, extrados, left, right) + anchors)
            + (backdrop + new WidgetPart(new Primitive.Path(points[0].At, points[^1].At)) {
                Frame = frame, Style = s_ink with { Stroke = Some<WidgetPaint>(quiet), Width = Some<Scalar>(1.15d), Opacity = Some<Scalar>(0.64d), OccludedOpacity = 1d },
            } + rays + new WidgetPart(new Primitive.Path(pole)) {
                Frame = frame, Role = WidgetRole.Modified,
                Style = s_ink with {
                    Point = PointStyle.RoundDot,
                    Stroke = Some<WidgetPaint>(Compression),
                    Fill = Some<WidgetPaint>(Compression),
                    Extent = Some<Scalar>(4.8d),
                    OccludedOpacity = 1d,
                },
            }).While(shown);
        Scalar radius = (reach.Power(2d) + (head + footer / 2d).Power(2d)).Power(0.5d);
        return (diagram, shown * (distance < radius));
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
