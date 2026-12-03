using System.Drawing;
using System.Runtime.Versioning;
using Rasm.Rhino.Document.Units;
using Rasm.Rhino.Persistence;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI.Gumball;

namespace Rasm.Rhino.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record GumballAppearance {

    // --- [SETTINGS]

    public GumballAppearanceSettings Settings { get; init; } = new();

    // --- [CONTROLS]

    public Option<bool> ExtrudeX { get; init; }
    public Option<bool> ExtrudeY { get; init; }
    public Option<bool> ExtrudeZ { get; init; }
    public Option<bool> Uvn { get; init; }

    // --- [AXES]

    public Option<Axes> CutAxes { get; init; }
    public Option<int> ExtendAxis { get; init; }

    // --- [SIZES]

    public Option<double> PlaneVisibilityAngle { get; init; }
    public Option<int> ExtrudeBallSize { get; init; }

    // --- [LOWERING]

    private static readonly Seq<(RasmRhinoGumballControlFlagBits Bit, Func<GumballAppearance, Option<bool>> Of)> Controls = [
        (RasmRhinoGumballControlFlagBits.Relocate, static appearance => appearance.Settings.RelocateEnabled),
        (RasmRhinoGumballControlFlagBits.Menu, static appearance => appearance.Settings.MenuEnabled),
        (RasmRhinoGumballControlFlagBits.TranslateX, static appearance => appearance.Settings.TranslateXEnabled),
        (RasmRhinoGumballControlFlagBits.TranslateY, static appearance => appearance.Settings.TranslateYEnabled),
        (RasmRhinoGumballControlFlagBits.TranslateZ, static appearance => appearance.Settings.TranslateZEnabled),
        (RasmRhinoGumballControlFlagBits.TranslateXY, static appearance => appearance.Settings.TranslateXYEnabled),
        (RasmRhinoGumballControlFlagBits.TranslateYZ, static appearance => appearance.Settings.TranslateYZEnabled),
        (RasmRhinoGumballControlFlagBits.TranslateZX, static appearance => appearance.Settings.TranslateZXEnabled),
        (RasmRhinoGumballControlFlagBits.RotateX, static appearance => appearance.Settings.RotateXEnabled),
        (RasmRhinoGumballControlFlagBits.RotateY, static appearance => appearance.Settings.RotateYEnabled),
        (RasmRhinoGumballControlFlagBits.RotateZ, static appearance => appearance.Settings.RotateZEnabled),
        (RasmRhinoGumballControlFlagBits.ScaleX, static appearance => appearance.Settings.ScaleXEnabled),
        (RasmRhinoGumballControlFlagBits.ScaleY, static appearance => appearance.Settings.ScaleYEnabled),
        (RasmRhinoGumballControlFlagBits.ScaleZ, static appearance => appearance.Settings.ScaleZEnabled),
        (RasmRhinoGumballControlFlagBits.ExtrudeX, static appearance => appearance.ExtrudeX),
        (RasmRhinoGumballControlFlagBits.ExtrudeY, static appearance => appearance.ExtrudeY),
        (RasmRhinoGumballControlFlagBits.ExtrudeZ, static appearance => appearance.ExtrudeZ),
        (RasmRhinoGumballControlFlagBits.Uvn, static appearance => appearance.Uvn),
    ];

    private static readonly Seq<(RasmRhinoGumballFieldFlagBits Bit, Func<GumballAppearance, RasmRhinoGumballAppearance, Option<RasmRhinoGumballAppearance>> Write)> Fields = [
        (RasmRhinoGumballFieldFlagBits.CutAxis, static (appearance, lowered) => appearance.CutAxes.Map(axes => lowered with { cut_axis = (sbyte)axes.Mask })),
        (RasmRhinoGumballFieldFlagBits.ExtendAxis, static (appearance, lowered) => appearance.ExtendAxis.Map(axis => lowered with { extend_axis = (sbyte)axis })),
        (RasmRhinoGumballFieldFlagBits.FreeTranslate, static (appearance, lowered) => lowered with { free_translate = appearance.Settings.FreeTranslate }),
        (RasmRhinoGumballFieldFlagBits.XAxisColor, static (appearance, lowered) => lowered with { x_axis_color = Argb(appearance.Settings.ColorX) }),
        (RasmRhinoGumballFieldFlagBits.YAxisColor, static (appearance, lowered) => lowered with { y_axis_color = Argb(appearance.Settings.ColorY) }),
        (RasmRhinoGumballFieldFlagBits.ZAxisColor, static (appearance, lowered) => lowered with { z_axis_color = Argb(appearance.Settings.ColorZ) }),
        (RasmRhinoGumballFieldFlagBits.MenuBallColor, static (appearance, lowered) => lowered with { menu_ball_color = Argb(appearance.Settings.ColorMenuButton) }),
        (RasmRhinoGumballFieldFlagBits.Radius, static (appearance, lowered) => lowered with { radius = appearance.Settings.Radius }),
        (RasmRhinoGumballFieldFlagBits.TipLength, static (appearance, lowered) => lowered with { tip_length = appearance.Settings.ArrowHeadLength }),
        (RasmRhinoGumballFieldFlagBits.TipWidth, static (appearance, lowered) => lowered with { tip_width = appearance.Settings.ArrowHeadWidth }),
        (RasmRhinoGumballFieldFlagBits.ScaleHandleSize, static (appearance, lowered) => lowered with { scale_handle_size = appearance.Settings.ScaleGripSize }),
        (RasmRhinoGumballFieldFlagBits.PlaneLocation, static (appearance, lowered) => lowered with { plane_location = appearance.Settings.PlanarTranslationGripCorner }),
        (RasmRhinoGumballFieldFlagBits.PlaneSize, static (appearance, lowered) => lowered with { plane_size = appearance.Settings.PlanarTranslationGripSize }),
        (RasmRhinoGumballFieldFlagBits.AxisThickness, static (appearance, lowered) => lowered with { axis_thickness = appearance.Settings.AxisThickness }),
        (RasmRhinoGumballFieldFlagBits.ArcThickness, static (appearance, lowered) => lowered with { arc_thickness = appearance.Settings.ArcThickness }),
        (RasmRhinoGumballFieldFlagBits.MenuBallLocation, static (appearance, lowered) => lowered with { menu_ball_location = appearance.Settings.MenuDistance }),
        (RasmRhinoGumballFieldFlagBits.MenuBallSize, static (appearance, lowered) => lowered with { menu_ball_size = appearance.Settings.MenuSize }),
        (RasmRhinoGumballFieldFlagBits.PlaneVisibilityAngle, static (appearance, lowered) => appearance.PlaneVisibilityAngle.Map(degrees => lowered with { plane_visibility_angle = degrees })),
        (RasmRhinoGumballFieldFlagBits.ExtrudeBallSize, static (appearance, lowered) => appearance.ExtrudeBallSize.Map(size => lowered with { extrude_ball_size = size })),
    ];

    internal RasmRhinoGumballAppearance Lowered =>
        Fields.Fold(
            new RasmRhinoGumballAppearance { shown = Stated(this, enabled: true), hidden = Stated(this, enabled: false) },
            (held, row) => row.Write(this, held).Map(written => written with { stated = written.stated | row.Bit }).IfNone(held));

    private static RasmRhinoGumballControlFlagBits Stated(GumballAppearance appearance, bool enabled) =>
        Controls.Fold(default(RasmRhinoGumballControlFlagBits), (held, row) => row.Of(appearance) == Some(enabled) ? held | row.Bit : held);

    private static RasmRhinoColor Argb(Color color) => new() { argb = unchecked((uint)color.ToArgb()) };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Gizmos {

    // --- [RANGES]

    public static Widget Range(Property<double> low, Property<double> high, Rail rail, Seq<Graduation> graduations) =>
        new Part(new Primitive.Ruler(rail, graduations)) { Role = WidgetRole.Tick }
        + new Part(new Primitive.Ruler(rail, []) { Drawn = Some<(Scalar, Scalar)>((low, high)), Labeled = false }) { Role = WidgetRole.Span }
        + Handles.Ring(new Drag(new Motion.Along(low, rail)) { Limits = [(rail.From, high)] })
        + Handles.Ring(new Drag(new Motion.Along(high, rail)) { Limits = [(low, rail.To)] });

    public static Widget Stops<A>(Property<A> choice, Curve curve) =>
        choice.Measure.Components[0].Format is ValueFormat.Item { Labels: var labels } format
            ? new Rail(curve, 0d, labels.Count - 1d) switch {
                var rail => new Part(new Primitive.Ruler(rail, [new Graduation(1d, 1, format)])) { Role = WidgetRole.Tick } + Handles.Ring(new Motion.Along(choice, rail)),
            }
            : Widget.Empty;

    // --- [DIALS]

    public static Widget Polar(Property<double> angle, Property<double> radius, Plane plane, UnitsAndTolerances units) =>
        (Most: radius.Measure.Components[0].Range.High,
         Grip: Handles.Grip(new Drag(new Motion.Rotate(angle, plane), new Motion.Translate(radius, plane, Axes.X))) with { Readout = Some<Readout>($"{radius}<{angle}") }) switch {
             var (most, grip) =>
                 new Part(new Primitive.Ruler(new Rail(new ArcCurve(new Circle(plane, most)), 0d, Math.Tau), Graduations.Angular(DisplayOf(angle)))) { Role = WidgetRole.Tick }
                 + new Part(new Primitive.Ruler(new Rail(new Primitive.Path(plane.Origin, Place.Polar(plane, most, angle)), 0d, most), Graduations.Linear(units, most))) {
                     Role = WidgetRole.Tick, Group = Some(grip), Shown = Some(Handles.Engaged(grip)),
                 }
                 + new Part(new Primitive.Sector(plane, 0d, radius, 0d, angle)) { Role = WidgetRole.Sweep }
                 + Handles.Ring(grip),
         };

    public static Widget Sun(Property<double> azimuth, Property<double> altitude, Plane ground, double radius) =>
        (Ring: new Rail(new ArcCurve(new Circle(ground, radius)), 0d, Math.Tau),
         Arc: new Rail(new ArcCurve(new Arc(new Plane(ground.Origin, ground.XAxis, ground.ZAxis), radius, Math.PI / 2d)), 0d, Math.PI / 2d),
         Facing: new Motion.Rotate(azimuth, ground)) switch {
             var (ring, arc, facing) => new Motion.Along(altitude, arc) switch {
                 var rising => Handles.Grip(rising) with { Motions = [facing, rising] } switch {
                     var sun =>
                         new Part(new Primitive.Ruler(ring, Graduations.Compass(DisplayOf(azimuth)))) { Role = WidgetRole.Tick }
                         + Handles.Ring(new Motion.Along(azimuth, ring))
                         + new Part(new Primitive.Ruler(arc, Graduations.Angular(DisplayOf(altitude)))) { Role = WidgetRole.Tick, Motions = [facing], Group = Some(sun) }
                         + Handles.Ring(sun)
                         + new Part(new Primitive.Path(ground.Origin, Place.Of(sun)) { End = DimensionStyle.ArrowType.SolidTriangle }) { Role = WidgetRole.Guide },
                 },
             },
         };

    private static DimensionStyle.AngleDisplayFormat DisplayOf(Property<double> angle) =>
        angle.Measure.Components[0].Format is ValueFormat.Angle { Display: var display } ? display : DimensionStyle.AngleDisplayFormat.DecimalDegrees;

    // --- [FIELDS_OF_INFLUENCE]

    public static Widget Falloff(Property<double> inner, Property<double> outer, Plane plane) =>
        new ColorBinding.Inherit(new ThemeKey.Setting(typeof(SoftTransformSettings), nameof(SoftTransformSettings.FalloffColor)), []) switch {
            var falloff =>
                new Part(new Primitive.Sector(plane, 0d, outer, 0d, Math.Tau) {
                    Fill = new Gradient(plane.Origin, Place.Polar(plane, outer, 0d), GradientType.Radial, [
                        new GradientStop(inner / outer, falloff),
                        new GradientStop(1d, falloff.With(new ColorModifier.Adjust(ColorChannel.Alpha, 0d))),
                    ]),
                }) { Role = WidgetRole.Falloff }
                + Handles.Ring(new Drag(new Motion.Translate(inner, plane, Axes.X)) { Limits = [(0d, outer)] })
                + Handles.Ring(new Drag(new Motion.Translate(outer, plane, Axes.X)) { Limits = [(inner, double.MaxValue)] }),
        };

    // --- [BOUNDS]

    public static Widget Bounds(Property<Interval> x, Property<Interval> y, Plane plane, Seq<Graduation> graduations) =>
        (Place.On(plane, x[0], y[0]), Place.On(plane, x[1], y[0]), Place.On(plane, x[1], y[1]), Place.On(plane, x[0], y[1])) switch {
            var (a, b, c, d) =>
                new Part(new Primitive.Path(a, b, c, d) { Closed = true }) { Role = WidgetRole.Line }
                + new Part(new Primitive.Ruler(new Rail(new Primitive.Path(a, b), x[0], x[1]), graduations)) { Role = WidgetRole.Tick }
                + new Part(new Primitive.Ruler(new Rail(new Primitive.Path(a, d), y[0], y[1]), graduations) { Side = RulerSide.Right }) { Role = WidgetRole.Tick }
                + Corner(x.Slice(0, 1), y.Slice(0, 1), plane, (double.MinValue, x[1]), (double.MinValue, y[1]))
                + Corner(x.Slice(1, 1), y.Slice(0, 1), plane, (x[0], double.MaxValue), (double.MinValue, y[1]))
                + Corner(x.Slice(1, 1), y.Slice(1, 1), plane, (x[0], double.MaxValue), (y[0], double.MaxValue))
                + Corner(x.Slice(0, 1), y.Slice(1, 1), plane, (double.MinValue, x[1]), (y[0], double.MaxValue)),
        };

    public static Widget Section(Property<double> depth, Plane plane, Interval extent, double half, UnitsAndTolerances units) =>
        new Motion.Translate(depth, plane, Axes.Z) switch {
            var push =>
                new Part(new Primitive.Path(Place.On(plane, -half, -half), Place.On(plane, half, -half), Place.On(plane, half, half), Place.On(plane, -half, half)) { Closed = true }) {
                    Role = WidgetRole.Sweep, Motions = [push],
                }
                + new Part(new Primitive.Ruler(new Rail(new LineCurve(plane.PointAt(half, half, extent.T0), plane.PointAt(half, half, extent.T1)), extent.T0, extent.T1), Graduations.Linear(units, extent.Length)) {
                    Drawn = Some<(Scalar, Scalar)>((extent.T0, depth)),
                }) { Role = WidgetRole.Tick }
                + Handles.Ring(Handles.Grip(new Drag(push) { Limits = [(extent.T0, extent.T1)] }) with {
                    Primitives = [new Primitive.Path(new Place(0d, 0d, 0d), new Place(0d, 0d, 40d)) { End = DimensionStyle.ArrowType.SolidTriangle }],
                    Role = WidgetRole.Axis,
                    Frame = new PartFrame.Sized(plane),
                }),
        };

    private static Widget Corner(Property x, Property y, Plane plane, (Scalar Low, Scalar High) alongX, (Scalar Low, Scalar High) alongY) =>
        Handles.Ring(Handles.Grip(new Drag(new Motion.Translate(x, plane, Axes.X), new Motion.Translate(y, plane, Axes.Y)) { Limits = [alongX, alongY] }) with {
            Style = Handles.Square,
            Readout = Some<Readout>($"{x} × {y}"),
        });

    // --- [MEASURES]

    public static Widget Tape(Property<Point3d> from, Property<Point3d> to, Seq<Graduation> graduations) =>
        ((Place)from, (Place)to) switch {
            var (start, end) =>
                new Part(new Primitive.Ruler(new Rail(new Primitive.Path(start, end), 0d, start.Distance(end)), graduations)) { Role = WidgetRole.Tick }
                + Handles.Free(from)
                + Handles.Free(to)
                + new Part(new Primitive.Label($"{start.Distance(end)}", start.Toward(end, 0.5d)) { Priority = 1 }) { Role = WidgetRole.Readout },
        };

    // --- [COUNTS]

    public static Widget Array(Property<int> count, Property<double> spacing, Guid source, Plane plane) =>
        new Motion.Translate(spacing, plane, Axes.X) switch {
            var step =>
                Handles.Ring(Handles.Grip(step) with { Step = Some<Property>(count), Readout = Some<Readout>($"{count} × {spacing}") })
                + new Part(new Primitive.Object(source)) {
                    Role = WidgetRole.Preview,
                    Repeat = Some<(Scalar Count, Place Offset, Scalar Rotation)>((count - 1d, Place.On(new Plane(Point3d.Origin, plane.XAxis, plane.YAxis), spacing, 0d), 0d)),
                    Motions = [step],
                },
        };

    // --- [TIME]

    public static Widget Timeline(Property<double> playhead, Seq<(Property<double> Key, Property<bool> Chosen)> keys, Curve path, double duration) =>
        new Rail(path, 0d, duration) switch {
            var rail => keys.Map(key => keys.Filter(other => !ReferenceEquals(other.Key, key.Key)) switch {
                var others => Handles.Grip(new Drag(new Motion.Along(key.Key, rail)) {
                    Joins = others.Map(static other => ((Scalar)other.Chosen, (Property)other.Key)),
                    Snaps = others.Map(static other => (Scalar)other.Key),
                }) with { Style = Handles.Diamond },
            }) switch {
                var marks =>
                    new Part(new Primitive.Ruler(rail, Graduations.Time())) {
                        Role = WidgetRole.Tick, Input = new PartInput.Enclose([.. marks.Zip(keys).Map(static pair => (Place.Of(pair.First), (Property)pair.Second.Chosen))]),
                    }
                    + new Part(new Primitive.Ruler(rail, []) { Drawn = Some<(Scalar, Scalar)>((0d, playhead)), Labeled = false }) { Role = WidgetRole.Span }
                    + Handles.Ring(Handles.Grip(new Motion.Along(playhead, rail)) with { Role = WidgetRole.Axis })
                    + marks.Fold(Widget.Empty, static (held, next) => held + Handles.Ring(next)),
            },
        };

    // --- [GRAPHS]

    public static Widget Graph(Seq<Property<Point3d>> nodes, Seq<(Property<Point3d> From, Property<Point3d> To)> joins) =>
        joins.Fold(Widget.Empty, static (held, join) => held + new Part(new Primitive.Path(join.From, join.To)) { Role = WidgetRole.Line })
        + nodes.Fold(Widget.Empty, static (held, node) => held + Handles.Free(node));

    // --- [GUMBALLS]

    private static readonly Seq<(Axes Axis, Axes Across, Plane Normal)> Arms = [
        (Axes.X, Axes.YZ, new Plane(Point3d.Origin, Vector3d.YAxis, Vector3d.ZAxis)),
        (Axes.Y, Axes.ZX, new Plane(Point3d.Origin, Vector3d.ZAxis, Vector3d.XAxis)),
        (Axes.Z, Axes.XY, new Plane(Point3d.Origin, Vector3d.XAxis, Vector3d.YAxis)),
    ];

    private static readonly (float Low, float High) Lined = (0.02f, 0.10f);

    private static readonly (float Low, float High) Planar = (0.25f, 0.40f);

    public static Widget Triad(Property<Plane> frame) =>
        (Radius: (double)GumballSettings.GumballRadius, Corner: (double)GumballSettings.PlaneLocation, Side: (double)GumballSettings.PlaneSize) switch {
            var (radius, corner, side) => (Math.Clamp(GumballSettings.TipLength / (2d * radius), 1d / 32d, 1d / 4d) * radius) switch {
                var gap => Arms.Map(static (arm, index) => (Arm: arm, Series: (uint)index)).Fold(
                    (Widget)(Handles.Grip(new Drag(new Motion.Translate(frame, Plane.WorldXY, Axes.XYZ))) with { Readout = Some(new Readout(new ReadoutRun.Displacement())) }),
                    (held, next) => held
                        + Reach(frame, new Primitive.Path(next.Arm.Normal.Origin + (next.Arm.Normal.Normal * gap), next.Arm.Normal.Origin + (next.Arm.Normal.Normal * radius)) {
                            End = DimensionStyle.ArrowType.SolidTriangle,
                        }, new Motion.Translate(frame, Plane.WorldXY, next.Arm.Axis), next.Series, Lined)
                        + Reach(frame, new Primitive.Sector(next.Arm.Normal, radius, radius, Math.PI, 1.5d * Math.PI), new Motion.Rotate(frame, Plane.WorldXY) { Axes = next.Arm.Axis }, next.Series, Lined)
                        + Reach(frame, new Primitive.Path(
                            next.Arm.Normal.PointAt(corner, corner),
                            next.Arm.Normal.PointAt(corner + side, corner),
                            next.Arm.Normal.PointAt(corner + side, corner + side),
                            next.Arm.Normal.PointAt(corner, corner + side)) { Closed = true }, new Motion.Translate(frame, Plane.WorldXY, next.Arm.Across), next.Series, Planar)),
            },
        };

    [SupportedOSPlatform("macos27.0")]
    public static unsafe IO<(Transform Moved, GumballFrame Frame, GumballMode Mode)> Gumball(RhinoDoc doc, GumballFrame frame, Seq<Guid> objects, GumballAppearance appearance) =>
        Native.Call<RasmRhinoGumballDrag>((doc.RuntimeSerialNumber, objects), (_, drag) => {
            RasmRhinoGumballAppearance lowered = appearance.Lowered;
            *drag = new RasmRhinoGumballDrag { frame = new() { plane = frame.Plane, scale_grip_distance = frame.ScaleGripDistance, scale_mode = frame.ScaleMode } };
            fixed (Guid* ids = objects.AsSpan())
                return NativeMethods.rasm_rhino_gumball_drag(doc.RuntimeSerialNumber, &lowered, ids, (nuint)objects.Count, extraordinary: null, extraordinary_count: 0, drag);
        }).Map(static dragged => (dragged.xform, Raised(dragged.frame), dragged.mode));

    [SupportedOSPlatform("macos27.0")]
    public static unsafe IO<GumballFrame> Frame(RhinoDoc doc, Seq<Guid> objects, Option<Plane> plane) =>
        Native.Call<RasmRhinoGumballFrame>((doc.RuntimeSerialNumber, objects, plane), (_, framed) => {
            Plane stated = plane.IfNone(Plane.Unset);
            fixed (Guid* ids = objects.AsSpan())
                return NativeMethods.rasm_rhino_gumball_frame_read(doc.RuntimeSerialNumber, ids, (nuint)objects.Count, plane.IsSome ? &stated : null, framed);
        }).Map(static framed => Raised(framed));

    private static Part Reach(Property<Plane> frame, Primitive shape, Motion moved, uint series, (float Low, float High) fade) =>
        new(shape) {
            Role = WidgetRole.Axis,
            Series = Some(series),
            Style = new WidgetStyle { Fade = fade },
            Frame = new PartFrame.Sized(Plane.WorldXY),
            Motions = [new Motion.Translate(frame, Plane.WorldXY, Axes.XYZ)],
            Input = new PartInput.Hold(new Drag(moved)),
            Readout = Some(new Readout(new ReadoutRun.Displacement())),
        };

    private static GumballFrame Raised(RasmRhinoGumballFrame frame) => new() { Plane = frame.plane, ScaleGripDistance = frame.scale_grip_distance, ScaleMode = frame.scale_mode };
}
