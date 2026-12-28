using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.RhinoCommon.Widgets.Gumballs;
using Rasm.Skia.Input;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI;
using Rhino.UI.Gumball;
using SuperLinq;

namespace Rasm.RhinoCommon.Widgets.Interactions;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record PropertyHandle<TState> where TState : notnull {
    public abstract Property<TState> Value { get; }
    public Func<TState, bool> Offered { get; init; } = static _ => true;
    public Func<TState, Widget> Explanation { get; init; } = static _ => Widget.Empty;
    public Func<TState, Widget> Alongside { get; init; } = static _ => Widget.Empty;
    public Func<TState, Detent, Widget> Matched { get; init; } = static (_, _) => Widget.Empty;
    public Func<TState, Readout> Follows { get; init; } = static _ => new Readout();

    internal abstract Widget In(WidgetState<TState> state);
}

public sealed record PropertyHandle<TState, T>(Property<TState, T> Member, Func<Bound<T>, WidgetState<TState>, Seq<Handle>> Placed)
    : PropertyHandle<TState> where TState : notnull where T : notnull {
    private static readonly WidgetStyle s_explained = new() { InactiveOpacity = 1d, InactiveWidth = 1d };

    public override Property<TState> Value => Member;

    private Func<TState, Widget> Samples { get; init; } = static _ => Widget.Empty;

    public PropertyHandle<TState, T> Ahead(int samples, Func<TState, Widget> show)
        => Sampled(samples, show, state => (Member.Across(state, samples),
            Member.Domain(state) is Domain<T>.Measured measured ? measured.Scale.High.Refusal : None));

    public PropertyHandle<TState, T> Ahead(Seq<T> samples, Func<TState, Widget> show)
        => Sampled(samples, show, state => {
            Seq<(T At, Option<Error> Refusal)> steps = samples.Map(Member.Domain(state).Nearest).Strict();
            return (steps.Choose(step => Member.Written(state, step.At).ToOption()), steps.Last.Bind(static step => step.Refusal));
        });

    private PropertyHandle<TState, T> Sampled(object identity, Func<TState, Widget> show, Func<TState, (Seq<TState> Values, Option<Error> Refusal)> sample)
        => this with {
            Samples = state => Widget.Deferred((Member, state, identity, show), IO.lift(() => {
                (Seq<TState> values, Option<Error> refusal) = sample(state);
                return Preview(values, show, refusal);
            }), requiredForPresentation: false),
        };

    private static Widget Preview(Seq<TState> samples, Func<TState, Widget> show, Option<Error> refusal) {
        Widget drawn = Monoid.combine(samples.Map(sample => show(sample).Passive())).MapParts(static part => part with {
            Role = WidgetRole.Preview,
            Readout = None,
            Style = part.Style with { Stroke = part.Style.Preview | part.Style.Stroke },
        });
        return drawn + (from reason in refusal
                        from part in drawn.Parts.Last
                        select (Widget)new WidgetPart(new Primitive.Label(reason.Message, ScalarPoint.Of(part))) {
                            Role = WidgetRole.Label, Viewport = part.Viewport, Shown = part.Shown, Output = part.Output, StyleScope = part.StyleScope,
                        }).IfNone(Widget.Empty);
    }

    internal override Widget In(WidgetState<TState> state) => Offered(state.Value) ? Drawn(state, state.Of(Member)) : Widget.Empty;

    private Widget Drawn(WidgetState<TState> state, Bound<T> value)
        => Monoid.combine(Placed(value, state).Map(handle => (handle with {
            Grip = handle.Grip with { Readout = handle.Grip.Readout.Map(shown => shown + state.Reached(Member)) },
            Follows = handle.Follows + Follows(state.Value),
        }).Shown(state.Document)))
            + (state.Holds(Member)
                ? (Samples(state.Value) + Explanation(state.Value)
                    + (from held in value.Value
                       from mark in value.Domain.DetentAt(held)
                       select Matched(state.Value, mark)).IfNone(Widget.Empty)
                    + Monoid.combine(state.Targets.Tail.Filter(Offered).Map(Alongside))).Styled(s_explained)
                : Widget.Empty);
}

public sealed record Handle(WidgetPart Grip) {
    public Seq<Graduation> Graduations { get; init; }
    public Func<Primitive.Ruler, Primitive.Ruler> Rule { get; init; } = static ruler => ruler;
    [Description("Axis the handle moves along, whose color it takes where no paint is stated")]
    public Option<Axes> Axis { get; init; }
    public Option<WidgetPaint> Paint { get; init; }
    [Description("Colors along the line the handle moves on, the first one on its grip where no paint is stated")]
    public Seq<GradientStop> Ramp { get; init; }
    public (ColorBinding Captured, ColorBinding Refused) Feedback { get; init; } = (WidgetStyleSheet.Captured, WidgetStyleSheet.Refused);
    public Readout Follows { get; init; } = new();
    public Seq<WidgetPart> Beside { get; init; }
    public Option<ScalarPoint> Middle { get; init; }

    internal Widget Attached { get; init; } = Widget.Empty;
    internal Option<Func<Scalar, ScalarPoint>> Baseline { get; private init; }

    public static implicit operator Widget(Handle handle) => handle.Shown();

    public static Widget operator +(Handle left, Widget right) => left.Shown() + right;

    // --- [SHAPE]

    public Handle Gripped(Func<WidgetPart, WidgetPart> change) => this with { Grip = change(Grip) };

    public Handle RuledAlong(Func<Scalar, ScalarPoint> line) => this with { Baseline = Some(line) };

    public Handle OnSecondary(StateEdit edit) => Gripped(grip => grip with { Secondary = Some(edit) });

    public Handle Gumball<T>(RhinoDoc doc, Bound<T> subject, Func<T, IO<GumballRequest>> request, Func<T, GumballMove, Fin<T>> changed) where T : notnull
        => subject.Settable && subject.Value.IsSome ? OnSecondary(StateEdit.Gumball(doc, subject, request, changed)) : this;

    public Handle While(Scalar shown) => this with {
        Grip = Grip.While(shown),
        Beside = Beside.Map(part => part.While(shown)).Strict(),
        Attached = Attached.HasContent ? Attached.While(shown) : Attached,
    };

    public Handle Adorned(WidgetPart part) => this with { Beside = Beside.Add(Adorn(part)) };

    public Handle Adorned(Widget widget) => this with { Attached = Attached + widget.MapParts(Adorn) };

    private WidgetPart Adorn(WidgetPart part)
        => (part with { Motions = Grip.Motions + part.Motions, Group = part.Group || Grip.Group || Some(Grip) }).While(Grip.Shown.IfNone(1d));

    public Handle Drawn(PartFrame frame, params Seq<Primitive> primitives)
        => this with { Grip = Grip with { Frame = frame, Primitives = primitives, Motions = [] } };

    public Handle Drawn(GeometryBase shape) {
        WidgetPart drawn = Grip with {
            Role = shape is Point ? Grip.Role : WidgetRole.Edge,
            Motions = Grip.Motions.Filter(static motion => motion is not PartMotion.Outward).Strict(),
            Frame = new PartFrame.Model(Plane.WorldXY),
        };
        return (from moved in drawn.Placed(ScalarScope.Still)
                from back in moved.TryGetInverse(out Transform inverse) ? Fin.Succ(inverse) : Fault.Of(RhinoReason.Declined, moved)
                let center = shape switch {
                    Point point => point.Location,
                    Curve { IsClosed: false } open => open.PointAtNormalizedLength(0.5d),
                    _ => shape.GetBoundingBox(accurate: false).Center,
                }
                let at = back * center
                from ink in shape is Point
                    ? new Primitive.Path(ScalarPoint.Origin)
                    : Moved(shape, Transform.Translation(Point3d.Origin - at) * back)
                        .Map<Primitive>(static held => new Primitive.Geometry(held)).ToFin(Fault.Of(RhinoReason.Declined, shape.ObjectType))
                select this with {
                    Grip = drawn with {
                        Frame = new PartFrame.Model(new Plane(at, Vector3d.XAxis, Vector3d.YAxis)),
                        Primitives = [ink],
                    },
                }).IfFail(this);
    }

    private static Option<GeometryBase> Moved(GeometryBase shape, Transform placed) {
        GeometryBase held = shape.Duplicate();
        return held.Transform(placed) ? Some(held) : fun(held.Dispose)().Return(Option<GeometryBase>.None);
    }

    public Handle Arrowed(Plane plane, double away = 0d, double length = 26d)
        => this with {
            Grip = Grip with {
                Primitives = [new Primitive.Path(new ScalarPoint(0d, 0d, away), new ScalarPoint(0d, 0d, away + length)) { End = DimensionStyle.ArrowType.SolidTriangle }],
                Role = WidgetRole.Axis,
                Style = Grip.Style with { Reveal = WidgetReveal.Always },
                Frame = new PartFrame.Sized(plane),
            },
            Middle = ScalarPoint.Of(Grip).Offset(plane, 0d, 0d, (away + length / 2d) * new Scalar.PointAt(Grip)),
        };

    // --- [TRACKS]

    internal Widget Shown(Option<RhinoDoc> document = default) {
        Widget handle = Grip.Input is PartInput.Hold hold ? Ruled(hold, document) : Grip;
        return (Beside.IsEmpty ? handle : handle + new Widget(Beside)) + Attached;
    }

    private Widget Ruled(PartInput.Hold hold, Option<RhinoDoc> document) {
        Drag drag = hold.Drag;
        Seq<PartMotion> parent = Grip.Motions.Filter(held => !drag.Motions.Exists(motion => ReferenceEquals(motion, held))).Strict();
        Option<Bound> field = hold.Held;
        bool Matches(Bound bound) => field.Exists(held => held.Key == bound.Key);
        Seq<(GraduatedTrack Track, Primitive.Ruler Ruler, WidgetPaint Feedback)> tracks = drag.Motions
            .Map((motion, index) => GraduatedTrack.Along(this, motion, parent + drag.Motions.Take(index))
                .Map(track => (track, Rule(Divided(track.Ticks, motion)), Marked(track))))
            .Choose(static track => track).Strict();
        Option<(GraduatedTrack Track, Primitive.Ruler Ruler, WidgetPaint Feedback)> primary = tracks.Filter(row => Matches(row.Track.Binding)).Last;
        Option<Primitive.Ruler> snapped = tracks.Map(static row => row.Ruler).Filter(ruler => ruler.SnapTo.Exists(Matches) && !ruler.Graduations.IsEmpty).Last;
        Readout next = Follows.Runs.IsEmpty ? Follows : "\n" + Follows;
        return new([
            Grip with {
                Input = hold with { Drag = drag with {
                    Ruler = primary.IsSome ? snapped : snapped | drag.Ruler.Filter(ruler => ruler.SnapTo.ForAll(Matches)),
                    Ruling = drag.Ruling.Map(rule => (snapped.Map(static ruler => ruler.Graduations)
                        .IfNone(() => primary.IsSome ? [] : rule.Steps), rule.Enabled)),
                } },
                Primitives = Grip.Primitives.Map(Colored).Strict(),
                Style = primary.Map(static row => new WidgetStyle {
                    States = HashMap((WidgetStyleState.Pressed, new WidgetStyle { Fill = row.Feedback, Stroke = row.Feedback })),
                }).IfNone(WidgetStyle.Empty)
                    .Combine(Axis.IsNone && Paint.IsNone && Ramp.IsEmpty ? WidgetStyle.Empty : new WidgetStyle { Stroke = Stroke, Reveal = WidgetReveal.Always })
                    .Combine(Grip.Style),
                Readout = Grip.Readout.Map(readout => primary.Map(row => row.Track.Reading(readout, next)).IfNone(readout + next)),
            },
            .. tracks.Bind(row => Guided(row.Track, row.Ruler, row.Feedback)),
        ]);

        Primitive.Ruler Divided(Primitive.Ruler ticks, PartMotion motion)
            => Graduations.IsEmpty && ticks.SnapTo.IsSome ? ticks with {
                Graduations = drag.Ruling.Filter(rule => Matches(motion.By) && !rule.Steps.IsEmpty).Map(static rule => rule.Steps)
                    .IfNone(() => motion is PartMotion.Rotate ? document.Map(Graduation.Angular).IfNone(ticks.Graduations) : ticks.Graduations),
            } : ticks;
    }

    private Seq<WidgetPart> Guided(GraduatedTrack track, Primitive.Ruler ticks, WidgetPaint feedback) {
        WidgetStyle held = Handles.Held with { Stroke = Stroke };
        WidgetStyle loud = Pressed(feedback) with { Reveal = WidgetReveal.Held };
        (Scalar from, Scalar to) = ticks.Drawn.IfNone((track.From, track.To));
        return [
            Guide(WidgetRole.Track, held with { Reveal = WidgetReveal.Engaged }, None, Colored(track.Span(from, to))),
            .. ticks.Graduations.IsEmpty ? [] : Seq(Guide(WidgetRole.Tick, held, None, Colored(ticks))),
            .. track.Outside.Map(outside => Guide(WidgetRole.Track, held with { Opacity = Some<Scalar>(0.3d), HaloWidth = 0d }, None, outside)).ToSeq(),
            .. track.Stops.Map(stop => Guide(WidgetRole.Stop, held, stop.Reached, track.Bar(stop.At, ticks.TickSpacing))),
            Guide(WidgetRole.Travel, loud, track.Travelled, Colored(track.Span(track.Initial, track.Value))),
            Guide(WidgetRole.Modified, held, track.Travelled, track.Start),
            Guide(WidgetRole.Travel, loud, None, track.Bar(track.Value, ticks.TickSpacing)),
            .. track.Detents.IsEmpty ? [] : Named(),
        ];

        WidgetPart Guide(WidgetRole role, WidgetStyle style, Option<Scalar> shown, params Seq<Primitive> primitives)
            => new WidgetPart(primitives) { Role = role, Style = style, Group = track.Grip, Motions = track.Outer, Shown = shown }.While(Grip.Shown.IfNone(1d));

        Seq<WidgetPart> Named() {
            Scalar accepted = 1d - track.Refused;
            Scalar caught = track.Caught * accepted;
            WidgetStyle accent = Pressed(Feedback.Captured) with { Ink = Some<WidgetPaint>(Feedback.Captured) };
            return [
                Guide(WidgetRole.Detent, Handles.Engaged, None, track.Detents.Map(mark => track.Bar(mark.At * track.Side, 4.5d))),
                Guide(WidgetRole.Caught, accent with { Reveal = WidgetReveal.Engaged }, caught, track.Bar(track.Value, 4.5d)),
                .. track.Named(track.Nearest(4), mark => 1d - track.Stands(mark), priority: 20, most: 31d)
                    .Map(names => Guide(WidgetRole.Label, Handles.Held, accepted, names)).ToSeq(),
                .. track.Named(track.Detents, track.Stands, priority: 30, most: double.PositiveInfinity)
                    .Map(names => Guide(WidgetRole.Caught, accent with { Reveal = WidgetReveal.Held }, caught, names)).ToSeq(),
            ];
        }

        static WidgetStyle Pressed(WidgetPaint stroke)
            => new() { Stroke = stroke, States = HashMap((WidgetStyleState.Pressed, new WidgetStyle { Stroke = stroke })) };
    }

    private Primitive Colored(Primitive primitive)
        => Ramp.IsEmpty ? primitive : primitive switch {
            Primitive.Path { Closed: false, Through.Count: > 1 } path => path with { Fill = new Gradient(path.Through[0], path.Through[^1], GradientType.Linear, Ramp) },
            Primitive.Ruler { Track.Ends: var ends } ruler => ruler with { Stroke = new Gradient(ends.Start, ends.End, GradientType.Linear, Ramp) },
            Primitive.Geometry or Primitive.Built or Primitive.Sector or Primitive.Path or Primitive.Shape or Primitive.Label or Primitive.Field or Primitive.Burst
                or Primitive.Inset or Primitive.Painting or Primitive.Image or Primitive.Object or Primitive.Grip or CameraPicture => primitive,
        };

    private WidgetPaint Stroke => Paint.IfNone(() => Ramp.IsEmpty ? WidgetStyleSheet.Directed(Axis) : new WidgetPaint.Ramp(0d, Ramp));

    private WidgetPaint Marked(GraduatedTrack track) {
        return Stroke switch {
            WidgetPaint.Fixed { Color: var color } => Marked(0d, [new GradientStop(0d, color)]),
            WidgetPaint.Hsv hsv => Marked(0d, [new GradientStop(0d, hsv)]),
            WidgetPaint.Ramp { Stops.IsEmpty: false } ramp => Marked(ramp.At, ramp.Stops),
            WidgetPaint.Ramp or WidgetPaint.Shifted => Stroke,
        };

        WidgetPaint Marked(Scalar at, Seq<GradientStop> stops) {
            Scalar end = stops.Tail.Fold(stops[0].Position, static (high, stop) => high.Max(stop.Position));
            Scalar position = track.Refused.Choose(end + 2d, track.Caught.Choose(end + 1d, at.Min(end)));
            return new WidgetPaint.Ramp(position, [.. stops, new GradientStop(end + 1d, Feedback.Captured), new GradientStop(end + 2d, Feedback.Refused)]);
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Handles {
    private static readonly Primitive s_origin = new Primitive.Path(ScalarPoint.Origin);

    internal static WidgetStyle Engaged { get; } = new() { Reveal = WidgetReveal.Engaged };

    internal static WidgetStyle Held { get; } = new() { Reveal = WidgetReveal.Held };

    // --- [COMMANDS]

    public static CommandDefinition Editing<TState>(string name, string prompt, Seq<PropertyHandle<TState>> handles, Func<CommandRun, IO<StateSource<TState>>> source,
        Func<CommandRun, StateSource<TState>, Seq<Command<TState>>> commands) where TState : notnull
        => new CommandDefinition(name, run => source(run).Bind(held => run.Edit(
                prompt, held, state => handles.Filter(handle => handle.Offered(state)).Map(static handle => handle.Value).Strict(), [.. commands(run, held)])))
            .Offering(handles.Map(static handle => handle.Value));

    // --- [MOTIONS]

    extension<TState, T>(Property<TState, T> setting) where TState : notnull where T : notnull {
        [Description("Lets a setting be dragged along a line of its object, or along a curve of it from the lowest value to the highest")]
        public PropertyHandle<TState, T> Along(Func<TState, Either<Ray3d, Curve>> line, double share = 1d)
            => new(setting, (value, state) => [Handles.Along(value, line(state.Value), share)]);
    }

    public static Handle Of(Drag drag)
        => new(new WidgetPart(s_origin) {
            Role = WidgetRole.Handle,
            Frame = new PartFrame.Model(drag.Motions.Head.Map(static motion => motion.Frame).IfNone(Plane.WorldXY)),
            Motions = drag.Motions,
            Input = new PartInput.Hold(drag),
            Readout = drag.Motions.Last.Map(static motion => ((Readout)motion.By).Weighted(Font.FontWeight.Semibold) + " " + (Readout)motion.By.Name),
        });

    public static Handle Point(Bound<Point3d> at, Option<Plane> on = default)
        => Of(new Drag(new PartMotion.Translate(at, Plane.WorldXY, Axes.XYZ)) {
            Guide = new Guide { Constraint = on.Map<GuideConstraint>(static plane => plane) },
        });

    public static Handle Moving(Bound<Plane> placement, params Seq<Guid> objects)
        => Of(new Drag(new PartMotion.Translate(placement, Plane.WorldXY, Axes.XYZ)) { Previews = objects })
            .Gripped(static grip => grip with { Readout = Some(Readout.Displacement) });

    public static Widget Turning(Bound<Plane> frame, Bound<Point3d> corner, double reach) {
        Plane held = frame.Value.IfNone(Plane.WorldXY);
        Point3d pivot = corner.Value.IfNone(held.Origin);
        return Of(new PartMotion.Rotate(frame, held) { Origin = Some<ScalarPoint>(corner) }).Gripped(grip => grip with {
            Frame = new PartFrame.Model(held with { Origin = pivot + reach * held.XAxis }),
            Readout = Some(Readout.Displacement),
        }) + Point(corner, Some(held));
    }

    public static Handle Along(Bound value, Either<Ray3d, Curve> path, double share = 1d)
        => Of(path.Match(
            Left: ray => new PartMotion.Translate(value, new Plane(ray.Position, ray.Direction), Axes.Z).Times(share),
            Right: curve => new PartMotion.Along(value, Ranged(value).Map(range => new Track(curve, range.T0, range.T1)).IfNone(() => new Track(curve, 0d, curve.GetLength())))));

    public static Handle Along(Bound value, Track track) => Of(new PartMotion.Along(value, track));

    internal static Option<Interval> Ranged(Bound bound)
        => bound.Rows.ToOption().Bind(static rows => rows.Head)
            .Map(static row => row.Range)
            .Filter(static range => range.IsValid && double.IsFinite(range.Length));

    public static Handle Around(Bound angle, Circle path)
        => Along(angle, Track.Around(path)) with { Graduations = Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees) };

    public static Handle Outward(Bound distance, Curve from, Plane plane) => Of(new PartMotion.Outward(distance, new Track(from, 0d, from.GetLength()), plane)).Drawn(from);

    public static Handle Radius(Bound value, Plane plane, double minPoints, double maxPoints, Option<Scalar> dashedBelow = default) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(minPoints);
        ArgumentOutOfRangeException.ThrowIfLessThanOrEqual(maxPoints, minPoints);
        WidgetPart anchor = WidgetPart.Anchored(plane.Origin);
        Scalar pointAt = new Scalar.PointAt(anchor);
        PartMotion.Outward drag = new(value, Track.Around(new Circle(plane, 1d)), plane) {
            Spans = [(minPoints * pointAt, maxPoints * pointAt)],
            Ruled = false,
        };
        Scalar radius = drag.Mapped(value.Rows.ThrowIfFail()[0], value.Number()) / pointAt;
        WidgetPart ring = Of(drag).Drawn(new PartFrame.Sized(plane), new Primitive.Sector(Plane.WorldXY, radius, 0d, double.Tau)).Grip with {
            Step = value,
        };
        return new Handle(ring with { Shown = dashedBelow.Map(limit => value.Number() > limit) }) {
            Beside = [anchor, .. dashedBelow.Map(limit => ring with {
                Style = new WidgetStyle { Dash = WidgetRole.Guide.Style.Dash },
                Shown = Some(value.Number() <= limit), Identity = new object(),
            }).ToSeq()],
        };
    }

    public static Handle Reach(Bound distance, Bound heading, Plane plane, double share = 1d)
        => Of(new Drag(new PartMotion.Rotate(heading, plane) { Ruled = false }, new PartMotion.Translate(distance, plane, Axes.X).Times(share)) {
            SnapCurves = Seq(plane.XAxis, plane.YAxis)
                .Map(axis => new SnapCurve(new Track(new Primitive.Path(plane.Origin, plane.Origin + axis), 0d, 1d)) { Extent = CurveExtent.Infinite }),
        });

    // --- [LIGHTS]

    extension(LightShape shape) {
        public Widget Outline(Plane facing) => new(shape switch {
            LightShape.PointLight point => Globe(point.Location, point.Radius, facing),
            LightShape.SpotLight spot => Beam(spot) + Globe(spot.Location, spot.Radius, facing) + Cone(spot, 1d) + Cone(spot, spot.HotSpot),
            LightShape.DirectionalLight directional => Beam(directional),
            LightShape.RectangularLight area => Beam(area).Add(Drawn(WidgetRole.Axis, new Primitive.Path(
                area.Location, area.Location + area.Length, area.Location + area.Length + area.Width, area.Location + area.Width) { Closed = true })),
            LightShape.LinearLight line => [
                Drawn(WidgetRole.Axis, new Primitive.Path(line.Location, line.Location + line.Length)),
                Drawn(WidgetRole.Axis, new Primitive.Path(line.Location + line.Length / 2d, line.Location + (line.Length + line.Width) / 2d)),
            ],
            LightShape.AmbientLight => [],
        });
    }

    private static WidgetPart Drawn(WidgetRole role, Primitive primitive) => new(primitive) { Role = role };

    private static Seq<WidgetPart> Beam(LightShape shape)
        => shape.Aim.Map(static aim => Drawn(WidgetRole.Axis,
            new Primitive.Path(aim.Origin, aim.Origin + aim.Direction) { End = DimensionStyle.ArrowType.OpenArrow })).ToSeq();

    private static Seq<WidgetPart> Globe(Point3d center, double radius, Plane facing)
        => radius > 0d ? [Drawn(WidgetRole.Guide, new Primitive.Sector(facing with { Origin = center }, radius, 0d, double.Tau))] : [];

    private static Seq<WidgetPart> Cone(LightShape.SpotLight spot, double share) {
        Plane axis = new(spot.Location, spot.Direction);
        double angle = share * spot.Angle.Radians.ToDouble();
        double slant = Slant(spot, share);
        return axis.IsValid && angle > 0d
            ? [Drawn(WidgetRole.Guide, new Primitive.Sector(axis with { Origin = axis.PointAt(0d, 0d, slant * double.Cos(angle)) }, slant * double.Sin(angle), 0d, double.Tau))]
            : [];
    }

    private static double Slant(LightShape.SpotLight spot, double share)
        => spot.Direction.Length / double.Max(double.Cos(share * spot.Angle.Radians.ToDouble()), 0.02d);

    extension(WidgetState<LightState> light) {
        [Description("Grips that place and aim the light over its outline, with those of its radius, sides and beam where it is sized")]
        public Widget Grips(Plane facing, bool sized = true) {
            LightShape shape = light.Value.Spec.Shape;
            double least = light.Units.Tolerances.Absolute;
            return shape.Center.Map(center => shape.Outline(facing)
                + Grip(LightProperties.Position, GripUserInterfaceObjectShape.Square, static at => Of(
                    new Drag(new PartMotion.Translate(at, Plane.WorldXY, Axes.XYZ)) { Guide = new Guide { Elevator = ElevatorMode.FromPlane } }))
                + (shape.Aim.Exists(aim => aim.Direction.Length > least)
                    ? Grip(LightProperties.Target, GripUserInterfaceObjectShape.Triangle, static at => Point(at)) : Widget.Empty)
                + (sized ? Sized(center) : Widget.Empty)).IfNone(Widget.Empty);

            Widget Sized(Point3d center)
                => (light.Of(LightProperties.Radius).Value.Exists(radius => radius > least)
                    ? Rounded(LightProperties.Radius, radius => Of(new PartMotion.Translate(radius, facing with { Origin = center }, Axes.X))) : Widget.Empty)
                + shape.Sides.Map(sides => Edge(LightProperties.Length, center, sides.Length) + Edge(LightProperties.Width, center, sides.Width)).IfNone(Widget.Empty)
                + (shape is LightShape.SpotLight spot ? Rims(spot) : Widget.Empty);

            Widget Edge(Property<LightState, double> side, Point3d center, Vector3d along)
                => along.Length > least ? Rounded(side, length => Along(length, new Ray3d(center, along), 0.5d)) : Widget.Empty;

            Widget Rims(LightShape.SpotLight spot) {
                Plane axis = new(spot.Location, spot.Direction);
                return axis.IsValid && spot.Direction.Length > least
                    ? Rim(LightProperties.BeamAngle, axis.XAxis, 1d, double.Pi / 2d, double.Pi)
                        + Rim(LightProperties.HotSpot, axis.YAxis, spot.HotSpot, spot.Angle.Radians.ToDouble(), 1d)
                    : Widget.Empty;

                Widget Rim(Property<LightState, double> property, Vector3d across, double share, double sweep, double most)
                    => Rounded(property, value => Along(value,
                        Track.Along(new Arc(new Plane(spot.Location, axis.ZAxis, across), Slant(spot, share), sweep)) with { To = most }));
            }

            Widget Rounded(Property<LightState, double> property, Func<Bound<double>, Handle> placed) => Grip(property, GripUserInterfaceObjectShape.Circle, placed);

            Widget Grip<T>(Property<LightState, T> property, GripUserInterfaceObjectShape marker, Func<Bound<T>, Handle> placed) where T : notnull {
                Bound<T> bound = light.Of(property);
                return placed(bound).Gripped(grip => grip with {
                    Primitives = [new Primitive.Grip(ScalarPoint.Origin) { Marker = Some(marker) }],
                    Tooltip = Some(bound.Name),
                    Style = grip.Style with {
                        Stroke = Some<WidgetPaint>(new ColorBinding.Set(light.Value.Spec.Color.Light).With(new ColorModifier.Legible(3d))),
                        PickboxRadius = 9d,
                        OccludedOpacity = 0.9d,
                        Opacity = Some<Scalar>(light.Value.Spec.Enabled ? 1d : 0.62d),
                    },
                });
            }
        }
    }

    // --- [ARRANGEMENT]

    public static Seq<Handle> Paired(KeyModifiers pairing, Seq<Handle> alone, Seq<Handle> paired)
        => alone.Map(handle => handle.While(1d - Scalar.Held(pairing))) + paired.Map(handle => handle.While(Scalar.Held(pairing)));

    public static Seq<Handle> InSight(Seq<Handle> places) {
        Seq<WidgetPart> middles = places.Map(static place => new WidgetPart { Frame = new PartFrame.Facing(place.Middle.IfNone(() => ScalarPoint.Of(place.Grip))) }).Strict();
        Seq<Scalar> covered = middles.Map(static middle => 1d - new Scalar.Seen(middle)).Strict();
        Scalar held = places.Fold((Scalar)0d, static (any, place) => any.Max(place.Grip.In(WidgetStyleState.Pressed)));
        Seq<Scalar> previous = covered.Scan((Scalar)1d, static (all, behind) => all * behind).Strict();
        return places.Map((place, index) => (place with { Beside = index is 0 ? place.Beside + middles : place.Beside }).While(
            place.Grip.In(WidgetStyleState.Pressed)
                + (1d - held) * (previous[index] * (1d - covered[index]) + (index is 0 ? previous[^1] : (Scalar)0d)))).Strict();
    }

    public static Seq<Handle> Together(Seq<Handle> row, Widget lit) {
        Scalar engaged = row.Fold((Scalar)0d, static (held, handle) => held.Max(handle.Grip.In(WidgetStyleState.Hover))
            .Max(handle.Grip.In(WidgetStyleState.Focused)).Max(handle.Grip.In(WidgetStyleState.Pressed)));
        return row.Map((handle, index) => index == row.Count - 1 ? handle with { Attached = handle.Attached + lit.While(engaged) } : handle);
    }

    // --- [EDITORS]

    public static Handle Frame(RhinoDoc doc, Bound<Plane> frame, GumballDirections directions)
        => Frame(doc, frame, plane => IO.pure(new GumballRequest(new GumballFrame { Plane = plane }) { Directions = Some(directions) }));

    public static Handle Frame(RhinoDoc doc, Bound<Plane> frame, Func<Plane, IO<GumballRequest>> request)
        => new(new WidgetPart(s_origin) {
            Role = WidgetRole.Handle,
            Frame = new PartFrame.Model(frame.Value.IfNone(Plane.WorldXY)),
            Enabled = frame.Settable && frame.Value.IsSome,
            Readout = Some(Readout.Displacement),
            Input = new PartInput.Press(StateEdit.Gumball(doc, frame, request, static (_, moved) => moved.Frame.Plane)) { Key = Some(frame.Key) },
        });

    public static Handle ControlPoints(RhinoDoc doc, string name, WidgetPart grip, IO<Seq<GripReference>> points,
        GripCommit publication = GripCommit.InPlace, Option<Func<GripObject, IO<GumballRequest>>> request = default,
        Option<Func<Committed<GripPublication>, IO<Unit>>> published = default)
        => new(grip with { Input = new PartInput.Press(StateEdit.ControlPoints(doc, name, points, publication, request, published)) { Key = grip.Keyed | grip.FocusKey } });
}
