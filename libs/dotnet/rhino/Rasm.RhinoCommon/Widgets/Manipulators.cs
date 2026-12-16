using NodaTime;
using Rasm.RhinoCommon.Display.Conduits;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Manipulators {
    private static readonly WidgetStyle s_dot = new() { Point = PointStyle.RoundControlPoint };
    private static readonly WidgetStyle s_square = new() { Point = PointStyle.ControlPoint };
    private static readonly WidgetStyle s_diamond = new() { Point = PointStyle.DiamondControlPoint };
    private static readonly WidgetStyle s_span = new() { Width = Some<Scalar>(2d) };
    private static readonly WidgetStyle s_lined = new() { Fade = new Rhino.Geometry.Interval(0.02d, 0.10d) };

    // --- [RANGES]

    public static Widget Range(Bound<double> low, Bound<double> high, Rail rail) {
        (Bound<double> start, Bound<double> end) = (low.Below(high), high.Above(low));
        return Ruled(rail, start)
            + new WidgetPart(new Primitive.Ruler(rail, []) { Drawn = Some((start.Number(), end.Number())), Labeled = false }) { Role = WidgetRole.Line, Style = s_span }
            + Handles.Of(new Motion.Along(start, rail))
            + Handles.Of(new Motion.Along(end, rail));
    }

    public static Widget Stops(Bound choice, Curve curve)
        => Labels(choice) switch {
            { Count: > 1 and var count } labels => Stopped(choice, labels, new Rail(curve, 0d, count - 1d)),
            _ => Widget.Empty,
        };

    private static Widget Stopped(Bound choice, Seq<string> labels, Rail rail)
        => new WidgetPart(new Primitive.Ruler(rail, [new Graduation(1d, new ReadoutFormat.Named(labels))])) { Role = WidgetRole.Tick } + Handles.Of(new Motion.Along(choice, rail));

    public static Widget Falloff(Bound<double> inner, Bound<double> outer, Plane plane) {
        (Bound<double> near, Bound<double> far) = (inner.Below(outer), outer.Above(inner));
        return new WidgetPart(new Primitive.Sector(plane, 0d, far, 0d, double.Tau) {
            Fill = new Gradient(plane.Origin, ScalarPoint.Polar(plane, far, 0d), GradientType.Radial, [
                new GradientStop(near / far.Number().Max(RhinoMath.ZeroTolerance), WidgetStyleSheet.Falloff),
                new GradientStop(1d, WidgetStyleSheet.Falloff.With(new ColorModifier.Adjust(ColorChannel.Alpha, 0d))),
            ]),
        }) { Role = WidgetRole.Falloff }
            + Handles.Of(new Motion.Translate(near, plane, Axes.X))
            + Handles.Of(new Motion.Translate(far, plane, Axes.X));
    }

    // --- [ANGLES]

    public static Widget Polar(Bound<double> angle, Bound<double> radius, Plane plane) {
        double most = Handles.Ranged(radius).Map(static range => range.T1).IfNone(1d);
        return new WidgetPart(new Primitive.Ruler(Turn(plane, most), Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees))) { Role = WidgetRole.Tick }
            + new WidgetPart(new Primitive.Sector(plane, 0d, radius, 0d, angle)) { Role = WidgetRole.Sweep }
            + Read(Handles.Reach(radius, angle, plane), Readout.Of($"{radius}<{angle}"));
    }

    public static Widget Sun(Bound<double> azimuth, Bound<double> altitude, Plane ground, double radius) {
        Rail ring = Turn(ground, radius);
        Rail arc = new(new ArcCurve(new Arc(new Plane(ground.Origin, ground.XAxis, ground.ZAxis), radius, double.Pi / 2d)), 0d, double.Pi / 2d);
        Motion facing = new Motion.Rotate(azimuth, ground);
        Handle sun = Gripping(Handles.Of(new Motion.Along(altitude, arc)), grip => grip with { Motions = [facing, .. grip.Motions] });
        return new WidgetPart(new Primitive.Ruler(ring, Graduation.Compass(DimensionStyle.AngleDisplayFormat.DecimalDegrees))) { Role = WidgetRole.Tick }
            + Handles.Of(new Motion.Along(azimuth, ring))
            + new WidgetPart(new Primitive.Ruler(arc, Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees))) { Role = WidgetRole.Tick, Motions = [facing], Group = Some(sun.Grip) }
            + sun
            + new WidgetPart(new Primitive.Path(ground.Origin, ScalarPoint.Of(sun.Grip)) { End = DimensionStyle.ArrowType.SolidTriangle }) { Role = WidgetRole.Guide };
    }

    public static Widget SunPath(Bound<SunWindow> window, SunSite site, Sphere dome)
        => window.Value.Map(held => Pathed(window, dome, Placed(site, dome), held, held.Start.Date.AtMidnight())).IfNone(Widget.Empty);

    private static Widget Pathed(Bound<SunWindow> window, Sphere dome, Func<LocalDateTime, ScalarPoint> placed, SunWindow held, LocalDateTime midnight) {
        Rail day = new(new Primitive.Path(toSeq(Enumerable.Range(0, (int)(NodaTime.Duration.FromDays(1) / held.Step.ToDuration()) + 1))
            .Map(index => placed(midnight.PlusTicks(index * held.Step.ToDuration().BclCompatibleTicks)))) { Degree = 3 }, 0d, NodaTime.Duration.FromDays(1).TotalSeconds);
        return new WidgetPart(new Primitive.Path(held.Frames.Map(placed)) { Degree = 3 }) { Role = WidgetRole.Line, Style = s_lined }
            + new WidgetPart(new Primitive.Ruler(day, Graduation.Time) { Labeled = false }) { Role = WidgetRole.Tick }
            + new WidgetPart(new Primitive.Path(dome.Center)) { Role = WidgetRole.Guide }
            + Handles.Of(new Motion.Along(Clocked(window, static held => held.Start, static (held, start) => SunWindow.Validated(start, held.End, held.Step)), day))
            + Handles.Of(new Motion.Along(Clocked(window, static held => held.End, static (held, end) => SunWindow.Validated(held.Start, end, held.Step)), day));
    }

    private static Func<LocalDateTime, ScalarPoint> Placed(SunSite site, Sphere dome) => local => dome.Center + dome.Radius * site.Direction(site.InstantOf(local));

    private static Bound<double> Clocked(Bound<SunWindow> bound, Func<SunWindow, LocalDateTime> read, Func<SunWindow, LocalDateTime, Fin<SunWindow>> write)
        => bound.Part(new Key.Named(nameof(LocalTime)), held => (double)read(held).TimeOfDay.TickOfDay / NodaConstants.TicksPerSecond,
            (held, seconds) => write(held, read(held).Date.At(LocalTime.FromTicksSinceMidnight(long.Clamp((long)(seconds * NodaConstants.TicksPerSecond), 0L, NodaConstants.TicksPerDay - 1L))))) with {
            Domain = new Domain<double>.Measured(new Scale(new Rasm.UI.Editing.Quantities.Dimension.Time(NodaTime.Duration.FromMinutes(1))).Within(0d, NodaTime.Duration.FromDays(1).TotalSeconds)),
        };

    // --- [EXTENTS]

    public static Widget Bounds(Bound<Rhino.Geometry.Interval> x, Bound<Rhino.Geometry.Interval> y, Plane plane) {
        ((Bound<double> left, Bound<double> right), (Bound<double> bottom, Bound<double> top)) = (Ends(x), Ends(y));
        (ScalarPoint a, ScalarPoint b, ScalarPoint c, ScalarPoint d) = (
            ScalarPoint.On(plane, left, bottom), ScalarPoint.On(plane, right, bottom), ScalarPoint.On(plane, right, top), ScalarPoint.On(plane, left, top));
        return new WidgetPart(new Primitive.Path(a, b, c, d) { Closed = true }) { Role = WidgetRole.Line }
            + Ruled(new Rail(new Primitive.Path(a, b), left, right), left)
            + new WidgetPart(new Primitive.Ruler(new Rail(new Primitive.Path(a, d), bottom, top), Ladder(bottom)) { Side = RulerSide.Right }) { Role = WidgetRole.Tick }
            + Seq((left, bottom), (right, bottom), (right, top), (left, top)).Map(corner => Cornered(corner.Item1, corner.Item2, plane)).Fold(Widget.Empty, static (widget, corner) => widget + corner);
    }

    private static (Bound<double> Low, Bound<double> High) Ends(Bound<Rhino.Geometry.Interval> bound)
        => (Lens(bound, 0), Lens(bound, 1)) switch { var (low, high) => (low.Below(high), high.Above(low)) };

    private static Bound<double> Lens(Bound<Rhino.Geometry.Interval> bound, int index)
        => bound.Part(new Key.Ordinal((uint)index), held => held[index], (held, value) => index is 0 ? new Rhino.Geometry.Interval(value, held.T1) : new Rhino.Geometry.Interval(held.T0, value));

    private static Widget Cornered(Bound<double> x, Bound<double> y, Plane plane)
        => Gripping(Read(Handles.Of(new Drag(new Motion.Translate(x, plane, Axes.X), new Motion.Translate(y, plane, Axes.Y))), Readout.Of($"{x} × {y}")), static grip => grip with { Style = s_square });

    public static Widget Section(Bound<double> depth, Plane plane, Rhino.Geometry.Interval extent, double half) {
        Bound<double> held = depth.Within(extent.Min, extent.Max);
        Motion push = new Motion.Translate(held, plane, Axes.Z);
        return new WidgetPart(new Primitive.Path(ScalarPoint.On(plane, -half, -half), ScalarPoint.On(plane, half, -half), ScalarPoint.On(plane, half, half), ScalarPoint.On(plane, -half, half)) { Closed = true }) {
            Role = WidgetRole.Sweep, Motions = [push],
        }
            + new WidgetPart(new Primitive.Ruler(new Rail(new LineCurve(plane.PointAt(half, half, extent.T0), plane.PointAt(half, half, extent.T1)), extent.T0, extent.T1), Ladder(held)) {
                Drawn = Some<(Scalar, Scalar)>((extent.T0, held.Number())),
            }) { Role = WidgetRole.Tick }
            + Handles.Of(push).Arrowed(plane);
    }

    // --- [POINTS]

    public static Widget Tape(Bound<Point3d> from, Bound<Point3d> to, Seq<Graduation> graduations) {
        Scalar length = ((ScalarPoint)from).Distance(to);
        return new WidgetPart(new Primitive.Ruler(new Rail(new Primitive.Path(from, to), 0d, length), graduations)) { Role = WidgetRole.Tick, Readout = Some(Readout.Of($"{length}")) }
            + Handles.Point(from)
            + Handles.Point(to);
    }

    public static Widget Graph(Seq<Bound<Point3d>> nodes, Seq<(Bound<Point3d> From, Bound<Point3d> To)> joins)
        => nodes.Fold(
            new Widget(joins.Map(static join => new WidgetPart(new Primitive.Path(join.From, join.To)) { Role = WidgetRole.Line })),
            static (widget, node) => widget + Handles.Point(node));

    public static Widget Array(Bound<int> count, Bound<double> spacing, Guid source, Plane plane) {
        Motion step = new Motion.Translate(spacing, plane, Axes.X);
        return Gripping(Read(Handles.Of(step), Readout.Of($"{count} × {spacing}")), grip => grip with { Step = Some<Bound>(count) })
            + new WidgetPart(new Primitive.Object(source)) {
                Role = WidgetRole.Preview,
                Repeat = Some<(Scalar Count, ScalarPoint Offset, Scalar Rotation)>((count - 1d, ScalarPoint.Origin.Offset(plane, spacing, 0d), 0d)),
                Motions = [step],
            };
    }

    // --- [CHOICES]

    public static Widget Radial(Bound choice, ScalarPoint at, Scalar radius, Option<Scalar> shown = default)
        => new(Labels(choice) switch {
            var labels => labels.Map((label, index) => new WidgetPart(
                new Primitive.Sector(Plane.WorldXY, radius * 0.37d, radius, double.Tau * (index - 0.5d) / labels.Count, double.Tau * (index + 0.5d) / labels.Count),
                new Primitive.Label(label, ScalarPoint.Polar(Plane.WorldXY, (radius * 0.37d + radius) * 0.5d, double.Tau * index / labels.Count))) {
                Role = WidgetRole.Sweep, Style = s_dot, Frame = new PartFrame.Facing(at), Input = new PartInput.Choose(choice, index), Shown = shown,
            }),
        });

    // --- [TIME]

    public static Widget Timeline(Bound<double> playhead, Seq<(Bound<double> Key, Bound<bool> Chosen)> keys, Curve path, double duration) {
        Rail rail = new(path, 0d, duration);
        Seq<(Scalar When, Bound Of)> joins = keys.Map(static held => (When: (Scalar)held.Chosen, Of: (Bound)held.Key)).Strict();
        Seq<Handle> marks = keys.Map(key => Gripping(
            Handles.Of(new Drag(new Motion.Along(Marked(key.Key, keys), rail)) { Joins = joins }), static grip => grip with { Style = s_diamond })).Strict();
        return new WidgetPart(new Primitive.Ruler(rail, Graduation.Time)) {
            Role = WidgetRole.Tick, Input = new PartInput.Enclose(marks.Zip(keys, static (mark, key) => (ScalarPoint.Of(mark.Grip), key.Chosen)).Strict()),
        }
            + new WidgetPart(new Primitive.Ruler(rail, []) { Drawn = Some<(Scalar, Scalar)>((0d, playhead.Number())), Labeled = false }) { Role = WidgetRole.Line, Style = s_span }
            + Gripping(Handles.Of(new Motion.Along(playhead, rail)), static grip => grip with { Role = WidgetRole.Axis })
            + marks.Fold(Widget.Empty, static (widget, mark) => widget + mark);
    }

    private static Bound<double> Marked(Bound<double> key, Seq<(Bound<double> Key, Bound<bool> Chosen)> keys)
        => key with {
            Domain = new Domain<double>.Measured((key.Domain is Domain<double>.Measured { Scale: var scale } ? scale : Scale.Free) with {
                Landmarks = keys.Filter(held => held.Key.Key != key.Key && !(held.Chosen.Value == Some(true))).Choose(static held => held.Key.Value.Map(at => new Landmark(at, held.Key.Name))).Strict(),
            }),
        };

    // --- [PARTS]

    private static Widget Ruled(Rail rail, Bound value) => new WidgetPart(new Primitive.Ruler(rail, Ladder(value))) { Role = WidgetRole.Tick };

    private static Seq<Graduation> Ladder(Bound value)
        => BoundComponents.For(value).Bind(codec => codec.Rows(value)).ToOption().Bind(static rows => rows.Head).Map(static row => Handles.Graded(row, [])).IfNone(Seq<Graduation>());

    private static Seq<string> Labels(Bound choice)
        => BoundComponents.For(choice).Map(codec => codec.Formats(choice)).ToOption().Bind(static formats => formats.Head)
            .Bind(static format => format is ReadoutFormat.Named { Labels: var labels } ? Some(labels) : None)
            .IfNone(Seq<string>());

    private static Rail Turn(Plane plane, double radius) => new(new ArcCurve(new Circle(plane, radius)), 0d, double.Tau);

    private static Handle Gripping(Handle handle, Func<WidgetPart, WidgetPart> change) => handle with { Grip = change(handle.Grip) };

    private static Handle Read(Handle handle, Readout readout) => Gripping(handle, grip => grip with { Readout = Some(readout) });
}
