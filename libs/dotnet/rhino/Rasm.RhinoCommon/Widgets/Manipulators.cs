using NodaTime;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Settings;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Manipulator {
    public Seq<Graduation> Graduations { get; init; }
    public Drag Drag { get; init; } = new();

    // --- [CASES]

    public sealed record Range(Bound<double> Low, Bound<double> High, Rail Rail) : Manipulator;

    public sealed record Stops(Bound Choice, Curve Curve) : Manipulator;

    public sealed record Polar(Bound<double> Angle, Bound<double> Radius, Plane Plane) : Manipulator;

    public sealed record Sun(Bound<double> Azimuth, Bound<double> Altitude, Plane Ground, double Radius) : Manipulator;

    public sealed record Falloff(Bound<double> Inner, Bound<double> Outer, Plane Plane) : Manipulator;

    public sealed record Bounds(Bound<Interval> X, Bound<Interval> Y, Plane Plane) : Manipulator;

    public sealed record Section(Bound<double> Depth, Plane Plane, Interval Extent, double Half) : Manipulator;

    public sealed record Tape(Bound<Point3d> From, Bound<Point3d> To) : Manipulator;

    public sealed record Array(Bound<int> Count, Bound<double> Spacing, Guid Source, Plane Plane) : Manipulator;

    public sealed record Timeline(Bound<double> Playhead, Seq<(Bound<double> Key, Bound<bool> Chosen)> Keys, Curve Path, double Duration) : Manipulator;

    public sealed record Graph(Seq<Bound<Point3d>> Nodes, Seq<(Bound<Point3d> From, Bound<Point3d> To)> Joins) : Manipulator;

    public sealed record Radial(Bound Choice, ScalarPoint At, Scalar Radius) : Manipulator {
        public Option<Scalar> Shown { get; init; }
    }

    public sealed record SunPath(Bound<SunWindow> Window, SunSite Site, Sphere Dome) : Manipulator;

    // --- [CONVERSIONS]

    public static implicit operator Widget(Manipulator manipulator) => manipulator.Drawn;

    public static Widget operator +(Manipulator left, Widget right) => left.Drawn + right;

    // --- [STYLES]

    private static readonly WidgetStyle s_dot = new() { Point = PointStyle.RoundControlPoint };
    private static readonly WidgetStyle s_square = new() { Point = PointStyle.ControlPoint };
    private static readonly WidgetStyle s_diamond = new() { Point = PointStyle.DiamondControlPoint };
    private static readonly WidgetStyle s_span = new() { Width = Some<Scalar>(2d) };
    private static readonly WidgetStyle s_lined = new() { Fade = new Interval(0.02d, 0.10d) };

    // --- [DRAWING]

    private Widget Drawn
        => this switch {
            Range { Low: var low, High: var high, Rail: var rail } => new WidgetPart(new Primitive.Ruler(rail, Ladder(low))) { Role = WidgetRole.Tick }
                + new WidgetPart(new Primitive.Ruler(rail, []) { Drawn = Some<(Scalar, Scalar)>((low.Number(), high.Number())), Labeled = false }) { Role = WidgetRole.Line, Style = s_span }
                + Held(new Drag(new Motion.Along(low, rail)) { Limits = [(rail.From, high.Number())] })
                + Held(new Drag(new Motion.Along(high, rail)) { Limits = [(low.Number(), rail.To)] }),
            Stops { Choice: var choice, Curve: var curve } => Labels(choice).Count switch {
                > 1 and var count => new WidgetPart(new Primitive.Ruler(new Rail(curve, 0d, count - 1d), [new Graduation(1d, 1, new ReadoutFormat.Named(Labels(choice)))])) { Role = WidgetRole.Tick }
                    + Held(new Motion.Along(choice, new Rail(curve, 0d, count - 1d))),
                _ => Widget.Empty,
            },
            Polar { Angle: var angle, Radius: var radius, Plane: var plane } => Polared(angle, radius, plane, Handles.Ranged(radius).Map(static range => range.T1).IfNone(1d)),
            Sun { Azimuth: var azimuth, Altitude: var altitude, Ground: var ground, Radius: var radius } => Sunned(azimuth, altitude, ground, radius),
            Falloff { Inner: var inner, Outer: var outer, Plane: var plane } => new WidgetPart(new Primitive.Sector(plane, 0d, outer, 0d, double.Tau) {
                Fill = new Gradient(plane.Origin, ScalarPoint.Polar(plane, outer, 0d), GradientType.Radial, [
                        new GradientStop(inner / outer.Number().Max(RhinoMath.ZeroTolerance), WidgetStyleSheet.Falloff),
                        new GradientStop(1d, WidgetStyleSheet.Falloff.With(new ColorModifier.Adjust(ColorChannel.Alpha, 0d))),
                    ]),
            }) { Role = WidgetRole.Falloff }
                + Held(new Drag(new Motion.Translate(inner, plane, Axes.X)) { Limits = [(0d, outer.Number())] })
                + Held(new Drag(new Motion.Translate(outer, plane, Axes.X)) { Limits = [(inner.Number(), double.MaxValue)] }),
            Bounds { X: var x, Y: var y, Plane: var plane } => Bounded(x, y, plane),
            Section { Depth: var depth, Plane: var plane, Extent: var extent, Half: var half } => Sectioned(depth, plane, extent, half),
            Tape { From: var from, To: var to } => new WidgetPart(new Primitive.Ruler(new Rail(new Primitive.Path(from, to), 0d, ((ScalarPoint)from).Distance(to)), Graduations)) {
                Role = WidgetRole.Tick, Readout = Some(Readout.Of($"{((ScalarPoint)from).Distance(to)}")),
            }
                + (Handles.Point(from) with { Drag = Drag })
                + (Handles.Point(to) with { Drag = Drag }),
            Array { Count: var count, Spacing: var spacing, Source: var source, Plane: var plane } => Arrayed(count, spacing, source, plane),
            Timeline { Playhead: var playhead, Keys: var keys, Path: var path, Duration: var duration } => Timed(playhead, keys, new Rail(path, 0d, duration)),
            Graph { Nodes: var nodes, Joins: var joins } => new Widget(joins.Map(static join => new WidgetPart(new Primitive.Path(join.From, join.To)) { Role = WidgetRole.Line }))
                + nodes.Fold(Widget.Empty, (widget, node) => widget + (Handles.Point(node) with { Drag = Drag })),
            Radial { Choice: var choice, At: var at, Radius: var radius, Shown: var shown } => Radiated(choice, at, radius, shown),
            SunPath { Window: var window, Site: var site, Dome: var dome } => Pathed(window, site, dome),
        };

    private Handle Held(Drag drag) => Handles.Of(drag) with { Drag = Drag, Graduations = Graduations };

    private Seq<Graduation> Ladder(Bound value)
        => Graduations.IsEmpty
            ? BoundComponents.Of(value).Bind(codec => codec.Rows(value)).ToOption().Bind(static rows => rows.Head).Map(static row => Graduation.Number(
                row.Increment > 0d ? (int)-double.Floor(double.Log10(row.Increment)) : 0,
                double.IsFinite(row.Range.Length) ? row.Range.Length : 0d,
                row.Format)).IfNone(Seq<Graduation>())
            : Graduations;

    private static Seq<string> Labels(Bound choice)
        => BoundComponents.Of(choice).Map(codec => codec.Formats(choice)).ToOption().Bind(static formats => formats.Head)
            .Bind(static format => format is ReadoutFormat.Named { Labels: var labels } ? Some(labels) : None)
            .IfNone(Seq<string>());

    private static Rail Turn(Plane plane, double radius) => new(new ArcCurve(new Circle(plane, radius)), 0d, double.Tau);

    private static Handle Gripping(Handle handle, Func<WidgetPart, WidgetPart> change) => handle with { Grip = change(handle.Grip) };

    private static Handle Read(Handle handle, Readout readout) => Gripping(handle, grip => grip with { Readout = Some(readout) });

    private static Handle Styled(Handle handle, WidgetStyle style) => Gripping(handle, grip => grip with { Style = grip.Style.Combine(style) });

    private Widget Polared(Bound<double> angle, Bound<double> radius, Plane plane, double most)
        => Polared(angle, radius, plane, most, Read(Held(new Drag(new Motion.Rotate(angle, plane), new Motion.Translate(radius, plane, Axes.X))), Readout.Of($"{radius}<{angle}")));

    private Widget Polared(Bound<double> angle, Bound<double> radius, Plane plane, double most, Handle grip)
        => new WidgetPart(new Primitive.Ruler(Turn(plane, most), Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees))) { Role = WidgetRole.Tick }
            + new WidgetPart(new Primitive.Ruler(new Rail(new Primitive.Path(plane.Origin, ScalarPoint.Polar(plane, most, angle)), 0d, most), Ladder(radius))) {
                Role = WidgetRole.Tick, Group = Some(grip.Grip), Shown = Some(Handles.Engaged(grip.Grip)),
            }
            + new WidgetPart(new Primitive.Sector(plane, 0d, radius, 0d, angle)) { Role = WidgetRole.Sweep }
            + grip;

    private Widget Sunned(Bound<double> azimuth, Bound<double> altitude, Plane ground, double radius)
        => Sunned(Turn(ground, radius), new Rail(new ArcCurve(new Arc(new Plane(ground.Origin, ground.XAxis, ground.ZAxis), radius, double.Pi / 2d)), 0d, double.Pi / 2d),
            new Motion.Rotate(azimuth, ground), azimuth, altitude, ground);

    private Widget Sunned(Rail ring, Rail arc, Motion facing, Bound<double> azimuth, Bound<double> altitude, Plane ground)
        => Sunned(ring, arc, facing, azimuth, altitude, ground, Gripping(Held(new Motion.Along(altitude, arc)), grip => grip with { Motions = [facing, .. grip.Motions] }));

    private Widget Sunned(Rail ring, Rail arc, Motion facing, Bound<double> azimuth, Bound<double> altitude, Plane ground, Handle sun)
        => new WidgetPart(new Primitive.Ruler(ring, Graduation.Compass(DimensionStyle.AngleDisplayFormat.DecimalDegrees))) { Role = WidgetRole.Tick }
            + Held(new Motion.Along(azimuth, ring))
            + new WidgetPart(new Primitive.Ruler(arc, Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees))) { Role = WidgetRole.Tick, Motions = [facing], Group = Some(sun.Grip) }
            + sun
            + new WidgetPart(new Primitive.Path(ground.Origin, ScalarPoint.Of(sun.Grip)) { End = DimensionStyle.ArrowType.SolidTriangle }) { Role = WidgetRole.Guide };

    private Widget Bounded(Bound<Interval> x, Bound<Interval> y, Plane plane)
        => Bounded(plane, Lens(x, 0), Lens(x, 1), Lens(y, 0), Lens(y, 1),
            ScalarPoint.On(plane, x.Number(0), y.Number(0)), ScalarPoint.On(plane, x.Number(1), y.Number(0)), ScalarPoint.On(plane, x.Number(1), y.Number(1)), ScalarPoint.On(plane, x.Number(0), y.Number(1)),
            x, y);

    private Widget Bounded(Plane plane, Bound<double> left, Bound<double> right, Bound<double> bottom, Bound<double> top,
        ScalarPoint a, ScalarPoint b, ScalarPoint c, ScalarPoint d, Bound<Interval> x, Bound<Interval> y)
        => new WidgetPart(new Primitive.Path(a, b, c, d) { Closed = true }) { Role = WidgetRole.Line }
            + new WidgetPart(new Primitive.Ruler(new Rail(new Primitive.Path(a, b), x.Number(0), x.Number(1)), Ladder(left))) { Role = WidgetRole.Tick }
            + new WidgetPart(new Primitive.Ruler(new Rail(new Primitive.Path(a, d), y.Number(0), y.Number(1)), Ladder(bottom)) { Side = RulerSide.Right }) { Role = WidgetRole.Tick }
            + Cornered(left, bottom, plane, (double.MinValue, x.Number(1)), (double.MinValue, y.Number(1)))
            + Cornered(right, bottom, plane, (x.Number(0), double.MaxValue), (double.MinValue, y.Number(1)))
            + Cornered(right, top, plane, (x.Number(0), double.MaxValue), (y.Number(0), double.MaxValue))
            + Cornered(left, top, plane, (double.MinValue, x.Number(1)), (y.Number(0), double.MaxValue));

    private Widget Cornered(Bound<double> x, Bound<double> y, Plane plane, (Scalar Low, Scalar High) alongX, (Scalar Low, Scalar High) alongY)
        => Read(Styled(Held(new Drag(new Motion.Translate(x, plane, Axes.X), new Motion.Translate(y, plane, Axes.Y)) { Limits = [alongX, alongY] }), s_square), Readout.Of($"{x} × {y}"));

    private Widget Sectioned(Bound<double> depth, Plane plane, Interval extent, double half)
        => Sectioned(new Motion.Translate(depth, plane, Axes.Z), depth, plane, extent, half);

    private Widget Sectioned(Motion push, Bound<double> depth, Plane plane, Interval extent, double half)
        => new WidgetPart(new Primitive.Path(ScalarPoint.On(plane, -half, -half), ScalarPoint.On(plane, half, -half), ScalarPoint.On(plane, half, half), ScalarPoint.On(plane, -half, half)) { Closed = true }) {
            Role = WidgetRole.Sweep, Motions = [push],
        }
            + new WidgetPart(new Primitive.Ruler(new Rail(new LineCurve(plane.PointAt(half, half, extent.T0), plane.PointAt(half, half, extent.T1)), extent.T0, extent.T1), Ladder(depth)) {
                Drawn = Some<(Scalar, Scalar)>((extent.T0, depth.Number())),
            }) { Role = WidgetRole.Tick }
            + Gripping(Held(new Drag(push) { Limits = [(extent.T0, extent.T1)] }), grip => grip with {
                Primitives = [new Primitive.Path(ScalarPoint.Origin, new ScalarPoint(0d, 0d, GumballSettings.GumballRadius)) { End = DimensionStyle.ArrowType.SolidTriangle }],
                Role = WidgetRole.Axis,
                Frame = new PartFrame.Sized(plane),
            });

    private Widget Arrayed(Bound<int> count, Bound<double> spacing, Guid source, Plane plane)
        => Arrayed(new Motion.Translate(spacing, plane, Axes.X), count, spacing, source, plane);

    private Widget Arrayed(Motion step, Bound<int> count, Bound<double> spacing, Guid source, Plane plane)
        => Read(Held(step) with { Steps = Some<Bound>(count) }, Readout.Of($"{count} × {spacing}"))
            + new WidgetPart(new Primitive.Object(source)) {
                Role = WidgetRole.Preview,
                Repeat = Some<(Scalar Count, ScalarPoint Offset, Scalar Rotation)>((count - 1d, ScalarPoint.Origin.Offset(plane, spacing, 0d), 0d)),
                Motions = [step],
            };

    private Widget Timed(Bound<double> playhead, Seq<(Bound<double> Key, Bound<bool> Chosen)> keys, Rail rail)
        => Timed(playhead, keys, rail, keys.Map(key => Styled(Held(new Drag(new Motion.Along(key.Key, rail)) {
            Joins = keys.Map(static held => (When: (Scalar)held.Chosen, Of: (Bound)held.Key)).Strict(),
            Snaps = keys.Map(static held => (Scalar)held.Key).Strict(),
        }), s_diamond)).Strict());

    private Widget Timed(Bound<double> playhead, Seq<(Bound<double> Key, Bound<bool> Chosen)> keys, Rail rail, Seq<Handle> marks)
        => new WidgetPart(new Primitive.Ruler(rail, Graduation.Time)) {
            Role = WidgetRole.Tick, Input = new PartInput.Enclose(marks.Zip(keys, static (mark, key) => (ScalarPoint.Of(mark.Grip), key.Chosen)).Strict()),
        }
            + new WidgetPart(new Primitive.Ruler(rail, []) { Drawn = Some<(Scalar, Scalar)>((0d, playhead.Number())), Labeled = false }) { Role = WidgetRole.Line, Style = s_span }
            + Gripping(Held(new Motion.Along(playhead, rail)), static grip => grip with { Role = WidgetRole.Axis })
            + marks.Fold(Widget.Empty, static (widget, mark) => widget + mark);

    private static Widget Radiated(Bound choice, ScalarPoint at, Scalar radius, Option<Scalar> shown)
        => Labels(choice) switch {
            { IsEmpty: true } => Widget.Empty,
            var labels => new Widget(labels.Map((label, index) => new WidgetPart(
                new Primitive.Sector(Plane.WorldXY, radius * 0.37d, radius, double.Tau * (index - 0.5d) / labels.Count, double.Tau * (index + 0.5d) / labels.Count),
                new Primitive.Label(label, ScalarPoint.Polar(Plane.WorldXY, (radius * 0.37d + radius) * 0.5d, double.Tau * index / labels.Count))) {
                Role = WidgetRole.Sweep, Style = s_dot, Frame = new PartFrame.Facing(at), Input = new PartInput.Choose(choice, index), Shown = shown,
            })),
        };

    private Widget Pathed(Bound<SunWindow> window, SunSite site, Sphere dome)
        => window.Value.Map(held => Pathed(window, site, dome, held, held.Start.Date.AtMidnight())).IfNone(Widget.Empty);

    private Widget Pathed(Bound<SunWindow> window, SunSite site, Sphere dome, SunWindow held, LocalDateTime midnight)
        => Pathed(window, dome, new Rail(new Primitive.Path(toSeq(Enumerable.Range(0, (int)(NodaTime.Duration.FromDays(1) / held.Step.ToDuration()) + 1))
                .Map(index => (ScalarPoint)Placed(site, dome, midnight.PlusTicks(index * held.Step.ToDuration().BclCompatibleTicks)))) { Degree = 3 },
                0d, NodaTime.Duration.FromDays(1).TotalSeconds),
            held.Frames.Map(frame => (ScalarPoint)Placed(site, dome, frame)));

    private Widget Pathed(Bound<SunWindow> window, Sphere dome, Rail day, Seq<ScalarPoint> arc)
        => new WidgetPart(new Primitive.Path(arc) { Degree = 3 }) { Role = WidgetRole.Line, Style = s_lined }
            + new WidgetPart(new Primitive.Ruler(day, Graduation.Time) { Labeled = false }) { Role = WidgetRole.Tick }
            + new WidgetPart(new Primitive.Path(dome.Center)) { Role = WidgetRole.Guide }
            + Held(new Motion.Along(Clocked(window, static held => held.Start, static (held, start) => SunWindow.Validated(start, held.End, held.Step)), day))
            + Held(new Motion.Along(Clocked(window, static held => held.End, static (held, end) => SunWindow.Validated(held.Start, end, held.Step)), day));

    private static Point3d Placed(SunSite site, Sphere dome, LocalDateTime local)
        => dome.Center + dome.Radius * (Transform.Rotation(site.North.Radians.ToDouble() - double.Pi / 2d, Vector3d.ZAxis, Point3d.Origin)
            * Rhino.Render.Sun.SunDirection(site.Place.Latitude.Degrees.ToDouble(), site.Place.Longitude.Degrees.ToDouble(), site.InstantOf(local).ToDateTimeUtc()));

    // --- [LENSES]

    private static Bound<double> Lens(Bound<Interval> bound, int index)
        => new(new Key.Ordinal((uint)index).Under(bound.Key), bound.Name, bound.Value.Map(held => held[index]),
            edit => bound.Edited(edit.In<Interval>(held => Some(held[index]), (held, value) => index is 0 ? new Interval(value, held.T1) : new Interval(held.T0, value)))) {
            Settable = bound.Settable, Mixed = bound.Mixed, Refused = bound.Refused, Format = bound.Format, Help = bound.Help,
        };

    private static Bound<double> Clocked(Bound<SunWindow> bound, Func<SunWindow, LocalDateTime> read, Func<SunWindow, LocalDateTime, Fin<SunWindow>> write)
        => new(new Key.Named(nameof(LocalTime)).Under(bound.Key), bound.Name, bound.Value.Map(held => (double)read(held).TimeOfDay.TickOfDay / NodaConstants.TicksPerSecond),
            edit => bound.Edited(edit.In<SunWindow>(
                held => Some((double)read(held).TimeOfDay.TickOfDay / NodaConstants.TicksPerSecond),
                (held, seconds) => write(held, read(held).Date.At(LocalTime.FromTicksSinceMidnight(long.Clamp((long)(seconds * NodaConstants.TicksPerSecond), 0L, NodaConstants.TicksPerDay - 1L))))))) {
            Settable = bound.Settable, Mixed = bound.Mixed, Refused = bound.Refused, Format = bound.Format, Help = bound.Help,
            Domain = new Domain<double>.Measured(new Scale(new Quantity.Time(NodaTime.Duration.FromMinutes(1))).Within(0d, NodaTime.Duration.FromDays(1).TotalSeconds)),
        };
}
