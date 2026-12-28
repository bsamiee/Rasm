using NodaTime;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets.Interaction;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Manipulators {
    private static readonly WidgetStyle s_dot = new() { Point = PointStyle.RoundControlPoint };
    private static readonly WidgetStyle s_square = new() { Point = PointStyle.ControlPoint };
    private static readonly WidgetStyle s_diamond = new() { Point = PointStyle.DiamondControlPoint };
    private static readonly WidgetStyle s_span = new() { Width = Some<Scalar>(2d) };
    private static readonly WidgetStyle s_lined = new() { Fade = new Rhino.Geometry.Interval(0.02d, 0.10d) };

    // --- [RANGES]

    public static Widget Range(Bound<double> low, Bound<double> high, Track track, Seq<Graduation> graduations = default)
        => Windowed(track, low, high, s_span, bound => graduations.IsEmpty ? Ladder(bound) : graduations);

    public static Widget Falloff(Bound<double> inner, Bound<double> outer, Plane plane) {
        (Bound<double> near, Bound<double> far) = (inner.Below(outer), outer.Above(inner));
        return new WidgetPart(new Primitive.Sector(plane, 0d, far, 0d, double.Tau) {
            Fill = new Gradient(plane.Origin, ScalarPoint.Polar(plane, far, 0d), GradientType.Radial, [
                new GradientStop(near / far.Number().Max(RhinoMath.ZeroTolerance), WidgetStyleSheet.Falloff),
                new GradientStop(1d, WidgetStyleSheet.Falloff.With(new ColorModifier.Adjust { Alpha = 0d })),
            ]),
        }) { Role = WidgetRole.Falloff }
            + Monoid.combine(Seq(near, far).Map(bound => (Widget)Handles.Of(new PartMotion.Translate(bound, plane, Axes.X))));
    }

    // --- [ANGLES]

    public static Widget Polar(Bound<double> angle, Bound<double> radius, Plane plane) {
        double most = (Handles.Ranged(radius).Map(static range => range.Max) | radius.Value).Filter(static reach => reach > RhinoMath.ZeroTolerance).IfNone(1d);
        return Ticks(new Primitive.Ruler(Track.Around(new Circle(plane, most)), Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees)))
            + new WidgetPart(new Primitive.Sector(plane, 0d, radius, 0d, angle)) { Role = WidgetRole.Sweep }
            + Handles.Reach(radius, angle, plane).Gripped(grip => grip with { Readout = Some(Readout.Of($"{radius}<{angle}")) });
    }

    public static Widget Sun(Bound<double> azimuth, Bound<double> altitude, Plane ground, double radius) {
        Circle ring = new(ground, radius);
        Track arc = Track.Along(new Arc(new Plane(ground.Origin, ground.XAxis, ground.ZAxis), radius, double.Pi / 2d));
        PartMotion facing = new PartMotion.Rotate(azimuth, ground);
        Handle sun = Handles.Along(altitude, arc).Gripped(grip => grip with { Motions = facing.Cons(grip.Motions) });
        return Ticks(new Primitive.Ruler(Track.Around(ring), Graduation.Compass(DimensionStyle.AngleDisplayFormat.DecimalDegrees)))
            + Handles.Around(azimuth, ring)
            + (Ticks(new Primitive.Ruler(arc, Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees))) with { Motions = [facing], Group = Some(sun.Grip) })
            + sun
            + new WidgetPart(new Primitive.Path(ground.Origin, ScalarPoint.Of(sun.Grip)) { End = DimensionStyle.ArrowType.SolidTriangle }) { Role = WidgetRole.Guide };
    }

    public static Widget SunPath(Bound<SunWindow> window, SunSite site, Sphere dome, Option<NodaTime.Duration> sampling = default) {
        return window.Value.Map(held => Tracked(held) + new WidgetPart(new Primitive.Path(dome.Center)) { Role = WidgetRole.Guide }).IfNone(Widget.Empty);

        Widget Tracked(SunWindow held) {
            bool daily = held.Step.HasTimeComponent;
            double spacing = sampling.IfNone(NodaTime.Duration.FromMinutes(15)).TotalSeconds;
            LocalDate first = daily ? held.Start.Date : new LocalDate(held.Start.Year, 1, 1);
            double end = daily ? (double)(NodaConstants.TicksPerDay - 1) / NodaConstants.TicksPerSecond
                : Period.Between(first, new LocalDate(held.End.Year, 12, 31), PeriodUnits.Days).Days;
            double stride = daily ? double.Max(spacing, NodaConstants.SecondsPerMinute) : held.End.Year - held.Start.Year + 1;
            Scale scale = (daily ? new Scale(new Notation.Time(NodaTime.Duration.FromSeconds(1))) : Scale.Count).Within(0d, end);
            Seq<double> stations = daily && (spacing <= 0d || stride >= end) ? []
                : toSeq(Enumerable.Range(0, (int)double.Ceiling(end / stride))).Map(index => index * stride).Add(end);
            return Track.Through(stations.Map(at => (at, dome.Center + dome.Radius * site.Direction(site.InstantOf(Placed(at))))))
                .Map(track => Windowed(track,
                    Endpoint(nameof(SunWindow.Start), static day => day.Start, static (day, value) => SunWindow.Validated(value, day.End, day.Step)),
                    Endpoint(nameof(SunWindow.End), static day => day.End, static (day, value) => SunWindow.Validated(day.Start, value, day.Step)),
                    s_lined, _ => daily ? Graduation.Time : [], labeled: false)).IfNone(Widget.Empty);

            LocalDateTime Placed(double at) => daily
                ? first.At(LocalTime.FromTicksSinceMidnight(long.Clamp((long)double.Round(at * NodaConstants.TicksPerSecond, MidpointRounding.ToEven), 0L, NodaConstants.TicksPerDay - 1)))
                : first.PlusDays((int)double.Round(at, MidpointRounding.ToEven)).At(held.Start.TimeOfDay);

            Bound<double> Endpoint(string name, Func<SunWindow, LocalDateTime> read, Func<SunWindow, LocalDateTime, Fin<SunWindow>> change)
                => window.Part(new Key.Named(name), day => daily
                    ? (double)read(day).TimeOfDay.TickOfDay / NodaConstants.TicksPerSecond
                    : Period.Between(first, read(day).Date, PeriodUnits.Days).Days, (day, at) => change(day, Placed(at))) with {
                    Domain = new Domain<double>.Measured(scale),
                };
        }
    }

    // --- [EXTENTS]

    public static Widget Bounds(Bound<Rhino.Geometry.Interval> x, Bound<Rhino.Geometry.Interval> y, Plane plane) {
        ((Bound<double> left, Bound<double> right), (Bound<double> bottom, Bound<double> top)) = (Ends(x), Ends(y));
        Seq<(Bound<double> X, Bound<double> Y)> corners = [(left, bottom), (right, bottom), (right, top), (left, top)];
        Seq<ScalarPoint> border = corners.Map(corner => ScalarPoint.On(plane, corner.X, corner.Y)).Strict();
        return new WidgetPart(new Primitive.Path(border) { Closed = true }) { Role = WidgetRole.Line }
            + Ticks(new Primitive.Ruler(new Track(new Primitive.Path(border[0], border[1]), left, right), Ladder(left)))
            + Ticks(new Primitive.Ruler(new Track(new Primitive.Path(border[0], border[^1]), bottom, top), Ladder(bottom)) { Side = RulerSide.Right })
            + Monoid.combine(corners.Map(corner => Cornered(corner.X, corner.Y, plane)));
    }

    private static (Bound<double> Low, Bound<double> High) Ends(Bound<Rhino.Geometry.Interval> bound) {
        (Bound<double> low, Bound<double> high) = (Lens(bound, 0), Lens(bound, 1));
        return (low.Below(high), high.Above(low));
    }

    private static Bound<double> Lens(Bound<Rhino.Geometry.Interval> bound, int index)
        => bound.Part(new Key.Ordinal((uint)index), held => held[index], (held, value) => index is 0
            ? new Rhino.Geometry.Interval(value, held.T1) : new Rhino.Geometry.Interval(held.T0, value));

    private static Widget Cornered(Bound<double> x, Bound<double> y, Plane plane)
        => Handles.Of(new Drag(new PartMotion.Translate(x, plane, Axes.X), new PartMotion.Translate(y, plane, Axes.Y)))
            .Gripped(grip => grip with { Readout = Some(Readout.Of($"{x} × {y}")), Style = s_square });

    public static Widget Section(Bound<double> depth, Plane plane, Rhino.Geometry.Interval extent, double half) {
        Bound<double> held = depth.Within(extent.Min, extent.Max);
        PartMotion push = new PartMotion.Translate(held, plane, Axes.Z);
        return new WidgetPart(new Primitive.Path(ScalarPoint.On(plane, -half, -half), ScalarPoint.On(plane, half, -half),
            ScalarPoint.On(plane, half, half), ScalarPoint.On(plane, -half, half)) { Closed = true }) {
            Role = WidgetRole.Sweep, Motions = [push],
        }
            + new WidgetPart(new Primitive.Ruler(new Track(new Primitive.Path(plane.PointAt(half, half, extent.T0),
                plane.PointAt(half, half, extent.T1)), extent.T0, extent.T1), Ladder(held)) {
                Drawn = Some<(Scalar, Scalar)>((extent.T0, held.Number())),
            }) { Role = WidgetRole.Tick }
            + Handles.Of(push).Arrowed(plane);
    }

    // --- [POINTS]

    public static Widget Dimension(Bound<double> value, Point3d from, Vector3d along, Plane plane, DimensionStyle style) {
        double scale = style.DimensionScale;
        double gap = scale * style.TextGap;
        double offset = scale * style.ExtensionLineOffset;
        double extension = scale * style.ExtensionLineExtension;
        double tick = scale * style.ArrowLength;
        Vector3d across = Vector3d.CrossProduct(plane.ZAxis, along);
        Vector3d transverse = across.IsTiny() ? plane.XAxis : across;
        Plane axes = new(from, along, transverse * (transverse * (plane.Origin - from) < 0d ? -1d : 1d));
        double level = double.Max((plane.Origin - from) * axes.YAxis, offset + scale * style.TextHeight + gap);
        Plane line = axes with { Origin = axes.PointAt(0d, level) };
        Scalar distance = value.Number();
        Scalar low = distance.Min(0d) - tick;
        Scalar high = distance.Max(0d) + tick;
        ScalarPoint At(Scalar x) => ScalarPoint.On(line, x, 0d);
        Primitive.Path Witness(Scalar x) => new(ScalarPoint.On(axes, x, offset), ScalarPoint.On(axes, x, level + extension));
        Track track = new(new Primitive.Path(At(low), At(high)), low, high);
        WidgetPart grip = Handles.Of(new PartMotion.Translate(value, line, Axes.X)).Grip;
        ReadoutFormat format = value.Rows.ToOption().Bind(static rows => rows.Head).Map(static row => row.Format).IfNone(new ReadoutFormat.Measured(Scale.Length.Notation));
        Readout field = new(new ReadoutRun.Field(value, format));
        ScalarPoint at = ScalarPoint.On(line, distance * 0.5d, gap + scale * style.TextHeight * 0.5d);
        Scalar height = scale * style.TextHeight / new Scalar.PointAt(grip);
        return new Widget(
            new WidgetPart(Witness(0d), Witness(distance),
                new Primitive.Path(At(0d), At(distance)) { Start = DimensionStyle.ArrowType.Tick, End = DimensionStyle.ArrowType.Tick }) {
                Role = WidgetRole.Line, Group = grip, Style = new WidgetStyle { Extent = Some(tick / new Scalar.PointAt(grip)) },
            },
            new WidgetPart(new Primitive.Ruler(track, Ladder(value)) { Ends = false, Labeled = false }) { Role = WidgetRole.Tick, Group = grip },
            new WidgetPart(new Primitive.Label(field, at) { Along = line.XAxis }) {
                Role = WidgetRole.Label, Group = grip, Step = value, Style = new WidgetStyle { FontSize = height },
            },
            grip);
    }

    public static Widget Tape(Bound<Point3d> from, Bound<Point3d> to, Seq<Graduation> graduations) {
        Scalar length = ((ScalarPoint)from).Distance(to);
        return new WidgetPart(new Primitive.Ruler(new Track(new Primitive.Path(from, to), 0d, length), graduations)) {
            Role = WidgetRole.Tick, Readout = Some(Readout.Of($"{length}")),
        } + Monoid.combine(Seq(from, to).Map(static at => (Widget)Handles.Point(at)));
    }

    public static Widget Graph(Seq<Bound<Point3d>> nodes, Seq<(Bound<Point3d> From, Bound<Point3d> To)> joins)
        => new Widget(joins.Map(static edge => new WidgetPart(new Primitive.Path(edge.From, edge.To)) { Role = WidgetRole.Line }))
            + Monoid.combine(nodes.Map(static node => (Widget)Handles.Point(node)));

    public static Widget Array(Bound<int> count, Bound<double> spacing, Guid source, Plane plane) {
        PartMotion step = new PartMotion.Translate(spacing, plane, Axes.X);
        return Handles.Of(step).Gripped(grip => grip with { Readout = Some(Readout.Of($"{count} × {spacing}")), Step = Some<Bound>(count) })
            + new WidgetPart(new Primitive.Object(source)) {
                Role = WidgetRole.Preview,
                Repeat = Some<(Scalar Count, ScalarPoint Offset, Scalar Rotation)>((count - 1d, ScalarPoint.Origin.Offset(plane, spacing, 0d), 0d)),
                Motions = [step],
            };
    }

    // --- [CHOICES]

    public static Widget Stops(Bound choice, Curve curve) {
        return Labels(choice) is { Count: > 1 } labels ? Stopped(new Track(curve, 0d, labels.Count - 1d), labels) : Widget.Empty;

        Widget Stopped(Track track, Seq<string> names)
            => Ticks(new Primitive.Ruler(track, [new Graduation(1d, new ReadoutFormat.Named(names))])) + Handles.Along(choice, track);
    }

    public static Widget Radial(Bound choice, ScalarPoint at, Scalar radius, Option<Scalar> shown = default) {
        Seq<string> labels = Labels(choice);
        return new(labels.Map((label, index) => new WidgetPart(
            new Primitive.Sector(Plane.WorldXY, radius * 0.37d, radius, double.Tau * (index - 0.5d) / labels.Count, double.Tau * (index + 0.5d) / labels.Count),
            new Primitive.Label(label, ScalarPoint.Polar(Plane.WorldXY, (radius * 0.37d + radius) * 0.5d, double.Tau * index / labels.Count))) {
            Role = WidgetRole.Sweep, Style = s_dot, Frame = new PartFrame.Facing(at), Input = new PartInput.Choose(choice, index), Shown = shown,
        }));
    }

    // --- [TIME]

    public static Widget Timeline(Bound<double> playhead, Seq<(Bound<double> Key, Bound<bool> Chosen)> keys, Curve path, double duration) {
        return duration is > 0d and < double.PositiveInfinity ? Played(new Track(path, 0d, duration)) : Widget.Empty;

        Widget Played(Track track) {
            Bound<double> played = Bounded(playhead, duration);
            Seq<(Bound<double> Key, Bound<bool> Chosen)> held = keys.Map(row => (Bounded(row.Key, duration), row.Chosen)).Strict();
            Seq<(Scalar When, Bound Of)> joins = held.Map(static row => (When: (Scalar)row.Chosen, Of: (Bound)row.Key)).Strict();
            Seq<Handle> marks = held.Map(row => Handles.Of(new Drag(new PartMotion.Along(Marked(row.Key, held), track)) { Joins = joins })
                .Gripped(static grip => grip with { Style = s_diamond })).Strict();
            return (Ticks(new Primitive.Ruler(track, Graduation.Time)) with {
                Input = new PartInput.Enclose(marks.Zip(held, static (mark, row) => (ScalarPoint.Of(mark.Grip), row.Chosen)).Strict()),
            }) + Span(track, 0d, played, s_span)
                + Handles.Of(new PartMotion.Along(played, track)).Gripped(static grip => grip with { Role = WidgetRole.Axis })
                + Monoid.combine(marks.Map(static mark => (Widget)mark));
        }
    }

    private static Bound<double> Bounded(Bound<double> field, double duration) {
        Scale scale = field.Domain is Domain<double>.Measured { Scale: var held } ? held : Scale.Free;
        Limit first = scale.Low.At >= 0d ? scale.Low : 0d;
        Limit last = scale.High.At <= duration ? scale.High : duration;
        return first.At <= last.At ? field with { Domain = new Domain<double>.Measured(scale.Within(first, last)) }
            : field with { Settable = false };
    }

    private static Bound<double> Marked(Bound<double> key, Seq<(Bound<double> Key, Bound<bool> Chosen)> keys) {
        Scale scale = key.Domain is Domain<double>.Measured { Scale: var authored } ? authored : Scale.Free;
        return key with {
            Domain = new Domain<double>.Measured(scale with {
                Detents = toSeq((scale.Detents + keys.Filter(held => held.Key.Key != key.Key && !held.Chosen.Value.Exists(static chosen => chosen))
                    .Choose(static held => held.Key.Value.Map(at => new Detent(at, held.Key.Name)))).DistinctBy(static mark => mark.At)).Strict(),
            }),
        };
    }

    // --- [PARTS]

    private static Widget Windowed(Track track, Bound<double> low, Bound<double> high, WidgetStyle style,
        Func<Bound<double>, Seq<Graduation>> divisions, bool labeled = true) {
        (Bound<double> from, Bound<double> to) = (low.Below(high), high.Above(low));
        Seq<Graduation> graduations = divisions(from);
        return Ticks(new Primitive.Ruler(track, graduations) { Labeled = labeled }) + Span(track, from, to, style)
            + Monoid.combine(Seq(from, to).Map(bound => (Widget)(Handles.Along(bound, track) with { Graduations = graduations })));
    }

    private static WidgetPart Ticks(Primitive.Ruler ruler) => new(ruler) { Role = WidgetRole.Tick };

    private static WidgetPart Span(Track track, Scalar from, Scalar to, WidgetStyle style)
        => new(new Primitive.Ruler(track, []) { Drawn = Some((From: from, To: to)), Labeled = false }) { Role = WidgetRole.Line, Style = style };

    private static Seq<Graduation> Ladder(Bound value) => value.Rows.ToOption().Bind(static rows => rows.Head).Map(static row => GraduatedTrack.Graded(row, [])).IfNone(Seq<Graduation>());

    private static Seq<string> Labels(Bound choice)
        => choice.Rows.ToOption().Bind(static rows => rows.Head)
            .Bind(static row => row.Format is ReadoutFormat.Named { Labels: var labels } ? Some(labels) : None)
            .IfNone(Seq<string>());
}
