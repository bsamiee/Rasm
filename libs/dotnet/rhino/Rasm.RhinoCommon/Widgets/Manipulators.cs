using NodaTime;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Settings;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Manipulators {
    internal abstract Widget Drawn();

    public static implicit operator Widget(Manipulators value) => value.Drawn();

    public static Widget operator +(Manipulators value, Widget other) => value.Drawn() + other;

    private static readonly WidgetStyle s_dot = new() { Point = PointStyle.RoundControlPoint };
    private static readonly WidgetStyle s_square = new() { Point = PointStyle.ControlPoint };
    private static readonly WidgetStyle s_diamond = new() { Point = PointStyle.DiamondControlPoint };
    private static readonly WidgetStyle s_span = new() { Width = Some<Scalar>(2d) };
    private static readonly WidgetStyle s_lined = new() { Fade = new Rhino.Geometry.Interval(0.02d, 0.10d) };

    // --- [RANGES]

    public sealed record Range(Bound<double> Low, Bound<double> High, Rail Rail) : Manipulators {
        internal override Widget Drawn() {
            (Bound<double> start, Bound<double> end) = (Low.Below(High), High.Above(Low));
            return Ruled(Rail, start)
                + new WidgetPart(new Primitive.Ruler(Rail, []) { Drawn = Some((start.Number(), end.Number())), Labeled = false }) { Role = WidgetRole.Line, Style = s_span }
                + Handles.Of(new Motion.Along(start, Rail))
                + Handles.Of(new Motion.Along(end, Rail));
        }
    }

    public sealed record Stops(Bound Choice, Curve Curve) : Manipulators {
        internal override Widget Drawn()
            => Labels(Choice) switch {
                { Count: > 1 and var count } labels => Stopped(Choice, labels, new Rail(Curve, 0d, count - 1d)),
                _ => Widget.Empty,
            };
    }

    private static Widget Stopped(Bound choice, Seq<string> labels, Rail rail)
        => new WidgetPart(new Primitive.Ruler(rail, [new Graduation(1d, new ReadoutFormat.Named(labels))])) { Role = WidgetRole.Tick } + Handles.Of(new Motion.Along(choice, rail));

    public sealed record Falloff(Bound<double> Inner, Bound<double> Outer, Plane Plane) : Manipulators {
        internal override Widget Drawn() {
            (Bound<double> near, Bound<double> far) = (Inner.Below(Outer), Outer.Above(Inner));
            return new WidgetPart(new Primitive.Sector(Plane, 0d, far, 0d, double.Tau) {
                Fill = new Gradient(Plane.Origin, ScalarPoint.Polar(Plane, far, 0d), GradientType.Radial, [
                    new GradientStop(near / far.Number().Max(RhinoMath.ZeroTolerance), WidgetStyleSheet.Falloff),
                    new GradientStop(1d, WidgetStyleSheet.Falloff.With(new ColorModifier.Adjust(ColorChannel.Alpha, 0d))),
                ]),
            }) { Role = WidgetRole.Falloff }
                + Handles.Of(new Motion.Translate(near, Plane, Axes.X))
                + Handles.Of(new Motion.Translate(far, Plane, Axes.X));
        }
    }

    // --- [ANGLES]

    public sealed record Polar(Bound<double> Angle, Bound<double> Radius, Plane Plane) : Manipulators {
        internal override Widget Drawn() {
            double most = Handles.Ranged(Radius).Map(static range => range.T1).IfNone(1d);
            return new WidgetPart(new Primitive.Ruler(Rail.Around(new Circle(Plane, most)),
                Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees))) { Role = WidgetRole.Tick }
                + new WidgetPart(new Primitive.Sector(Plane, 0d, Radius, 0d, Angle)) { Role = WidgetRole.Sweep }
                + Handles.Reach(Radius, Angle, Plane).Gripped(grip => grip with { Readout = Some(Readout.Of($"{Radius}<{Angle}")) });
        }
    }

    public sealed record Sun(Bound<double> Azimuth, Bound<double> Altitude, Plane Ground, double Radius) : Manipulators {
        internal override Widget Drawn() {
            Circle ring = new(Ground, Radius);
            Rail arc = Rail.Along(new Arc(new Plane(Ground.Origin, Ground.XAxis, Ground.ZAxis), Radius, double.Pi / 2d));
            Motion facing = new Motion.Rotate(Azimuth, Ground);
            Handle sun = Handles.Of(new Motion.Along(Altitude, arc)).Gripped(grip => grip with { Motions = [facing, .. grip.Motions] });
            return new WidgetPart(new Primitive.Ruler(Rail.Around(ring), Graduation.Compass(DimensionStyle.AngleDisplayFormat.DecimalDegrees))) { Role = WidgetRole.Tick }
                + Handles.Around(Azimuth, ring)
                + new WidgetPart(new Primitive.Ruler(arc, Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees))) {
                    Role = WidgetRole.Tick, Motions = [facing], Group = Some(sun.Grip),
                }
                + sun
                + new WidgetPart(new Primitive.Path(Ground.Origin, ScalarPoint.Of(sun.Grip)) { End = DimensionStyle.ArrowType.SolidTriangle }) { Role = WidgetRole.Guide };
        }
    }

    public sealed record SunPath(Bound<SunWindow> Window, SunSite Site, Sphere Dome) : Manipulators {
        public NodaTime.Duration Sampling { get; init; } = NodaTime.Duration.FromMinutes(15);

        internal override Widget Drawn()
            => Window.Value.Map(held => held.Step.HasTimeComponent
                ? Daily(Window, held, (Site, Dome.Center, Dome.Radius), Sampling)
                : Seasonal(Window, held, (Site, Dome.Center, Dome.Radius))).Map(path =>
                path + new WidgetPart(new Primitive.Path(Dome.Center)) { Role = WidgetRole.Guide }).IfNone(Widget.Empty);
    }

    private static Widget Daily(Bound<SunWindow> window, SunWindow held, (SunSite Site, Point3d Center, double Radius) sky, NodaTime.Duration sampling) {
        const double last = (double)(NodaConstants.TicksPerDay - 1) / NodaConstants.TicksPerSecond;
        LocalDate date = held.Start.Date;
        return SunTrack(window, new Scale(new Notation.Time(NodaTime.Duration.FromSeconds(1))).Within(0d, last),
            Interned.Of((Sky: sky, Date: date, Step: sampling.TotalSeconds), static key => key.Step is > 0d and < last
                ? Rail.Through(toSeq(Enumerable.Range(0, (int)(last / key.Step) + 1)).Map(index => index * key.Step).Filter(static seconds => seconds < last).Add(last)
                    .Map(seconds => (seconds, Sighted(key.Sky, Daytime(key.Date, seconds)))))
                : None),
            static local => (double)local.TimeOfDay.TickOfDay / NodaConstants.TicksPerSecond, seconds => Daytime(date, seconds), Graduation.Time);
    }

    private static Widget Seasonal(Bound<SunWindow> window, SunWindow held, (SunSite Site, Point3d Center, double Radius) sky) {
        LocalDate first = new(held.Start.Year, 1, 1);
        int days = Period.Between(first, new LocalDate(held.End.Year, 12, 31), PeriodUnits.Days).Days;
        LocalTime time = held.Start.TimeOfDay;
        return SunTrack(window, Scale.Count.Within(0d, days),
            Interned.Of((Sky: sky, First: first, Days: days, Time: time, Stride: held.End.Year - held.Start.Year + 1), static key => Rail.Through(
                toSeq(Enumerable.Range(0, (key.Days - 1) / key.Stride + 1)).Map(index => (double)index * key.Stride).Add(key.Days)
                    .Map(day => (day, Sighted(key.Sky, Dated(key.First, key.Time, day)))))),
            local => Period.Between(first, local.Date, PeriodUnits.Days).Days, day => Dated(first, time, day), []);
    }

    private static Point3d Sighted((SunSite Site, Point3d Center, double Radius) sky, LocalDateTime local) => sky.Center + sky.Radius * sky.Site.Direction(sky.Site.InstantOf(local));

    private static LocalDateTime Daytime(LocalDate date, double seconds)
        => date.At(LocalTime.FromTicksSinceMidnight(long.Clamp((long)double.Round(seconds * NodaConstants.TicksPerSecond, MidpointRounding.ToEven), 0L, NodaConstants.TicksPerDay - 1)));

    private static LocalDateTime Dated(LocalDate first, LocalTime time, double day) => first.PlusDays((int)double.Round(day, MidpointRounding.ToEven)).At(time);

    private static Widget SunTrack(Bound<SunWindow> window, Scale scale, Option<Rail> shaped,
        Func<LocalDateTime, double> read, Func<double, LocalDateTime> placed, Seq<Graduation> graduations)
        => shaped.Map(rail => {
            Bound<double> start = Clocked(window, new Key.Named(nameof(SunWindow.Start)),
                held => read(held.Start), (held, value) => SunWindow.Validated(placed(value), held.End, held.Step), scale);
            Bound<double> end = Clocked(window, new Key.Named(nameof(SunWindow.End)),
                held => read(held.End), (held, value) => SunWindow.Validated(held.Start, placed(value), held.Step), scale);
            Bound<double> from = start.Below(end);
            Bound<double> to = end.Above(start);
            return new WidgetPart(new Primitive.Ruler(rail, graduations) { Labeled = false }) { Role = WidgetRole.Tick }
                + new WidgetPart(new Primitive.Ruler(rail, []) { Drawn = Some((from.Number(), to.Number())), Labeled = false }) { Role = WidgetRole.Line, Style = s_lined }
                + Handles.Of(new Motion.Along(from, rail))
                + Handles.Of(new Motion.Along(to, rail));
        }).IfNone(Widget.Empty);

    private static Bound<double> Clocked(Bound<SunWindow> bound, Key key,
        Func<SunWindow, double> read, Func<SunWindow, double, Fin<SunWindow>> write, Scale scale)
        => bound.Part(key, read, write) with { Domain = new Domain<double>.Measured(scale) };

    // --- [EXTENTS]

    public sealed record Bounds(Bound<Rhino.Geometry.Interval> X, Bound<Rhino.Geometry.Interval> Y, Plane Plane) : Manipulators {
        internal override Widget Drawn() {
            ((Bound<double> left, Bound<double> right), (Bound<double> bottom, Bound<double> top)) = (Ends(X), Ends(Y));
            (ScalarPoint a, ScalarPoint b, ScalarPoint c, ScalarPoint d) = (
                ScalarPoint.On(Plane, left, bottom), ScalarPoint.On(Plane, right, bottom), ScalarPoint.On(Plane, right, top), ScalarPoint.On(Plane, left, top));
            return new WidgetPart(new Primitive.Path(a, b, c, d) { Closed = true }) { Role = WidgetRole.Line }
                + Ruled(new Rail(new Primitive.Path(a, b), left, right), left)
                + new WidgetPart(new Primitive.Ruler(new Rail(new Primitive.Path(a, d), bottom, top), Ladder(bottom)) { Side = RulerSide.Right }) { Role = WidgetRole.Tick }
                + Monoid.combine(Seq((X: left, Y: bottom), (X: right, Y: bottom), (X: right, Y: top), (X: left, Y: top)).Map(corner => Cornered(corner.X, corner.Y, Plane)));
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
            Plane axes = new(From, Along, across * (across * (Plane.Origin - From) < 0d ? -1d : 1d));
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
                + Handles.Point(From)
                + Handles.Point(To);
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
            Rail rail = new(Path, 0d, Duration);
            Seq<(Scalar When, Bound Of)> joins = Keys.Map(static held => (When: (Scalar)held.Chosen, Of: (Bound)held.Key)).Strict();
            Seq<Handle> marks = Keys.Map(key => Handles.Of(new Drag(new Motion.Along(Marked(key.Key, Keys), rail)) { Joins = joins })
                .Gripped(static grip => grip with { Style = s_diamond })).Strict();
            return new WidgetPart(new Primitive.Ruler(rail, Graduation.Time)) {
                Role = WidgetRole.Tick, Input = new PartInput.Enclose(marks.Zip(Keys, static (mark, key) => (ScalarPoint.Of(mark.Grip), key.Chosen)).Strict()),
            }
                + new WidgetPart(new Primitive.Ruler(rail, []) {
                    Drawn = Some<(Scalar, Scalar)>((0d, Playhead.Number())),
                    Labeled = false,
                }) { Role = WidgetRole.Line, Style = s_span }
                + Handles.Of(new Motion.Along(Playhead, rail)).Gripped(static grip => grip with { Role = WidgetRole.Axis })
                + Monoid.combine(marks.Map(static mark => (Widget)mark));
        }
    }

    private static Bound<double> Marked(Bound<double> key, Seq<(Bound<double> Key, Bound<bool> Chosen)> keys)
        => key with {
            Domain = new Domain<double>.Measured((key.Domain is Domain<double>.Measured { Scale: var scale } ? scale : Scale.Free) with {
                Landmarks = keys.Filter(held => held.Key.Key != key.Key && !held.Chosen.Value.Exists(static chosen => chosen))
                    .Choose(static held => held.Key.Value.Map(at => new Landmark(at, held.Key.Name))).Strict(),
            }),
        };

    // --- [PARTS]

    private static Widget Ruled(Rail rail, Bound value) => new WidgetPart(new Primitive.Ruler(rail, Ladder(value))) { Role = WidgetRole.Tick };

    private static Seq<Graduation> Ladder(Bound value) => value.Rows.ToOption().Bind(static rows => rows.Head).Map(static row => Handles.Graded(row, [])).IfNone(Seq<Graduation>());

    private static Seq<string> Labels(Bound choice)
        => BoundComponents.For(choice).Map(codec => codec.Formats(choice)).ToOption().Bind(static formats => formats.Head)
            .Bind(static format => format is ReadoutFormat.Named { Labels: var labels } ? Some(labels) : None)
            .IfNone(Seq<string>());
}
