using Rasm.Rhino.Document.Units;
using Rasm.Rhino.Persistence;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.Rhino.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Gizmos {

    // --- [RANGES]

    public static Widget Range(Parameter<double> low, Parameter<double> high, Rail rail, Seq<Graduation> graduations) =>
        new Part(new Primitive.Ruler(rail, graduations)) { Role = WidgetRole.Tick }
        + new Part(new Primitive.Ruler(rail, []) { Drawn = Some<(Scalar, Scalar)>((low, high)), Labeled = false }) { Role = WidgetRole.Span }
        + Handles.Ring(new Drag(new Motion.Along(low, rail)) { Limits = [(rail.From, high)] })
        + Handles.Ring(new Drag(new Motion.Along(high, rail)) { Limits = [(low, rail.To)] });

    public static Widget Stops<A>(Parameter<A> choice, Curve curve) =>
        choice.Measure.Components[0].Format switch {
            ValueFormat.Item { Labels: var labels } format => new Rail(curve, 0d, labels.Count - 1d) switch {
                var rail => new Part(new Primitive.Ruler(rail, [new Graduation(1d, 1, format)])) { Role = WidgetRole.Tick } + Handles.Ring(new Motion.Along(choice, rail)),
            },
            _ => Widget.Empty,
        };

    // --- [DIALS]

    public static Widget Polar(Parameter<double> angle, Parameter<double> radius, Plane plane, UnitsAndTolerances units) =>
        (Most: radius.Measure.Components[0].Range.High,
         Grip: Handles.Grip(new Drag(new Motion.Turn(angle, plane), new Motion.Translate(radius, plane, Axes.X))) with { Readout = Some<Reading>($"{radius}  {angle}") }) switch {
             var (most, grip) =>
                 new Part(new Primitive.Ruler(new Rail(new ArcCurve(new Circle(plane, most)), 0d, Math.Tau), Graduations.Angular(DisplayOf(angle)))) { Role = WidgetRole.Tick }
                 + new Part(new Primitive.Ruler(new Rail(new Primitive.Path(plane.Origin, Place.Polar(plane, most, angle)), 0d, most), Graduations.Linear(units, most))) {
                     Role = WidgetRole.Tick, Group = Some(grip), Shown = Some(Handles.Engaged(grip)),
                 }
                 + new Part(new Primitive.Sector(plane, 0d, radius, 0d, angle)) { Role = WidgetRole.Sweep }
                 + Handles.Ring(grip),
         };

    public static Widget Sun(Parameter<double> azimuth, Parameter<double> altitude, Plane ground, double radius) =>
        (Ring: new Rail(new ArcCurve(new Circle(ground, radius)), 0d, Math.Tau),
         Arc: new Rail(new ArcCurve(new Arc(new Plane(ground.Origin, ground.XAxis, ground.ZAxis), radius, Math.PI / 2d)), 0d, Math.PI / 2d),
         Facing: new Motion.Turn(azimuth, ground)) switch {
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

    private static DimensionStyle.AngleDisplayFormat DisplayOf(Parameter<double> angle) =>
        angle.Measure.Components[0].Format is ValueFormat.Angle { Display: var display } ? display : DimensionStyle.AngleDisplayFormat.DecimalDegrees;

    // --- [FIELDS_OF_INFLUENCE]

    public static Widget Falloff(Parameter<double> inner, Parameter<double> outer, Plane plane) =>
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

    public static Widget Bounds(Parameter<Interval> x, Parameter<Interval> y, Plane plane, Seq<Graduation> graduations) =>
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

    public static Widget Section(Parameter<double> depth, Plane plane, Interval extent, double half, UnitsAndTolerances units) =>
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

    private static Widget Corner(Parameter x, Parameter y, Plane plane, (Scalar Low, Scalar High) alongX, (Scalar Low, Scalar High) alongY) =>
        Handles.Ring(Handles.Grip(new Drag(new Motion.Translate(x, plane, Axes.X), new Motion.Translate(y, plane, Axes.Y)) { Limits = [alongX, alongY] }) with {
            Look = Handles.Square,
            Readout = Some<Reading>($"{x} × {y}"),
        });

    // --- [MEASURES]

    public static Widget Tape(Parameter<Point3d> from, Parameter<Point3d> to, Seq<Graduation> graduations) =>
        ((Place)from, (Place)to) switch {
            var (start, end) =>
                new Part(new Primitive.Ruler(new Rail(new Primitive.Path(start, end), 0d, start.Distance(end)), graduations)) { Role = WidgetRole.Tick }
                + Handles.Free(from)
                + Handles.Free(to)
                + new Part(new Primitive.Label($"{start.Distance(end)}", start.Toward(end, 0.5d)) { Priority = 1 }) { Role = WidgetRole.Readout },
        };

    // --- [COUNTS]

    public static Widget Array(Parameter<int> count, Parameter<double> spacing, Guid source, Plane plane) =>
        new Motion.Translate(spacing, plane, Axes.X) switch {
            var step =>
                Handles.Ring(Handles.Grip(step) with { Step = Some<Parameter>(count), Readout = Some<Reading>($"{count} × {spacing}") })
                + new Part(new Primitive.Object(source)) {
                    Role = WidgetRole.Preview,
                    Repeat = Some<(Scalar Count, Place Offset, Scalar Turn)>((count - 1d, Place.On(new Plane(Point3d.Origin, plane.XAxis, plane.YAxis), spacing, 0d), 0d)),
                    Motions = [step],
                },
        };

    // --- [TIME]

    public static Widget Timeline(Parameter<double> playhead, Seq<(Parameter<double> Key, Parameter<bool> Chosen)> keys, Curve path, double duration) =>
        new Rail(path, 0d, duration) switch {
            var rail => keys.Map(key => keys.Filter(other => !ReferenceEquals(other.Key, key.Key)) switch {
                var others => Handles.Grip(new Drag(new Motion.Along(key.Key, rail)) {
                    Joins = others.Map(static other => ((Scalar)other.Chosen, (Parameter)other.Key)),
                    Snaps = others.Map(static other => (Scalar)other.Key),
                }) with { Look = Handles.Diamond },
            }) switch {
                var marks =>
                    new Part(new Primitive.Ruler(rail, Graduations.Time())) {
                        Role = WidgetRole.Tick, Input = new PartInput.Enclose([.. marks.Zip(keys).Map(static pair => (Place.Of(pair.First), (Parameter)pair.Second.Chosen))]),
                    }
                    + new Part(new Primitive.Ruler(rail, []) { Drawn = Some<(Scalar, Scalar)>((0d, playhead)), Labeled = false }) { Role = WidgetRole.Span }
                    + Handles.Ring(Handles.Grip(new Motion.Along(playhead, rail)) with { Role = WidgetRole.Axis })
                    + marks.Fold(Widget.Empty, static (held, next) => held + Handles.Ring(next)),
            },
        };
}
