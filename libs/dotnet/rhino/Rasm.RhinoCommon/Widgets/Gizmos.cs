using System.Drawing;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Persistence;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI.Gumball;
using UnitsNet;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record GumballDirections {
    public abstract Vector3d Normal { get; init; }

    public sealed record Compass(Vector3d East, Vector3d West, Vector3d North, Vector3d South, Vector3d Normal) : GumballDirections;

    public sealed record Edges(Vector3d Normal, Seq<Vector3d> Along) : GumballDirections;

    public static Option<GumballDirections> Of(GripObject grip)
        => grip.GetGripDirections(out Vector3d u, out Vector3d v, out Vector3d normal)
            ? Some((grip.Owner.Geometry is SubD subd ? Optional(subd.Vertices.Find(grip.SubDComponentId)) : None)
                .Map(vertex => Around(vertex, normal))
                .IfNone(() => new Compass(Toward(grip, 1, 0, u), Toward(grip, -1, 0, -u), Toward(grip, 0, 1, v), Toward(grip, 0, -1, -v), normal)))
            : None;

    internal Seq<Option<Vector3d>> Axes
        => Switch(
            compass: static held => Seq(Some(held.East), Some(held.West), Some(held.North), Some(held.South), Some(held.Normal)),
            edges: static held => Seq(None, None, None, None, Some(held.Normal)) + held.Along.Map(Some));

    private static GumballDirections Around(SubDVertex vertex, Vector3d normal)
        => toSeq(vertex.Edges).Map(edge => (edge.VertexFrom.Id == vertex.Id ? edge.VertexTo : edge.VertexFrom).ControlNetPoint - vertex.ControlNetPoint).Strict() switch {
            [var north, var east, var south, var west] => new Compass(east, west, north, south, normal),
            var along => new Edges(normal, along),
        };

    private static Vector3d Toward(GripObject grip, int r, int s, Vector3d tangent)
        => (Optional(grip.NeighborGrip(r, s, 0, wrap: false)).Map(next => next.CurrentLocation - grip.CurrentLocation)
            | Optional(grip.NeighborGrip(-r, -s, 0, wrap: false)).Map(opposite => grip.CurrentLocation - opposite.CurrentLocation)).IfNone(tangent);
}

[Flags]
public enum GumballMenu {
    None = (int)rasm_rhino_gumball_menu.none,
    Relocate = (int)rasm_rhino_gumball_menu.relocate,
    Snappy = (int)rasm_rhino_gumball_menu.snappy_on,
    Smooth = (int)rasm_rhino_gumball_menu.snappy_off,
    Reset = (int)rasm_rhino_gumball_menu.reset,
    AlignObject = (int)rasm_rhino_gumball_menu.align_object,
    AlignConstructionPlane = (int)rasm_rhino_gumball_menu.align_cplane,
    AlignWorld = (int)rasm_rhino_gumball_menu.align_world,
    DragStrength = (int)rasm_rhino_gumball_menu.drag_strength,
    DragStrengthPopup = (int)rasm_rhino_gumball_menu.drag_strength_popup,
    AutoReset = (int)rasm_rhino_gumball_menu.auto_reset,
    AlignView = (int)rasm_rhino_gumball_menu.align_view,
}

public sealed record GumballSnap {
    public Option<UnitsNet.Length> Step { get; init => field = Positive(value, static step => step.Value); }

    public Option<Angle> Turn { get; init => field = Positive(value, static step => step.Value); }

    private static Option<T> Positive<T>(Option<T> stated, Func<T, QuantityValue> size) where T : struct
        => stated.Traverse(step => Fault.Unless(QuantityValue.IsFinite(size(step)) && QuantityValue.IsPositive(size(step)), RhinoReason.OutOfRange, step).Map(_ => step)).As().ThrowIfFail();
}

public sealed record GumballDrag(GumballFrame Frame, Seq<Guid> Objects) {
    public GumballAppearance Appearance { get; init; } = new();
    public Option<GumballDirections> Directions { get; init; }
    public GumballSnap Snap { get; init; } = new();
    public GumballMenu Menu { get; init; } = GumballMenu.Relocate | GumballMenu.Reset;
}

public sealed record GumballMove(Transform Moved, GumballFrame Frame, Either<GumballMode, Vector3d> By);

public sealed record GumballAppearance {

    // --- [SETTINGS]

    public GumballAppearanceSettings Settings { get; init; } = new();
    public Option<Axes> Extrude { get; init; }
    public Option<Axes> Cut { get; init; }
    public Option<Axes> Extend { get; init; }
    public double PlaneVisibilityAngle { get; init; } = GumballSettings.PlaneVisibilityAngle;
    public int ExtrudeBallSize { get; init; } = GumballSettings.ExtrudeBallSize;

    // --- [LOWERING]

    internal rasm_rhino_gumball_appearance Lowered
        => new() {
            sizes = new() {
                radius = Settings.Radius,
                tip_length = Settings.ArrowHeadLength,
                tip_width = Settings.ArrowHeadWidth,
                scale_handle_size = Settings.ScaleGripSize,
                plane_location = Settings.PlanarTranslationGripCorner,
                plane_size = Settings.PlanarTranslationGripSize,
                axis_thickness = Settings.AxisThickness,
                arc_thickness = Settings.ArcThickness,
                menu_ball_location = Settings.MenuDistance,
                menu_ball_size = Settings.MenuSize,
                plane_visibility_angle = PlaneVisibilityAngle,
                extrude_ball_size = ExtrudeBallSize,
            },
            x_axis_color = Argb(Settings.ColorX),
            y_axis_color = Argb(Settings.ColorY),
            z_axis_color = Argb(Settings.ColorZ),
            menu_ball_color = Argb(Settings.ColorMenuButton),
            controls = (rasm_rhino_gumball_control_flags)(Masked(Extrude) * (uint)rasm_rhino_gumball_control_flags.extrude_x)
                | s_controls.Aggregate((Settings, Flags: default(rasm_rhino_gumball_control_flags)), static (state, row) => row.Enabled(state.Settings) ? (state.Settings, state.Flags | row.Flag) : state).Flags,
            free_translate = Settings.FreeTranslate,
            cut_axes = Masked(Cut),
            extend_axes = Masked(Extend),
        };

    private static readonly ImmutableArray<(Func<GumballAppearanceSettings, bool> Enabled, rasm_rhino_gumball_control_flags Flag)> s_controls = [
        (static settings => settings.RelocateEnabled, rasm_rhino_gumball_control_flags.relocate),
        (static settings => settings.MenuEnabled, rasm_rhino_gumball_control_flags.menu),
        (static settings => settings.TranslateXEnabled, rasm_rhino_gumball_control_flags.translate_x),
        (static settings => settings.TranslateYEnabled, rasm_rhino_gumball_control_flags.translate_y),
        (static settings => settings.TranslateZEnabled, rasm_rhino_gumball_control_flags.translate_z),
        (static settings => settings.TranslateXYEnabled, rasm_rhino_gumball_control_flags.translate_xy),
        (static settings => settings.TranslateYZEnabled, rasm_rhino_gumball_control_flags.translate_yz),
        (static settings => settings.TranslateZXEnabled, rasm_rhino_gumball_control_flags.translate_zx),
        (static settings => settings.RotateXEnabled, rasm_rhino_gumball_control_flags.rotate_x),
        (static settings => settings.RotateYEnabled, rasm_rhino_gumball_control_flags.rotate_y),
        (static settings => settings.RotateZEnabled, rasm_rhino_gumball_control_flags.rotate_z),
        (static settings => settings.ScaleXEnabled, rasm_rhino_gumball_control_flags.scale_x),
        (static settings => settings.ScaleYEnabled, rasm_rhino_gumball_control_flags.scale_y),
        (static settings => settings.ScaleZEnabled, rasm_rhino_gumball_control_flags.scale_z),
    ];

    private static uint Masked(Option<Axes> axes) => axes.Map(static held => held.Mask).IfNone(0u);

    private static rasm_rhino_color Argb(Color color) => new() { argb = unchecked((uint)color.ToArgb()) };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Gizmos {

    // --- [RANGES]

    public static Widget Range(Property<double> low, Property<double> high, Rail rail, Seq<Graduation> graduations)
        => new Part(new Primitive.Ruler(rail, graduations)) { Role = WidgetRole.Tick }
        + new Part(new Primitive.Ruler(rail, []) { Drawn = Some<(Scalar, Scalar)>((low, high)), Labeled = false }) { Role = WidgetRole.Span }
        + Handles.Ring(new Drag(new Motion.Along(low, rail)) { Limits = [(rail.From, high)] })
        + Handles.Ring(new Drag(new Motion.Along(high, rail)) { Limits = [(low, rail.To)] });

    public static Widget Stops<T>(Property<T> choice, Curve curve) {
        ValueFormat format = choice.Measure.Components[0].Format;
        int last = format.SwitchPartially(@default: static _ => 0, item: static held => held.Labels.Count - 1);
        Rail rail = new(curve, 0d, last);
        return last > 0 ? new Part(new Primitive.Ruler(rail, [new Graduation(1d, 1, format)])) { Role = WidgetRole.Tick } + Handles.Ring(new Motion.Along(choice, rail)) : Widget.Empty;
    }

    // --- [DIALS]

    public static Widget Polar(Property<double> angle, Property<double> radius, Plane plane, UnitsAndTolerances units) {
        double most = radius.Measure.Components[0].Range.High;
        Part grip = Handles.Grip(new Drag(new Motion.Rotate(angle, plane), new Motion.Translate(radius, plane, Axes.X))) with { Readout = Some(Readout.Of($"{radius}<{angle}")) };
        return new Part(new Primitive.Ruler(Turn(plane, most), Graduation.Angular(DisplayOf(angle)))) { Role = WidgetRole.Tick }
            + new Part(new Primitive.Ruler(new Rail(new Primitive.Path(plane.Origin, Place.Polar(plane, most, angle)), 0d, most), Graduation.Linear(units, most))) {
                Role = WidgetRole.Tick, Group = Some(grip), Shown = Some(Handles.Engaged(grip)),
            }
            + new Part(new Primitive.Sector(plane, 0d, radius, 0d, angle)) { Role = WidgetRole.Sweep }
            + Handles.Ring(grip);
    }

    public static Widget Sun(Property<double> azimuth, Property<double> altitude, Plane ground, double radius) {
        Rail ring = Turn(ground, radius);
        Rail arc = new(new ArcCurve(new Arc(new Plane(ground.Origin, ground.XAxis, ground.ZAxis), radius, Math.PI / 2d)), 0d, Math.PI / 2d);
        Motion facing = new Motion.Rotate(azimuth, ground);
        Motion rising = new Motion.Along(altitude, arc);
        Part sun = Handles.Grip(rising) with { Motions = [facing, rising] };
        return new Part(new Primitive.Ruler(ring, Graduation.Compass(DisplayOf(azimuth)))) { Role = WidgetRole.Tick }
            + Handles.Ring(new Motion.Along(azimuth, ring))
            + new Part(new Primitive.Ruler(arc, Graduation.Angular(DisplayOf(altitude)))) { Role = WidgetRole.Tick, Motions = [facing], Group = Some(sun) }
            + Handles.Ring(sun)
            + new Part(new Primitive.Path(ground.Origin, Place.Of(sun)) { End = DimensionStyle.ArrowType.SolidTriangle }) { Role = WidgetRole.Guide };
    }

    private static Rail Turn(Plane plane, double radius) => new(new ArcCurve(new Circle(plane, radius)), 0d, Math.Tau);

    private static DimensionStyle.AngleDisplayFormat DisplayOf(Property<double> angle)
        => angle.Measure.Components[0].Format.Turned.IfNone(DimensionStyle.AngleDisplayFormat.DecimalDegrees);

    // --- [FIELDS_OF_INFLUENCE]

    public static Widget Falloff(Property<double> inner, Property<double> outer, Plane plane)
        => new Part(new Primitive.Sector(plane, 0d, outer, 0d, Math.Tau) {
            Fill = new Gradient(plane.Origin, Place.Polar(plane, outer, 0d), GradientType.Radial, [
                new GradientStop(inner / outer[0].Max(RhinoMath.ZeroTolerance), WidgetStyleSheet.Falloff),
                new GradientStop(1d, WidgetStyleSheet.Falloff.With(new ColorModifier.Adjust(ColorChannel.Alpha, 0d))),
            ]),
        }) { Role = WidgetRole.Falloff }
        + Handles.Ring(new Drag(new Motion.Translate(inner, plane, Axes.X)) { Limits = [(0d, outer)] })
        + Handles.Ring(new Drag(new Motion.Translate(outer, plane, Axes.X)) { Limits = [(inner, double.MaxValue)] });

    // --- [BOUNDS]

    public static Widget Bounds(Property<Interval> x, Property<Interval> y, Plane plane, Seq<Graduation> graduations) {
        (Place a, Place b, Place c, Place d) = (Place.On(plane, x[0], y[0]), Place.On(plane, x[1], y[0]), Place.On(plane, x[1], y[1]), Place.On(plane, x[0], y[1]));
        (Property left, Property right, Property bottom, Property top) = (x.Slice(0, 1), x.Slice(1, 1), y.Slice(0, 1), y.Slice(1, 1));
        return new Part(new Primitive.Path(a, b, c, d) { Closed = true }) { Role = WidgetRole.Line }
            + new Part(new Primitive.Ruler(new Rail(new Primitive.Path(a, b), x[0], x[1]), graduations)) { Role = WidgetRole.Tick }
            + new Part(new Primitive.Ruler(new Rail(new Primitive.Path(a, d), y[0], y[1]), graduations) { Side = RulerSide.Right }) { Role = WidgetRole.Tick }
            + Corner(left, bottom, plane, (double.MinValue, x[1]), (double.MinValue, y[1]))
            + Corner(right, bottom, plane, (x[0], double.MaxValue), (double.MinValue, y[1]))
            + Corner(right, top, plane, (x[0], double.MaxValue), (y[0], double.MaxValue))
            + Corner(left, top, plane, (double.MinValue, x[1]), (y[0], double.MaxValue));
    }

    public static Widget Section(Property<double> depth, Plane plane, Interval extent, double half, UnitsAndTolerances units) {
        Motion push = new Motion.Translate(depth, plane, Axes.Z);
        return new Part(new Primitive.Path(Place.On(plane, -half, -half), Place.On(plane, half, -half), Place.On(plane, half, half), Place.On(plane, -half, half)) { Closed = true }) {
            Role = WidgetRole.Sweep, Motions = [push],
        }
            + new Part(new Primitive.Ruler(new Rail(new LineCurve(plane.PointAt(half, half, extent.T0), plane.PointAt(half, half, extent.T1)), extent.T0, extent.T1), Graduation.Linear(units, extent.Length)) {
                Drawn = Some<(Scalar, Scalar)>((extent.T0, depth)),
            }) { Role = WidgetRole.Tick }
            + Handles.Ring(Handles.Grip(new Drag(push) { Limits = [(extent.T0, extent.T1)] }) with {
                Primitives = [new Primitive.Path(Place.Origin, new Place(0d, 0d, 40d)) { End = DimensionStyle.ArrowType.SolidTriangle }],
                Role = WidgetRole.Axis,
                Frame = new PartFrame.Sized(plane),
            });
    }

    private static Widget Corner(Property x, Property y, Plane plane, (Scalar Low, Scalar High) alongX, (Scalar Low, Scalar High) alongY)
        => Handles.Ring(Handles.Grip(new Drag(new Motion.Translate(x, plane, Axes.X), new Motion.Translate(y, plane, Axes.Y)) { Limits = [alongX, alongY] }) with {
            Style = Handles.Square,
            Readout = Some(Readout.Of($"{x} × {y}")),
        });

    // --- [MEASURES]

    public static Widget Tape(Property<Point3d> from, Property<Point3d> to, Seq<Graduation> graduations) {
        (Place start, Place end) = (from, to);
        Scalar length = start.Distance(end);
        return new Part(new Primitive.Ruler(new Rail(new Primitive.Path(start, end), 0d, length), graduations)) { Role = WidgetRole.Tick, Readout = Some(Readout.Of($"{length}")) }
            + Handles.Free(from)
            + Handles.Free(to);
    }

    public static Widget Radius(Property<double> radius, Plane plane) => Measured(radius, plane, DimensionStyle.ArrowType.Dot);

    public static Widget Distance(Property<double> length, Plane along) => Measured(length, along, DimensionStyle.ArrowType.SolidTriangle);

    private static Widget Measured(Property<double> value, Plane along, DimensionStyle.ArrowType start)
        => new Part(new Primitive.Path(along.Origin, Place.On(along, value, 0d)) { Start = start, End = DimensionStyle.ArrowType.SolidTriangle }) {
            Role = WidgetRole.Line, Readout = Some<Readout>(value),
        }
        + Handles.Slide(value, along);

    // --- [COUNTS]

    public static Widget Array(Property<int> count, Property<double> spacing, Guid source, Plane plane) {
        Motion step = new Motion.Translate(spacing, plane, Axes.X);
        return Handles.Ring(Handles.Grip(step) with { Step = Some<Property>(count), Readout = Some(Readout.Of($"{count} × {spacing}")) })
            + new Part(new Primitive.Object(source)) {
                Role = WidgetRole.Preview,
                Repeat = Some<(Scalar Count, Place Offset, Scalar Rotation)>((count - 1d, Place.Origin.Offset(plane, spacing, 0d), 0d)),
                Motions = [step],
            };
    }

    // --- [TIME]

    public static Widget Timeline(Property<double> playhead, Seq<(Property<double> Key, Property<bool> Chosen)> keys, Curve path, double duration) {
        Rail rail = new(path, 0d, duration);
        Seq<(Scalar When, Property Of)> joins = keys.Map(static key => ((Scalar)key.Chosen, (Property)key.Key)).Strict();
        Seq<Scalar> snaps = keys.Map(static key => (Scalar)key.Key).Strict();
        Seq<Part> marks = keys.Map(key => Handles.Grip(new Drag(new Motion.Along(key.Key, rail)) { Joins = joins, Snaps = snaps }) with { Style = Handles.Diamond }).Strict();
        return new([
            new Part(new Primitive.Ruler(rail, Graduation.Time)) {
                Role = WidgetRole.Tick, Input = new PartInput.Enclose(marks.Zip(keys, static (mark, key) => (Place.Of(mark), (Property)key.Chosen)).Strict()),
            },
            new Part(new Primitive.Ruler(rail, []) { Drawn = Some<(Scalar, Scalar)>((0d, playhead)), Labeled = false }) { Role = WidgetRole.Span },
            .. Handles.Ring(Handles.Grip(new Motion.Along(playhead, rail)) with { Role = WidgetRole.Axis }).Parts,
            .. marks.Bind(static mark => Handles.Ring(mark).Parts),
        ]);
    }

    // --- [GRAPHS]

    public static Widget Graph(Seq<Property<Point3d>> nodes, Seq<(Property<Point3d> From, Property<Point3d> To)> joins)
        => new(joins.Map(static join => new Part(new Primitive.Path(join.From, join.To)) { Role = WidgetRole.Line }) + nodes.Bind(static node => Handles.Free(node).Parts));

    // --- [RULERS]

    public static Widget Along(Property<double> value, Rail rail, Seq<Graduation> graduations) => Ruled(Handles.Grip(new Motion.Along(value, rail)), rail, graduations);

    public static Widget Dial(Property<double> angle, Plane plane, double radius, DimensionStyle.AngleDisplayFormat display) {
        Rail rail = Turn(plane, radius);
        Part grip = Handles.Grip(new Motion.Along(angle, rail));
        return Ruled(grip, rail, Graduation.Angular(display))
            + new Part(new Primitive.Sector(plane, 0d, 0.35d * radius, 0d, angle)) { Role = WidgetRole.Sweep, Group = Some(grip) }
            + new Part(new Primitive.Path(plane.Origin, plane.PointAt(radius, 0d)), new Primitive.Path(plane.Origin, Place.Polar(plane, radius, angle))) { Role = WidgetRole.Guide, Group = Some(grip) };
    }

    private static readonly WidgetStyle s_resting = new() { Opacity = Some<Scalar>(0.3d) };

    private static Widget Ruled(Part grip, Rail rail, Seq<Graduation> graduations) {
        Scalar engaged = Handles.Engaged(grip);
        return new Part(new Primitive.Ruler(rail, graduations) { Labeled = false }) { Role = WidgetRole.Tick, Group = Some(grip), Shown = Some(1d - engaged), Style = s_resting }
            + new Part(new Primitive.Ruler(rail, graduations)) { Role = WidgetRole.Tick, Group = Some(grip), Shown = Some(engaged) }
            + Handles.Ring(grip);
    }

    // --- [GUMBALLS]

    private static readonly Seq<(Axes Axis, Axes Across)> s_arms = [(Axes.X, Axes.YZ), (Axes.Y, Axes.ZX), (Axes.Z, Axes.XY)];

    private static readonly WidgetStyle s_lined = new() { Fade = new Interval(0.02d, 0.10d) };

    private static readonly WidgetStyle s_planar = new() { Fade = new Interval(0.25d, 0.40d) };

    private static readonly PartFrame s_sized = new PartFrame.Sized(Plane.WorldXY);

    public static Widget Triad(Property<Plane> frame) {
        (double radius, double corner, double side) = (GumballSettings.GumballRadius, GumballSettings.PlaneLocation, GumballSettings.PlaneSize);
        double gap = Math.Clamp(GumballSettings.TipLength / (2d * radius), 1d / 32d, 1d / 4d) * radius;
        Drag free = new(new Motion.Translate(frame, Plane.WorldXY, Axes.XYZ));
        Option<Readout> moved = Some(new Readout(new ReadoutRun.Displacement()));
        Part axis = new Part() { Role = WidgetRole.Axis, Frame = s_sized, Motions = free.Motions, Readout = moved };
        return new([
            Handles.Grip(free) with { Readout = moved },
            .. s_arms.Map((arm, index) => {
                Plane normal = Handles.Across(Plane.WorldXY, arm.Axis);
                Part along = axis with { Series = (uint)index };
                return Seq(
                    along with {
                        Primitives = [new Primitive.Path(normal.Origin + normal.Normal * gap, normal.Origin + normal.Normal * radius) { End = DimensionStyle.ArrowType.SolidTriangle }],
                        Style = s_lined,
                        Input = new PartInput.Hold(new Motion.Translate(frame, Plane.WorldXY, arm.Axis)),
                    },
                    along with {
                        Primitives = [new Primitive.Sector(normal, radius, Math.PI, 1.5d * Math.PI)],
                        Style = s_lined,
                        Input = new PartInput.Hold(new Motion.Rotate(frame, Plane.WorldXY) { Axes = arm.Axis }),
                    },
                    along with {
                        Primitives = [new Primitive.Path(
                            normal.PointAt(corner, corner), normal.PointAt(corner + side, corner), normal.PointAt(corner + side, corner + side), normal.PointAt(corner, corner + side)) { Closed = true }],
                        Style = s_planar,
                        Input = new PartInput.Hold(new Motion.Translate(frame, Plane.WorldXY, arm.Across)),
                    });
            }).Flatten(),
        ]);
    }

    [SupportedOSPlatform("macos")]
    public static unsafe IO<GumballMove> Gumball(RhinoDoc doc, GumballDrag drag)
        => from units in IO.lift(() => Space.Model.Read(doc))
           let along = drag.Directions.Map(static held => held.Axes).IfNone([])
           let directions = along.Map(Conversions.Unset).Strict()
           let move = drag.Snap.Step.Map(step => Quantities.As(step, units.LengthUnit))
           let turn = drag.Snap.Turn.Map(static step => step.Radians.ToDouble())
           from result in Native.Call<rasm_rhino_gumball_drag>((doc.RuntimeSerialNumber, drag.Objects), (_, output) => {
               fixed (Guid* ids = drag.Objects.AsSpan())
               fixed (Vector3d* vectors = directions.AsSpan()) {
                   rasm_rhino_gumball spec = new() {
                       frame = new() { plane = drag.Frame.Plane, scale_grip_distance = drag.Frame.ScaleGripDistance, scale_mode = drag.Frame.ScaleMode },
                       appearance = drag.Appearance.Lowered,
                       objects = ids, object_count = (nuint)drag.Objects.Count,
                       directions = vectors, direction_count = (nuint)directions.Count,
                       move_step = move.IfNone(0d), turn_step = turn.IfNone(0d),
                       document = doc.RuntimeSerialNumber,
                       menu = (rasm_rhino_gumball_menu)drag.Menu,
                   };
                   return NativeMethods.rasm_rhino_gumball_drag_run(&spec, output);
               }
           })
           select new GumballMove(result.xform, Raised(result.frame), Conversions.Present(result.direction).Bind(index => along.At(index)).Flatten().ToEither(result.mode));

    [SupportedOSPlatform("macos")]
    public static unsafe IO<GumballFrame> Frame(RhinoDoc doc, Seq<Guid> objects, Option<Plane> plane)
        => Native.Call<rasm_rhino_gumball_frame>((doc.RuntimeSerialNumber, objects, plane), (_, framed) => {
            Plane stated = plane.ToNullable().GetValueOrDefault();
            fixed (Guid* ids = objects.AsSpan())
                return NativeMethods.rasm_rhino_gumball_frame_read(doc.RuntimeSerialNumber, ids, (nuint)objects.Count, plane.IsSome ? &stated : null, framed);
        }).Map(static framed => Raised(framed));

    private static GumballFrame Raised(rasm_rhino_gumball_frame frame) => new() { Plane = frame.plane, ScaleGripDistance = frame.scale_grip_distance, ScaleMode = frame.scale_mode };
}
