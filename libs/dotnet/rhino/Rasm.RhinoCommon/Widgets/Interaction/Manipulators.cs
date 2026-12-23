using NodaTime;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets.Interaction;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Manipulators {
    private static readonly WidgetStyle s_dot = new() { Point = PointStyle.RoundControlPoint };
    private static readonly WidgetStyle s_square = new() { Point = PointStyle.ControlPoint };
    private static readonly WidgetStyle s_diamond = new() { Point = PointStyle.DiamondControlPoint };
    private static readonly WidgetStyle s_span = new() { Width = Some<Scalar>(2d) };
    private static readonly WidgetStyle s_lined = new() { Fade = new Rhino.Geometry.Interval(0.02d, 0.10d) };

    internal abstract Widget Drawn();

    public static implicit operator Widget(Manipulators value) => value.Drawn();

    public static Widget operator +(Manipulators value, Widget other) => value.Drawn() + other;

    // --- [RANGES]

    public sealed record Range(Bound<double> Low, Bound<double> High, Rail Rail) : Manipulators {
        public Seq<Graduation> Graduations { get; init; }

        internal override Widget Drawn() => Windowed(Rail, Low, High, s_span, bound => Graduations.IsEmpty ? Ladder(bound) : Graduations);
    }

    public sealed record Falloff(Bound<double> Inner, Bound<double> Outer, Plane Plane) : Manipulators {
        internal override Widget Drawn() {
            (Bound<double> near, Bound<double> far) = (Inner.Below(Outer), Outer.Above(Inner));
            return new WidgetPart(new Primitive.Sector(Plane, 0d, far, 0d, double.Tau) {
                Fill = new Gradient(Plane.Origin, ScalarPoint.Polar(Plane, far, 0d), GradientType.Radial, [
                    new GradientStop(near / far.Number().Max(RhinoMath.ZeroTolerance), WidgetStyleSheet.Falloff),
                    new GradientStop(1d, WidgetStyleSheet.Falloff.With(new ColorModifier.Adjust(ColorChannel.Alpha, 0d))),
                ]),
            }) { Role = WidgetRole.Falloff }
                + Monoid.combine(Seq(near, far).Map(bound => (Widget)Handles.Of(new Motion.Translate(bound, Plane, Axes.X))));
        }
    }

    // --- [ANGLES]

    public sealed record Polar(Bound<double> Angle, Bound<double> Radius, Plane Plane) : Manipulators {
        internal override Widget Drawn() {
            double most = (Handles.Ranged(Radius).Map(static range => range.Max) | Radius.Value).Filter(static radius => radius > RhinoMath.ZeroTolerance).IfNone(1d);
            return Ticks(new Primitive.Ruler(Rail.Around(new Circle(Plane, most)), Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees)))
                + new WidgetPart(new Primitive.Sector(Plane, 0d, Radius, 0d, Angle)) { Role = WidgetRole.Sweep }
                + Handles.Reach(Radius, Angle, Plane).Gripped(grip => grip with { Readout = Some(Readout.Of($"{Radius}<{Angle}")) });
        }
    }

    public sealed record Sun(Bound<double> Azimuth, Bound<double> Altitude, Plane Ground, double Radius) : Manipulators {
        internal override Widget Drawn() {
            Circle ring = new(Ground, Radius);
            Rail arc = Rail.Along(new Arc(new Plane(Ground.Origin, Ground.XAxis, Ground.ZAxis), Radius, double.Pi / 2d));
            Motion facing = new Motion.Rotate(Azimuth, Ground);
            Handle sun = Handles.Along(Altitude, arc).Gripped(grip => grip with { Motions = facing.Cons(grip.Motions) });
            return Ticks(new Primitive.Ruler(Rail.Around(ring), Graduation.Compass(DimensionStyle.AngleDisplayFormat.DecimalDegrees)))
                + Handles.Around(Azimuth, ring)
                + (Ticks(new Primitive.Ruler(arc, Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees))) with { Motions = [facing], Group = Some(sun.Grip) })
                + sun
                + new WidgetPart(new Primitive.Path(Ground.Origin, ScalarPoint.Of(sun.Grip)) { End = DimensionStyle.ArrowType.SolidTriangle }) { Role = WidgetRole.Guide };
        }
    }

    public sealed record SunPath(Bound<SunWindow> Window, SunSite Site, Sphere Dome) : Manipulators {
        public NodaTime.Duration Sampling { get; init; } = NodaTime.Duration.FromMinutes(15);

        internal override Widget Drawn()
            => Window.Value.Map(held => Tracked(held) + new WidgetPart(new Primitive.Path(Dome.Center)) { Role = WidgetRole.Guide }).IfNone(Widget.Empty);

        private Widget Tracked(SunWindow held) {
            bool daily = held.Step.HasTimeComponent;
            LocalDate first = daily ? held.Start.Date : new LocalDate(held.Start.Year, 1, 1);
            double end = daily ? (double)(NodaConstants.TicksPerDay - 1) / NodaConstants.TicksPerSecond
                : Period.Between(first, new LocalDate(held.End.Year, 12, 31), PeriodUnits.Days).Days;
            double stride = daily ? double.Max(Sampling.TotalSeconds, NodaConstants.SecondsPerMinute) : held.End.Year - held.Start.Year + 1;
            Scale scale = (daily ? new Scale(new Notation.Time(NodaTime.Duration.FromSeconds(1))) : Scale.Count).Within(0d, end);
            Seq<double> stations = daily && (Sampling.TotalSeconds <= 0d || stride >= end) ? []
                : toSeq(Enumerable.Range(0, (int)double.Ceiling(end / stride))).Map(index => index * stride).Add(end);
            return Rail.Through(stations.Map(at => (at, Dome.Center + Dome.Radius * Site.Direction(Site.InstantOf(Placed(at))))))
                .Map(rail => Windowed(rail,
                    Endpoint(nameof(SunWindow.Start), static window => window.Start, static (window, value) => SunWindow.Validated(value, window.End, window.Step)),
                    Endpoint(nameof(SunWindow.End), static window => window.End, static (window, value) => SunWindow.Validated(window.Start, value, window.Step)),
                    s_lined, _ => daily ? Graduation.Time : [], labeled: false)).IfNone(Widget.Empty);

            LocalDateTime Placed(double at) => daily
                ? first.At(LocalTime.FromTicksSinceMidnight(long.Clamp((long)double.Round(at * NodaConstants.TicksPerSecond, MidpointRounding.ToEven), 0L, NodaConstants.TicksPerDay - 1)))
                : first.PlusDays((int)double.Round(at, MidpointRounding.ToEven)).At(held.Start.TimeOfDay);

            Bound<double> Endpoint(string name, Func<SunWindow, LocalDateTime> read, Func<SunWindow, LocalDateTime, Fin<SunWindow>> change)
                => Window.Part(new Key.Named(name), window => daily
                    ? (double)read(window).TimeOfDay.TickOfDay / NodaConstants.TicksPerSecond
                    : Period.Between(first, read(window).Date, PeriodUnits.Days).Days, (window, at) => change(window, Placed(at))) with {
                    Domain = new Domain<double>.Measured(scale),
                };
        }
    }

    // --- [EXTENTS]

    public sealed record Bounds(Bound<Rhino.Geometry.Interval> X, Bound<Rhino.Geometry.Interval> Y, Plane Plane) : Manipulators {
        internal override Widget Drawn() {
            ((Bound<double> left, Bound<double> right), (Bound<double> bottom, Bound<double> top)) = (Ends(X), Ends(Y));
            Seq<(Bound<double> X, Bound<double> Y)> corners = [(left, bottom), (right, bottom), (right, top), (left, top)];
            Seq<ScalarPoint> border = corners.Map(corner => ScalarPoint.On(Plane, corner.X, corner.Y)).Strict();
            return new WidgetPart(new Primitive.Path(border) { Closed = true }) { Role = WidgetRole.Line }
                + Ticks(new Primitive.Ruler(new Rail(new Primitive.Path(border[0], border[1]), left, right), Ladder(left)))
                + Ticks(new Primitive.Ruler(new Rail(new Primitive.Path(border[0], border[^1]), bottom, top), Ladder(bottom)) { Side = RulerSide.Right })
                + Monoid.combine(corners.Map(corner => Cornered(corner.X, corner.Y, Plane)));
        }
    }

    private static (Bound<double> Low, Bound<double> High) Ends(Bound<Rhino.Geometry.Interval> bound) {
        (Bound<double> low, Bound<double> high) = (Lens(bound, 0), Lens(bound, 1));
        return (low.Below(high), high.Above(low));
    }

    private static Bound<double> Lens(Bound<Rhino.Geometry.Interval> bound, int index)
        => bound.Part(new Key.Ordinal((uint)index), held => held[index], (held, value) => index is 0
            ? new Rhino.Geometry.Interval(value, held.T1) : new Rhino.Geometry.Interval(held.T0, value));

    private static Widget Cornered(Bound<double> x, Bound<double> y, Plane plane)
        => Handles.Of(new Drag(new Motion.Translate(x, plane, Axes.X), new Motion.Translate(y, plane, Axes.Y)))
            .Gripped(grip => grip with { Readout = Some(Readout.Of($"{x} × {y}")), Style = s_square });

    public sealed record Section(Bound<double> Depth, Plane Plane, Rhino.Geometry.Interval Extent, double Half) : Manipulators {
        internal override Widget Drawn() {
            Bound<double> held = Depth.Within(Extent.Min, Extent.Max);
            Motion push = new Motion.Translate(held, Plane, Axes.Z);
            return new WidgetPart(new Primitive.Path(ScalarPoint.On(Plane, -Half, -Half), ScalarPoint.On(Plane, Half, -Half),
                ScalarPoint.On(Plane, Half, Half), ScalarPoint.On(Plane, -Half, Half)) { Closed = true }) {
                Role = WidgetRole.Sweep, Motions = [push],
            }
                + new WidgetPart(new Primitive.Ruler(new Rail(new Primitive.Path(Plane.PointAt(Half, Half, Extent.T0),
                    Plane.PointAt(Half, Half, Extent.T1)), Extent.T0, Extent.T1), Ladder(held)) {
                    Drawn = Some<(Scalar, Scalar)>((Extent.T0, held.Number())),
                }) { Role = WidgetRole.Tick }
                + Handles.Of(push).Arrowed(Plane);
        }
    }

    // --- [POINTS]

    public sealed record Dimension(Bound<double> Value, Point3d From, Vector3d Along, Plane Plane, DimensionStyle Style) : Manipulators {
        internal override Widget Drawn() {
            double scale = Style.DimensionScale;
            double gap = scale * Style.TextGap;
            double offset = scale * Style.ExtensionLineOffset;
            double extension = scale * Style.ExtensionLineExtension;
            double tick = scale * Style.ArrowLength;
            Vector3d across = Vector3d.CrossProduct(Plane.ZAxis, Along);
            Vector3d transverse = across.IsTiny() ? Plane.XAxis : across;
            Plane axes = new(From, Along, transverse * (transverse * (Plane.Origin - From) < 0d ? -1d : 1d));
            double level = double.Max((Plane.Origin - From) * axes.YAxis, offset + scale * Style.TextHeight + gap);
            Plane line = axes with { Origin = axes.PointAt(0d, level) };
            Scalar distance = Value.Number();
            Scalar low = distance.Min(0d) - tick;
            Scalar high = distance.Max(0d) + tick;
            ScalarPoint At(Scalar x) => ScalarPoint.On(line, x, 0d);
            Primitive.Path Witness(Scalar x) => new(ScalarPoint.On(axes, x, offset), ScalarPoint.On(axes, x, level + extension));
            Rail rail = new(new Primitive.Path(At(low), At(high)), low, high);
            WidgetPart grip = Handles.Of(new Motion.Translate(Value, line, Axes.X)).Grip;
            ReadoutFormat format = Value.Rows.ToOption().Bind(static rows => rows.Head).Map(static row => row.Format).IfNone(new ReadoutFormat.Measured(Scale.Length.Notation));
            Readout field = new(new ReadoutRun.Field(Value, format));
            ScalarPoint at = ScalarPoint.On(line, distance * 0.5d, gap + scale * Style.TextHeight * 0.5d);
            Scalar height = scale * Style.TextHeight / new Scalar.PointAt(grip);
            return new Widget(
                new WidgetPart(Witness(0d), Witness(distance),
                    new Primitive.Path(At(0d), At(distance)) { Start = DimensionStyle.ArrowType.Tick, End = DimensionStyle.ArrowType.Tick }) {
                    Role = WidgetRole.Line, Group = grip, Style = new WidgetStyle { Extent = Some(tick / new Scalar.PointAt(grip)) },
                },
                new WidgetPart(new Primitive.Ruler(rail, Ladder(Value)) { Ends = false, Labeled = false }) { Role = WidgetRole.Tick, Group = grip },
                new WidgetPart(new Primitive.Label(field, at) { Along = line.XAxis }) {
                    Role = WidgetRole.Label, Group = grip, Step = Value, Style = new WidgetStyle { FontSize = height },
                },
                grip);
        }
    }

    public sealed record Tape(Bound<Point3d> From, Bound<Point3d> To, Seq<Graduation> Graduations) : Manipulators {
        internal override Widget Drawn() {
            Scalar length = ((ScalarPoint)From).Distance(To);
            return new WidgetPart(new Primitive.Ruler(new Rail(new Primitive.Path(From, To), 0d, length),
                Graduations)) { Role = WidgetRole.Tick, Readout = Some(Readout.Of($"{length}")) }
                + Monoid.combine(Seq(From, To).Map(static at => (Widget)Handles.Point(at)));
        }
    }

    public sealed record Graph(Seq<Bound<Point3d>> Nodes, Seq<(Bound<Point3d> From, Bound<Point3d> To)> Joins) : Manipulators {
        internal override Widget Drawn()
            => new Widget(Joins.Map(static edge => new WidgetPart(new Primitive.Path(edge.From, edge.To)) { Role = WidgetRole.Line }))
                + Monoid.combine(Nodes.Map(static node => (Widget)Handles.Point(node)));
    }

    public sealed record Array(Bound<int> Count, Bound<double> Spacing, Guid Source, Plane Plane) : Manipulators {
        internal override Widget Drawn() {
            Motion step = new Motion.Translate(Spacing, Plane, Axes.X);
            return Handles.Of(step).Gripped(grip => grip with { Readout = Some(Readout.Of($"{Count} × {Spacing}")), Step = Some<Bound>(Count) })
                + new WidgetPart(new Primitive.Object(Source)) {
                    Role = WidgetRole.Preview,
                    Repeat = Some<(Scalar Count, ScalarPoint Offset, Scalar Rotation)>((Count - 1d, ScalarPoint.Origin.Offset(Plane, Spacing, 0d), 0d)),
                    Motions = [step],
                };
        }
    }

    // --- [CHOICES]

    public sealed record Stops(Bound Choice, Curve Curve) : Manipulators {
        internal override Widget Drawn() => Labels(Choice) is { Count: > 1 } labels ? Stopped(labels) : Widget.Empty;

        private Widget Stopped(Seq<string> labels) {
            Rail rail = new(Curve, 0d, labels.Count - 1d);
            return Ticks(new Primitive.Ruler(rail, [new Graduation(1d, new ReadoutFormat.Named(labels))])) + Handles.Along(Choice, rail);
        }
    }

    public sealed record Radial(Bound Choice, ScalarPoint At, Scalar Radius, Option<Scalar> Shown = default) : Manipulators {
        internal override Widget Drawn() {
            Seq<string> labels = Labels(Choice);
            return new(labels.Map((label, index) => new WidgetPart(
                new Primitive.Sector(Plane.WorldXY, Radius * 0.37d, Radius, double.Tau * (index - 0.5d) / labels.Count, double.Tau * (index + 0.5d) / labels.Count),
                new Primitive.Label(label, ScalarPoint.Polar(Plane.WorldXY, (Radius * 0.37d + Radius) * 0.5d, double.Tau * index / labels.Count))) {
                Role = WidgetRole.Sweep, Style = s_dot, Frame = new PartFrame.Facing(At), Input = new PartInput.Choose(Choice, index), Shown = Shown,
            }));
        }
    }

    // --- [TIME]

    public sealed record Timeline(Bound<double> Playhead, Seq<(Bound<double> Key, Bound<bool> Chosen)> Keys, Curve Path, double Duration) : Manipulators {
        internal override Widget Drawn() {
            return Duration is > 0d and < double.PositiveInfinity ? Track(new Rail(Path, 0d, Duration)) : Widget.Empty;

            Widget Track(Rail rail) {
                Bound<double> playhead = Bounded(Playhead, Duration);
                Seq<(Bound<double> Key, Bound<bool> Chosen)> keys = Keys.Map(held => (Bounded(held.Key, Duration), held.Chosen)).Strict();
                Seq<(Scalar When, Bound Of)> joins = keys.Map(static held => (When: (Scalar)held.Chosen, Of: (Bound)held.Key)).Strict();
                Seq<Handle> marks = keys.Map(key => Handles.Of(new Drag(new Motion.Along(Marked(key.Key, keys), rail)) { Joins = joins })
                    .Gripped(static grip => grip with { Style = s_diamond })).Strict();
                return (Ticks(new Primitive.Ruler(rail, Graduation.Time)) with {
                    Input = new PartInput.Enclose(marks.Zip(keys, static (mark, key) => (ScalarPoint.Of(mark.Grip), key.Chosen)).Strict()),
                }) + Span(rail, 0d, playhead, s_span)
                    + Handles.Of(new Motion.Along(playhead, rail)).Gripped(static grip => grip with { Role = WidgetRole.Axis })
                    + Monoid.combine(marks.Map(static mark => (Widget)mark));
            }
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
                Landmarks = toSeq((scale.Landmarks + keys.Filter(held => held.Key.Key != key.Key && !held.Chosen.Value.Exists(static chosen => chosen))
                    .Choose(static held => held.Key.Value.Map(at => new Landmark(at, held.Key.Name)))).DistinctBy(static mark => mark.At)).Strict(),
            }),
        };
    }

    // --- [PARTS]

    private static Widget Windowed(Rail rail, Bound<double> low, Bound<double> high, WidgetStyle style,
        Func<Bound<double>, Seq<Graduation>> divisions, bool labeled = true) {
        (Bound<double> from, Bound<double> to) = (low.Below(high), high.Above(low));
        Seq<Graduation> graduations = divisions(from);
        return Ticks(new Primitive.Ruler(rail, graduations) { Labeled = labeled }) + Span(rail, from, to, style)
            + Monoid.combine(Seq(from, to).Map(bound => (Widget)(Handles.Along(bound, rail) with { Graduations = graduations })));
    }

    private static WidgetPart Ticks(Primitive.Ruler ruler) => new(ruler) { Role = WidgetRole.Tick };

    private static WidgetPart Span(Rail rail, Scalar from, Scalar to, WidgetStyle style)
        => new(new Primitive.Ruler(rail, []) { Drawn = Some((From: from, To: to)), Labeled = false }) { Role = WidgetRole.Line, Style = style };

    private static Seq<Graduation> Ladder(Bound value) => value.Rows.ToOption().Bind(static rows => rows.Head).Map(static row => GraduatedRail.Graded(row, [])).IfNone(Seq<Graduation>());

    private static Seq<string> Labels(Bound choice)
        => choice.Rows.ToOption().Bind(static rows => rows.Head)
            .Bind(static row => row.Format is ReadoutFormat.Named { Labels: var labels } ? Some(labels) : None)
            .IfNone(Seq<string>());
}
