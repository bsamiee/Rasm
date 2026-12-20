using Rasm.RhinoCommon.Widgets.Drawing;
using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Input.Gumballs;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI.Gumball;
using SuperLinq;

namespace Rasm.RhinoCommon.Widgets.Interaction;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Handle<TState> where TState : notnull {
    public abstract Property<TState> Value { get; }
    public Func<TState, bool> Offered { get; init; } = static _ => true;
    public Func<TState, Widget> Explanation { get; init; } = static _ => Widget.Empty;
    public Func<TState, Widget> Alongside { get; init; } = static _ => Widget.Empty;
    public Func<TState, Landmark, Widget> Matched { get; init; } = static (_, _) => Widget.Empty;
    public Func<TState, Readout> Follows { get; init; } = static _ => new Readout();

    internal abstract Widget In(WidgetState<TState> state);
}

public sealed record Handle<TState, T>(Property<TState, T> Member, Func<Bound<T>, WidgetState<TState>, Seq<Handle>> Placed)
    : Handle<TState> where TState : notnull where T : notnull {
    public override Property<TState> Value => Member;

    private Func<TState, Widget> Samples { get; init; } = static _ => Widget.Empty;

    public Handle<TState, T> Ahead(int samples, Func<TState, Widget> show)
        => Sampled(samples, show, state => (Member.Across(state, samples),
            Member.Domain(state) is Domain<T>.Measured measured ? measured.Scale.High.Refusal : None));

    public Handle<TState, T> Ahead(Seq<T> samples, Func<TState, Widget> show)
        => Sampled(samples, show, state => {
            Seq<(T At, Option<Error> Refusal)> steps = samples.Map(Member.Domain(state).Nearest).Strict();
            return (steps.Choose(step => Member.Written(state, step.At).ToOption()), steps.Last.Bind(static step => step.Refusal));
        });

    private Handle<TState, T> Sampled(object identity, Func<TState, Widget> show, Func<TState, (Seq<TState> Values, Option<Error> Refusal)> sample)
        => this with {
            Samples = state => Widget.Deferred((Member.Key, state, identity, show), IO.lift(() => {
                (Seq<TState> values, Option<Error> refusal) = sample(state);
                return Preview(values, show, refusal);
            })),
        };

    private static Widget Preview(Seq<TState> samples, Func<TState, Widget> show, Option<Error> refusal)
        => Monoid.combine(samples.Map((sample, index) => {
            Widget drawn = show(sample);
            Seq<WidgetPart> parts = drawn.Parts.Map(static part => part with {
                Role = WidgetRole.Preview,
                Enabled = false,
                Input = new PartInput.Passive(),
                Click = None,
                Secondary = None,
                Step = None,
                Scroll = None,
                Readout = None,
                Style = part.Style with { Stroke = part.Style.Preview | part.Style.Stroke },
            }).Strict();
            return drawn with {
                Samples = [],
                Parts = index + 1 != samples.Count ? parts : parts + refusal.Bind(reason => parts.Last.Map(part =>
                    new WidgetPart(new Primitive.Label(reason.Message, part.Anchor(ScalarScope.Still))) { Role = WidgetRole.Label, Enabled = false })).ToSeq(),
            };
        }));

    internal override Widget In(WidgetState<TState> state) => Offered(state.Value) ? Drawn(state, state.Of(Member)) : Widget.Empty;

    private Widget Drawn(WidgetState<TState> state, Bound<T> value)
        => Monoid.combine(Placed(value, state).Map(handle => (Widget)(handle with {
            Grip = handle.Grip with { Readout = handle.Grip.Readout.Map(shown => shown + state.Reached(Member)) },
            Follows = handle.Follows + Follows(state.Value),
            Graduations = handle.Graduations.IsEmpty && handle.Grip.Input is PartInput.Hold { Drag.Motions: var motions }
                && motions.Exists(static motion => motion is Motion.Rotate) ? Graduation.Angular(state.Document) : handle.Graduations,
        })))
            + (state.Holds(Member)
                ? (Samples(state.Value) + Explanation(state.Value)
                    + (from held in value.Value
                       from mark in value.Domain.LandmarkAt(held)
                       select Matched(state.Value, mark)).IfNone(Widget.Empty)
                    + Monoid.combine(state.Targets.Tail.Filter(Offered).Map(Alongside))).Styled(s_explained)
                : Widget.Empty);

    private static readonly WidgetStyle s_explained = new() { InactiveOpacity = 1d, InactiveWidth = 1d };
}

public closed record HandlePaint {
    public (ColorBinding Captured, ColorBinding Refused) Feedback { get; init; } = (WidgetStyleSheet.Captured, WidgetStyleSheet.Refused);

    public sealed record Directed(Option<Axes> Axis = default) : HandlePaint;
    public sealed record Paint(WidgetPaint Color) : HandlePaint;
    public sealed record Ramp(Seq<GradientStop> Stops) : HandlePaint;
}

public sealed record Handle(WidgetPart Grip) {
    public Seq<Graduation> Graduations { get; init; }
    public Func<Primitive.Ruler, Primitive.Ruler> Rule { get; init; } = static ruler => ruler;
    public Option<Func<Scalar, ScalarPoint>> Baseline { get; init; }
    public HandlePaint Appearance { get; init; } = new HandlePaint.Directed();
    public Readout Follows { get; init; } = new();
    public Seq<WidgetPart> Beside { get; init; }
    public Option<ScalarPoint> Middle { get; init; }

    public static implicit operator Widget(Handle handle) => handle.Shown;

    public static Widget operator +(Handle left, Widget right) => left.Shown + right;

    // --- [SHAPE]

    public Handle Gripped(Func<WidgetPart, WidgetPart> change) => this with { Grip = change(Grip) };

    public Handle While(Scalar shown) => this with { Grip = Grip.While(shown), Beside = Beside.Map(part => part.While(shown)).Strict() };

    public Handle Adorned(WidgetPart part) => this with {
        Beside = Beside.Add((part with { Motions = Grip.Motions + part.Motions, Group = Grip.Group || Some(Grip) }).While(Grip.Shown.IfNone(1d))),
    };

    public Handle Drawn(PartFrame frame, params Seq<Primitive> primitives)
        => this with { Grip = Grip with { Frame = frame, Primitives = primitives, Motions = [] } };

    public Handle Drawn(GeometryBase shape) {
        WidgetPart drawn = Grip with {
            Role = shape is Point ? Grip.Role : WidgetRole.Edge,
            Motions = Grip.Motions.Filter(static motion => motion is not Motion.Outward).Strict(),
            Frame = new PartFrame.Model(Plane.WorldXY),
        };
        return (from moved in drawn.Placed(ScalarScope.Still)
                from back in moved.TryGetInverse(out Transform inverse) ? Fin.Succ(inverse) : Fault.Of(RhinoReason.Declined, moved)
                let at = back * Center(shape)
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

    private static Point3d Center(GeometryBase shape)
        => shape switch {
            Point { Location: var at } => at,
            Curve { IsClosed: false } open => open.PointAtNormalizedLength(0.5d),
            _ => shape.GetBoundingBox(accurate: false).Center,
        };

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

    // --- [RAILS]

    private Widget Shown {
        get {
            Widget handle = Grip.Input is PartInput.Hold { Drag: var drag } ? Ruled(Tracks(drag)) : Grip;
            return Beside.IsEmpty ? handle : handle + new Widget(Beside);
        }
    }

    private Seq<GraduatedRail> Tracks(Drag drag) {
        Seq<Motion> parent = Grip.Motions.Filter(held => !drag.Motions.Exists(moved => ReferenceEquals(moved, held))).Strict();
        return drag.Motions.Map((motion, index) => GraduatedRail.Along(this, motion, parent + drag.Motions.Take(index)))
            .Choose(static track => track).Strict();
    }

    private Widget Ruled(Seq<GraduatedRail> tracks)
        => new([
            Grip with {
                Primitives = Grip.Primitives.Map(Colored).Strict(),
                Style = new WidgetStyle {
                    States = HashMap((WidgetStyleState.Pressed, tracks.Last.Map(Loud).Map(static loud => loud with { Fill = loud.Stroke }).IfNone(WidgetStyle.Empty))),
                }.Combine(Appearance is HandlePaint.Directed { Axis.IsNone: true } ? WidgetStyle.Empty : Painted(Some(WidgetReveal.Always)))
                    .Combine(Grip.Style),
                Readout = Grip.Readout.Map(readout => {
                    Readout next = Follows.Runs.IsEmpty ? Follows : "\n" + Follows;
                    return tracks.Last.Map(track => track.Reading(readout, next)).IfNone(readout + next);
                }),
            },
            .. tracks.Bind(Guided).Map(part => part.While(Grip.Shown.IfNone(1d))),
        ]);

    private Seq<WidgetPart> Guided(GraduatedRail track) {
        WidgetStyle held = Painted(WidgetReveal.Held);
        WidgetStyle loud = Loud(track);
        Primitive.Ruler ticks = Rule(track.Ticks);
        return [
            Guide(track, Colored(track.Span(track.From, track.To))) with { Role = WidgetRole.Rail, Style = Painted() },
            Guide(track, Colored(ticks)) with { Role = WidgetRole.Tick, Style = held },
            .. track.Outside.Map(outside => Guide(track, outside) with {
                Role = WidgetRole.Rail, Style = held with { Opacity = Some<Scalar>(0.3d), HaloWidth = 0d },
            }).ToSeq(),
            .. track.Stops.Map(stop => Guide(track, track.Bar(stop.At, ticks.TickSpacing)) with { Role = WidgetRole.Stop, Style = held, Shown = Some(stop.Reached) }),
            Guide(track, Colored(track.Span(track.Initial, track.Value))) with {
                Role = WidgetRole.Travel, Style = loud, Shown = Some(track.Travelled),
            },
            Guide(track, track.Start) with { Role = WidgetRole.Modified, Style = held, Shown = Some(track.Travelled) },
            Guide(track, track.Bar(track.Value, ticks.TickSpacing)) with { Role = WidgetRole.Travel, Style = loud },
            .. Named(track),
        ];
    }

    private static Seq<WidgetPart> Named(GraduatedRail track)
        => track.Landmarks.IsEmpty ? [] : [
            Guide(track, track.Landmarks.Map(mark => track.Bar(mark.At * track.Side, 4.5d))) with { Role = WidgetRole.Landmark },
            Guide(track, track.Bar(track.Value, 4.5d)) with { Role = WidgetRole.Caught, Shown = Some(track.Caught) },
            .. track.Named(track.Nearest(4), mark => 1d - track.Stands(mark), priority: 20, most: 31d)
                .Map(names => Guide(track, names) with { Role = WidgetRole.Label, Style = Handles.Held, Shown = Some(1d - track.Refused) }).ToSeq(),
            .. track.Named(track.Landmarks, track.Stands, priority: 30, most: double.PositiveInfinity)
                .Map(name => Guide(track, name) with { Role = WidgetRole.Caught, Style = Handles.Held, Shown = Some(track.Caught) }).ToSeq(),
        ];

    private static WidgetPart Guide(GraduatedRail track, params Seq<Primitive> primitives) => new(primitives) { Group = Some(track.Grip), Motions = track.Outer, Style = Handles.Engaged };

    private Primitive Colored(Primitive primitive)
        => (Appearance, primitive) switch {
            (HandlePaint.Ramp ramp, Primitive.Path { Closed: false, Through.Count: > 1 } path) =>
                path with { Fill = new Gradient(path.Through[0], path.Through[path.Through.Count - 1], GradientType.Linear, ramp.Stops) },
            (HandlePaint.Ramp ramp, Primitive.Ruler { Rail.Ends: var ends } ruler) => ruler with {
                Stroke = new Gradient(ends.Start, ends.End, GradientType.Linear, ramp.Stops),
            },
            _ => primitive,
        };

    private WidgetStyle Painted(Option<WidgetReveal> reveal = default)
        => new() {
            Stroke = Appearance switch {
                HandlePaint.Directed directed => Some<WidgetPaint>(WidgetStyleSheet.Directed(directed.Axis)),
                HandlePaint.Paint paint => Some(paint.Color),
                HandlePaint.Ramp ramp => Some<WidgetPaint>(new WidgetPaint.Ramp(0d, ramp.Stops)),
            },
            Reveal = reveal || Some(WidgetReveal.Engaged),
        };

    private WidgetStyle Loud(GraduatedRail track) {
        WidgetStyle style = Painted(WidgetReveal.Held);
        return style.Stroke.Bind(paint => paint switch {
            WidgetPaint.Fixed { Color: var color } => new GradientStop(0d, color),
            WidgetPaint.Hsv hsv => new GradientStop(0d, hsv),
            WidgetPaint.Ramp or WidgetPaint.Shifted => Option<GradientStop>.None,
        }).Map(start => style with {
            Stroke = Some<WidgetPaint>(new WidgetPaint.Ramp(track.Caught.Max(2d * track.Refused), [
                start, new GradientStop(1d, Appearance.Feedback.Captured), new GradientStop(2d, Appearance.Feedback.Refused),
            ])),
        }).IfNone(style);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Handles {
    private static readonly Primitive s_origin = new Primitive.Path(ScalarPoint.Origin);

    internal static WidgetStyle Engaged { get; } = new() { Reveal = WidgetReveal.Engaged };

    internal static WidgetStyle Held { get; } = new() { Reveal = WidgetReveal.Held };

    // --- [HANDLES]

    public static Handle Of(Drag drag)
        => new(new WidgetPart(s_origin) {
            Role = WidgetRole.Handle,
            Frame = new PartFrame.Model(drag.Motions.Head.Map(static motion => motion.Frame).IfNone(Plane.WorldXY)),
            Motions = drag.Motions,
            Input = new PartInput.Hold(drag),
            Readout = drag.Motions.Last.Map(static motion => ((Readout)motion.By).Weighted(Font.FontWeight.Semibold) + $" {motion.By.Name}"),
        });

    public static Handle Point(Bound<Point3d> at, Option<Plane> on = default)
        => Of(new Drag(new Motion.Translate(at, Plane.WorldXY, Axes.XYZ)) {
            Guide = new Guide { Constraint = on.Map(static plane => (GuideConstraint)new GuideConstraint.OnPlane(plane)) },
        });

    public static Handle Along(Bound value, Either<Ray3d, Curve> path, double share = 1d)
        => Of(path.Match(
            Left: ray => new Motion.Translate(value, new Plane(ray.Position, ray.Direction), Axes.Z).Times(share),
            Right: curve => new Motion.Along(value, Ranged(value).Map(range => new Rail(curve, range.T0, range.T1)).IfNone(() => new Rail(curve, 0d, curve.GetLength())))));

    public static Handle Around(Bound angle, Circle path) => Of(new Motion.Along(angle, Rail.Around(path))) with { Graduations = Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees) };

    public static Handle Outward(Bound distance, Curve from, Plane plane) => Of(new Motion.Outward(distance, new Rail(from, 0d, from.GetLength()), plane)).Drawn(from);

    public static Handle Radius(Bound value, Plane plane, double minPoints, double maxPoints, Option<Scalar> dashedBelow = default) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(minPoints);
        ArgumentOutOfRangeException.ThrowIfLessThanOrEqual(maxPoints, minPoints);
        WidgetPart anchor = WidgetPart.Anchored(plane.Origin);
        Scalar pointAt = new Scalar.PointAt(anchor);
        Motion.Outward drag = new(value, Rail.Around(new Circle(plane, 1d)), plane) {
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
        => Of(new Drag(new Motion.Rotate(heading, plane) { Ruled = false }, new Motion.Translate(distance, plane, Axes.X).Times(share)) {
            SnapCurves = Seq(plane.XAxis, plane.YAxis)
                .Map(axis => new SnapCurve(new Rail(new Primitive.Path(plane.Origin, plane.Origin + axis), 0d, 1d)) { Extent = CurveExtent.Infinite }),
        });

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
        Scalar hovered = row.Fold((Scalar)0d, static (held, handle) => held.Max(handle.Grip.In(WidgetStyleState.Hover)));
        return row + lit.While(hovered).Parts.Map(static part => new Handle(part));
    }

    public static Handle Frame(RhinoDoc doc, Bound<Plane> frame, GumballDirections directions)
        => new(new WidgetPart(s_origin) {
            Role = WidgetRole.Handle,
            Frame = new PartFrame.Model(frame.Value.IfNone(Plane.WorldXY)),
            Readout = Some(new Readout(new ReadoutRun.Displacement())),
            Input = new PartInput.Press(new StateEdit((_, _) =>
                from plane in IO.lift(frame.Value.ToFin(Fault.Of(RhinoReason.Missing, frame.Key)))
                from moved in Prompt.Of(frame.Name, new GumballRequest(new GumballFrame { Plane = plane }, []) { Directions = Some(directions) }).Ask(doc)
                from written in frame.Write(EditPhase.Commit, moved.Frame.Plane)
                select written)),
        });

    internal static Option<Interval> Ranged(Bound bound)
        => bound.Rows.ToOption().Bind(static rows => rows.Head)
            .Map(static row => row.Range)
            .Filter(static range => range.IsValid && double.IsFinite(range.Length));
}
