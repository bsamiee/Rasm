using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Input.Gumballs;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Styling;
using Rasm.Presentation.Typography;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI.Gumball;
using SuperLinq;

namespace Rasm.RhinoCommon.Widgets;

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
        => this with {
            Samples = state => Widget.Deferred((Member.Key, state, samples, show), IO.lift(() => Preview(Member.Across(state, samples), show,
                Member.Domain(state) is Domain<T>.Measured measured ? measured.Scale.High.Refusal : None))),
        };

    public Handle<TState, T> Ahead(Seq<T> samples, Func<TState, Widget> show)
        => this with {
            Samples = state => Widget.Deferred((Member.Key, state, samples, show), IO.lift(() => {
                Domain<T> domain = Member.Domain(state);
                Seq<(T At, Option<Error> Refusal)> steps = samples.Map(domain.Nearest).Strict();
                return Preview(steps.Choose(step => Member.Written(state, step.At).ToOption()), show, steps.Last.Bind(static step => step.Refusal));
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

public sealed record StripRow(double Height, double Gap, Seq<StripTile> Tiles) {
    public Option<WidgetStyle> Divider { get; init; }
    public bool Uniform { get; init; }
}

public sealed record StripTile(double Width, Readout Label) {
    public PartInput Input { get; init; } = new PartInput.Passive();
    public Option<Readout> Help { get; init; }
    public Option<Readout> Caption { get; init; }
    public WidgetStyle Style { get; init; } = WidgetStyle.Empty;
    public Option<Key> Key { get; init; }
    public Func<Scalar, Widget> Preview { get; init; } = static _ => Widget.Empty;
    public Option<StripArtwork> Artwork { get; init; }
    public Option<double> UnderlineInset { get; init; }
    public Option<WidgetPaint> Highlight { get; init; }
}

public sealed record StripArtwork(PhysicalAxis Axis, Vector2d Size, Vector2d Inset, double Gap, Func<Vector2d, Vector2d, Seq<Primitive>> Draw) {
    public WidgetStyle Style { get; init; } = WidgetStyle.Empty;

    internal (Vector2d Label, Seq<Primitive> Art) Placed(Vector2d center, Vector2d room) {
        Vector2d inner = new(double.Max(0d, room.X - 2d * Inset.X), double.Max(0d, room.Y - 2d * Inset.Y));
        Vector2d size = new(double.Min(Size.X, inner.X), double.Min(Size.Y, inner.Y));
        return Axis == PhysicalAxis.Horizontal
            ? (center + new Vector2d((size.X + Gap) / 2d, 0d), Draw(center - new Vector2d((inner.X - size.X) / 2d, 0d), size))
            : (center - new Vector2d(0d, (size.Y + Gap) / 2d), Draw(center + new Vector2d(0d, (inner.Y - size.Y) / 2d), size));
    }
}

public closed record HandlePaint {
    public (ColorBinding Captured, ColorBinding Refused) Feedback { get; init; } = (WidgetStyleSheet.Captured, WidgetStyleSheet.Refused);

    public sealed record Directed(Option<Axes> Axis = default) : HandlePaint;
    public sealed record Paint(WidgetPaint Color) : HandlePaint;
    public sealed record Ramp(Seq<GradientStop> Stops) : HandlePaint;
}

public sealed record Handle(WidgetPart Grip) {
    public Seq<Graduation> Graduations { get; init; }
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

    public Handle Arrowed(Plane plane, double away = 0d)
        => this with {
            Grip = Grip with {
                Primitives = [new Primitive.Path(new ScalarPoint(0d, 0d, away), new ScalarPoint(0d, 0d, away + 26d)) { End = DimensionStyle.ArrowType.SolidTriangle }],
                Role = WidgetRole.Axis,
                Style = Grip.Style with { Reveal = WidgetReveal.Always },
                Frame = new PartFrame.Sized(plane),
            },
            Middle = ScalarPoint.Of(Grip).Offset(plane, 0d, 0d, (away + 13d) * new Scalar.PointAt(Grip)),
        };

    // --- [RAILS]

    private Widget Shown => Beside.IsEmpty ? Railed : Railed + new Widget(Beside);

    private Widget Railed
        => Grip.Input switch {
            PartInput.Hold { Drag: var drag } => Ruled(Tracks(drag)),
            PartInput.Passive or PartInput.Press or PartInput.Choose or PartInput.Enclose or PartInput.Carry => Grip,
        };

    private Seq<Track> Tracks(Drag drag) {
        Seq<Motion> parent = Grip.Motions.Filter(held => !drag.Motions.Exists(moved => ReferenceEquals(moved, held))).Strict();
        return drag.Motions.Map((motion, index) => Handles.Traced(this, motion, parent + drag.Motions.Take(index)))
            .Choose(static track => track).Strict();
    }

    private Widget Ruled(Seq<Track> tracks)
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

    private Seq<WidgetPart> Guided(Track track)
        => [
            Guide(track, Colored(track.Span(track.From, track.To))) with { Role = WidgetRole.Rail, Style = Painted() },
            .. track.Ticks.Map(ruler => Guide(track, Colored(ruler)) with { Role = WidgetRole.Tick, Style = Painted(WidgetReveal.Held) }).ToSeq(),
            .. track.Outside.Map(outside => Guide(track, outside) with {
                Role = WidgetRole.Rail, Style = Painted(WidgetReveal.Held) with { Opacity = Some<Scalar>(0.3d), HaloWidth = 0d },
            }).ToSeq(),
            .. track.Stops.Map(stop => Guide(track, track.Bar(stop.At, 7d)) with { Role = WidgetRole.Stop, Style = Painted(WidgetReveal.Held), Shown = Some(stop.Reached) }),
            Guide(track, Colored(track.Span(track.Initial, track.Value))) with {
                Role = WidgetRole.Travel, Style = Loud(track) with { Reveal = WidgetReveal.Held }, Shown = Some(track.Travelled),
            },
            Guide(track, track.Start) with { Role = WidgetRole.Modified, Style = Painted(WidgetReveal.Held), Shown = Some(track.Travelled) },
            Guide(track, track.Bar(track.Value, 7d)) with { Role = WidgetRole.Travel, Style = Loud(track) with { Reveal = WidgetReveal.Held } },
            .. Named(track),
        ];

    private static Seq<WidgetPart> Named(Track track)
        => track.Landmarks.IsEmpty ? [] : [
            Guide(track, track.Landmarks.Map(mark => track.Bar(mark.At * track.Side, 4.5d))) with { Role = WidgetRole.Landmark },
            Guide(track, track.Bar(track.Value, 4.5d)) with { Role = WidgetRole.Caught, Shown = Some(track.Caught) },
            .. track.Named(track.Nearest(4), mark => 1d - track.Stands(mark), priority: 20, most: 31d)
                .Map(names => Guide(track, names) with { Role = WidgetRole.Label, Style = Handles.Held, Shown = Some(1d - track.Refused) }).ToSeq(),
            .. track.Named(track.Landmarks, track.Stands, priority: 30, most: double.PositiveInfinity)
                .Map(name => Guide(track, name) with { Role = WidgetRole.Caught, Style = Handles.Held, Shown = Some(track.Caught) }).ToSeq(),
        ];

    private static WidgetPart Guide(Track track, params Seq<Primitive> primitives) => new(primitives) { Group = Some(track.Grip), Motions = track.Outer, Style = Handles.Engaged };

    private Primitive Colored(Primitive primitive)
        => (Appearance, primitive) switch {
            (HandlePaint.Ramp ramp, Primitive.Path { Closed: false, Through.Count: > 1 } path) =>
                path with { Fill = new Gradient(path.Through[0], path.Through[path.Through.Count - 1], GradientType.Linear, ramp.Stops) },
            (HandlePaint.Ramp ramp, Primitive.Ruler ruler) => Ramped(ruler, ruler.Rail.Ends, ramp.Stops),
            _ => primitive,
        };

    private static Primitive.Ruler Ramped(Primitive.Ruler ruler, (ScalarPoint Start, ScalarPoint End) ends, Seq<GradientStop> stops)
        => ruler with { Stroke = new Gradient(ends.Start, ends.End, GradientType.Linear, stops) };

    private WidgetStyle Painted(Option<WidgetReveal> reveal = default)
        => new() {
            Stroke = Appearance switch {
                HandlePaint.Directed directed => Some<WidgetPaint>(WidgetStyleSheet.Directed(directed.Axis)),
                HandlePaint.Paint paint => Some(paint.Color),
                HandlePaint.Ramp ramp => Some<WidgetPaint>(new WidgetPaint.Ramp(0d, ramp.Stops)),
            },
            Reveal = reveal || Some(WidgetReveal.Engaged),
        };

    private WidgetStyle Loud(Track track) {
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

// --- [TRACKS] --------------------------------------------------------------------------

internal sealed record Track(WidgetPart Grip, Motion Motion, ComponentRow Row, Seq<Motion> Outer) {
    public required Func<Scalar, Scalar, Primitive> Span { get; init; }
    public required Func<Scalar, double, Primitive> Bar { get; init; }
    public required Option<Func<Scalar, ScalarPoint>> Place { get; init; }
    public required Option<(Scalar From, Scalar To)> Whole { get; init; }
    public Option<Primitive> Ticks { get; init; }

    // --- [VALUES]

    public Scalar Value => Motion.By.Number();

    public Scalar Initial => Motion.By.Initial();

    public Scalar Side => Row.Scale.Signed ? (Value < 0d).Choose(-1d, 1d) : 1d;

    public Seq<Landmark> Landmarks { get; } = Row.Scale.Landmarks.Strict();

    private Seq<Landmark> Labeled { get; } = toSeq(Row.Scale.Landmarks.Filter(static mark => mark.Name.Length > 0).DistinctBy(static mark => mark.At)).Strict();

    private Scalar Size => Value * Side;

    private Scalar Point => new Scalar.PointAt(Grip) / Motion.Pace;

    private Scalar Asked => Row.Scale.Signed ? Motion.By.Requested().Max(-Motion.By.Requested()) : Motion.By.Requested();

    // --- [REACH]

    public Scalar From
        => Whole.Map(static whole => whole.From).IfNone(() => Side * (Row.Scale.Low.At, Row.Scale.Signed) switch {
            ( > 0d and var low, _) => low,
            (_, true) => 0d,
            ( > double.NegativeInfinity and var low, false) => low,
            _ => Size - 84d * Point,
        });

    public Scalar To => Whole.Map(static whole => whole.To).IfNone(() => Side * (double.IsFinite(Row.Scale.High) ? Reach.Min(Row.Scale.High.At) : Reach));

    private Scalar Reach => Landmarks.Fold(Size, (held, mark) => held.Max((mark.At < Size + 230d * Point).Choose(mark.At, Size))) + 84d * Point;

    public Option<Primitive> Outside => Whole.IsNone && Row.Scale.Low > 0d && double.IsFinite(Row.Scale.Low) ? Some(Span(0d, Side * Row.Scale.Low.At)) : None;

    public Seq<(Scalar At, Scalar Reached)> Stops
        => Seq((Row.Scale.Low.At, Reached: (Scalar)1d), (Row.Scale.High.At, Reached: Whole.IsSome ? 1d : Reach >= Row.Scale.High.At))
            .Filter(end => double.IsFinite(end.At) && !(Row.Scale.Signed && end.At <= 0d))
            .Map(end => (Side * end.At, end.Reached));

    public Primitive Start => Place.Map(place => (Primitive)new Primitive.Path(place(Initial))).IfNone(() => Bar(Initial, 2.4d));

    // --- [STATES]

    public Scalar Travelled => (Value - Initial).Max(Initial - Value) > 1.5d * Point;

    public Scalar Caught => Landmarks.Fold((Scalar)0d, (held, mark) => held.Max(Stands(mark)));

    public Scalar Refused => Passed.Fold((Scalar)0d, static (held, end) => held.Max(end.When));

    public Readout Reading(Readout value, Readout follows) {
        Scalar refused = Refused;
        Scalar caughtValue = Caught * (1d - refused);
        Readout heading = new(value.Runs.Map(run => run switch {
            ReadoutRun.Value { Of: Scalar.Read { Of.Key: var key } } => key == Motion.By.Key,
            ReadoutRun.Field { Of.Key: var key } => key == Motion.By.Key,
            ReadoutRun.Text or ReadoutRun.Value or ReadoutRun.Displacement => false,
        }
            ? run with { Refused = refused.Max(run.Refused), Accent = caughtValue.Max(run.Accent) }
            : run));
        Readout limits = Passed.Fold(new Readout(), (held, end) => held + (new Readout(end.Limit.Refusal
                .Map(static error => (ReadoutRun)new ReadoutRun.Text($"\n{error.Message}") { Accent = 1d }).ToSeq())
            + new Readout(new ReadoutRun.Text($"\n{LocalText.Of("Limit").Local}  "), new ReadoutRun.Value(end.Limit.At * Side, Row.Format))).Shown(end.When));
        Readout caught = Labeled.Fold(new Readout(), (held, mark) => held + ((Readout)$"\n{mark.Title}").Shown(Stands(mark)));
        return heading + limits + (caught + follows.Shown(1d - Labeled.Fold((Scalar)0d, (any, mark) => any.Max(Stands(mark))))).Shown(1d - refused);
    }

    public Scalar Stands(Landmark mark) => Size.Is(mark.At);

    private Seq<(Limit Limit, Scalar When)> Passed
        => Row.Scale.Curve is ScaleCurve.Periodic ? [] : [
            .. double.IsFinite(Row.Scale.Low) ? Seq((Row.Scale.Low, Asked < Row.Scale.Low.At)) : [],
            .. double.IsFinite(Row.Scale.High) ? Seq((Row.Scale.High, Asked > Row.Scale.High.At)) : [],
        ];

    // --- [NAMES]

    public Seq<Landmark> Nearest(int count) {
        Option<double> held = BoundComponents.For(Motion.By).ToOption().Bind(codec => codec.Values(Motion.By).Head);
        return toSeq(Labeled.OrderBy(mark => held.Map(value => double.Abs((Row.Scale.Signed ? double.Abs(value) : value) - mark.At)).IfNone(mark.At))
            .Take(count)).Strict();
    }

    public Option<Seq<Primitive>> Named(IEnumerable<Landmark> marks, Func<Landmark, Scalar> when, int priority, double most)
        => Place.Map(place => toSeq(marks).Filter(static mark => mark.Name.Length > 0)
            .Map(mark => (Primitive)new Primitive.Label(((Readout)mark.Title).Shown(when(mark)), place(mark.At * Side)) {
                Places = LabelPlace.Beside, Priority = priority, Most = most, Leads = true,
            }).Strict());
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
        return dashedBelow.Match(
            Some: limit => new Handle(ring with { Shown = Some(value.Number() > limit) }) {
                Beside = [anchor, ring with {
                    Style = new WidgetStyle { Dash = WidgetRole.Guide.Style.Dash },
                    Shown = Some(value.Number() <= limit),
                    Identity = new object(),
                }],
            },
            None: () => new Handle(ring) { Beside = [anchor] });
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

    // --- [STRIPS]

    public static Fin<Widget> Strip(RhinoViewport viewport, SolvedTheme theme, Point3d at, (Readout Text, WidgetStyle Style) caption, Vector2d extent, Vector2d padding, Vector2d clearance,
        WidgetStyle style, StateEdit dismiss, Bound<int> scroll, params Seq<StripRow> rows)
        => Optional(viewport.ParentView).ToFin(Fault.Of(RhinoReason.Missing, viewport.Id))
            .Bind(view => Laid(viewport, view.DisplayPipeline.DpiScale, theme, at, caption, extent, padding, clearance, style, dismiss, scroll, rows))
            .Map(widget => widget.In(viewport));

    private static Fin<Widget> Laid(RhinoViewport viewport, double dpi, SolvedTheme theme, Point3d at, (Readout Text, WidgetStyle Style) resting, Vector2d extent, Vector2d padding,
        Vector2d clearance, WidgetStyle style, StateEdit dismiss, Bound<int> scroll, Seq<StripRow> rows) {
        Vector2d room = new Vector2d(viewport.Size.Width, viewport.Size.Height) / dpi;
        double width = double.Min(extent.X, room.X - 2d * padding.X);
        double inside = width - 2d * padding.X;
        Point2d origin = viewport.WorldToClient(at);
        return rows.IsEmpty || !origin.IsValid || !double.IsFinite(dpi) || dpi <= 0d || inside <= 0d || room.Y <= extent.Y + 4d * padding.Y
            ? Widget.Empty
            : Fault.Unless(rows.ForAll(static row => double.IsFinite(row.Height) && row.Height > 0d && double.IsFinite(row.Gap) && row.Gap >= 0d
                    && row.Tiles.ForAll(static tile => double.IsFinite(tile.Width) && tile.Width > 0d)),
                RhinoReason.OutOfRange, rows)
                .Map(_ => Placed((origin.X / dpi, origin.Y / dpi)));

        Widget Placed((double X, double Y) anchor) {
            Seq<StripLine> lines =
                rows.Bind(row => Wrapped(row, inside).Map((line, index) =>
                    new StripLine(row.Height, row.Gap, index is 0 ? row.Divider : None, line))).Strict();
            return lines.IsEmpty ? Widget.Empty : Drawn(lines, anchor);
        }

        Widget Drawn(Seq<StripLine> lines, (double X, double Y) anchor) {
            Seq<double> offsets = lines.Scan(0d, static (top, line) => top + line.Height + line.Gap).Strict();
            double full = offsets[^1] - lines[^1].Gap;
            double frame = extent.Y + 2d * padding.Y;
            double highest = room.Y - 2d * padding.Y;
            double desired = double.Min(full + frame, highest);
            double minimum = frame + lines.Max(static line => line.Height);
            double above = double.Clamp(anchor.Y - clearance.Y - padding.Y, 0d, highest);
            double below = double.Clamp(room.Y - anchor.Y - clearance.X - padding.Y, 0d, highest);
            double right = anchor.X + clearance.X;
            double left = anchor.X - clearance.X - width;
            bool fitsRight = room.X >= right + width + padding.X;
            bool beside = fitsRight || left >= padding.X;
            (double start, double top, double height) = (above >= desired, beside, below >= desired, above >= below) switch {
                (true, _, _, _) => (anchor.X - width / 2d, anchor.Y - clearance.Y - desired, desired),
                (false, true, _, _) => (fitsRight ? right : left, anchor.Y - desired / 2d, desired),
                (false, false, true, _) => (anchor.X - width / 2d, anchor.Y + clearance.X, desired),
                (false, false, false, true) when above >= minimum => (anchor.X - width / 2d, padding.Y, above),
                (false, false, false, false) when below >= minimum => (anchor.X - width / 2d, anchor.Y + clearance.X, below),
                _ => (anchor.X - width / 2d, padding.Y, desired),
            };
            double clippedLeft = double.Clamp(start, padding.X, room.X - width - padding.X);
            double clippedTop = double.Clamp(top, padding.Y, room.Y - height - padding.Y);
            double body = height - frame;
            double excess = double.Max(0d, full - body);
            Seq<double> pages = offsets.Map(offset => double.Min(offset, excess)).Distinct().Strict();
            int last = pages.Count - 1;
            double skip = pages[int.Clamp(scroll.Value.IfNone(0), 0, last)];
            Option<Bound> wheel = last is 0 ? None : Some<Bound>(scroll.Focused(row => Some(last - row), (_, offset) => last - offset) with {
                Domain = new Domain<int>.Measured(Scale.Count.Within(0d, last)),
            });
            Vector2d corner = new(clippedLeft - anchor.X, anchor.Y - clippedTop);
            Vector2d center = new(corner.X + width / 2d, corner.Y - height / 2d);
            Seq<(StripLine Line, double Y)> shown =
                lines.Zip(offsets).Map(static pair => (Line: pair.First, Y: pair.Second)).Filter(row => row.Y >= skip && row.Y + row.Line.Height <= skip + body).Strict();
            Seq<(StripTile Choice, Handle Placed)> tiles = shown.Bind(row => {
                double y = corner.Y - padding.Y + skip - row.Y - row.Line.Height / 2d;
                return row.Line.Tiles.Map(cell => (cell.Tile, Tile(at,
                    new Vector2d(corner.X + padding.X + cell.Left + cell.Width / 2d, y), new Vector2d(cell.Width, row.Line.Height), cell.Tile, theme.Host.Format, wheel)));
            }).Strict();
            Scalar hovered = tiles.Fold((Scalar)0d, static (held, tile) => held.Max(tile.Placed.Grip.In(WidgetStyleState.Hover)));
            Seq<(StripTile Choice, Handle Placed, Scalar Active)> choices = tiles.Map(tile =>
                (tile.Choice, tile.Placed, tile.Placed.Grip.In(WidgetStyleState.Hover).Max((1d - hovered) * tile.Placed.Grip.In(WidgetStyleState.Focused)))).Strict();
            Seq<WidgetPart> dividers = shown.Choose(row => row.Line.Divider.Map(ink => {
                double y = corner.Y - padding.Y + skip - row.Y;
                return new WidgetPart(new Primitive.Path(new Point3d(corner.X, y, 0d), new Point3d(corner.X + width, y, 0d))) {
                    Role = WidgetRole.Line, Frame = new PartFrame.Facing(at), Style = ink with { Reveal = WidgetReveal.Always, OccludedOpacity = 1d },
                };
            })).Strict();
            WidgetPart background = Plate(at, center, new Vector2d(width, height));
            double footer = corner.Y - height + padding.Y + extent.Y / 2d;
            double toggle = last is 0 ? 0d : double.Min(extent.Y, inside / 4d);
            Widget pagesWidget = last is 0 ? Widget.Empty :
                Page(-1, "↑", LocalText.Of("Previous rows").Local, corner.X + padding.X + toggle / 2d)
                + Page(1, "↓", LocalText.Of("Next rows").Local, corner.X + width - padding.X - toggle / 2d);
            return shown.IsEmpty ? Widget.Empty : new Widget((background with { Style = background.Style.Combine(style), Scroll = wheel, Click = Some(dismiss), Rank = int.MaxValue }).Cons(dividers)) {
                Menus = [(viewport.Id, new System.Drawing.RectangleF((float)(clippedLeft * dpi), (float)(clippedTop * dpi), (float)(width * dpi), (float)(height * dpi)), dismiss)],
            } + Monoid.combine(choices.Map(static tile => (Widget)tile.Placed + tile.Choice.Preview(
                new Scalar.StateWeight(tile.Placed.Grip, WidgetStyleState.Hover, WidgetStyleState.Focused, WidgetStyleState.Pressed)).While(tile.Active)))
                + pagesWidget + Caption(choices, resting, theme, inside - 2d * toggle, at, new Vector2d(center.X, footer));

            Widget Page(int direction, Readout label, Readout help, double x) {
                int current = int.Clamp(scroll.Value.IfNone(0), 0, last);
                int next = current + direction;
                bool enabled = next >= 0 && next <= last;
                StripTile button = new(toggle, label) {
                    Key = new Key.Ordinal(direction < 0 ? 0u : 1u).Under(scroll.Key),
                    Input = enabled ? new PartInput.Press(new StateEdit((_, _) => scroll.Write(EditPhase.Commit, next))) : new PartInput.Passive(),
                    Help = help,
                    Style = enabled ? resting.Style : resting.Style with { Opacity = Some<Scalar>(0.45d) },
                };
                return Tile(at, new Vector2d(x, footer), new Vector2d(toggle, extent.Y), button, theme.Host.Format, wheel);
            }
        }
    }

    private readonly record struct StripLine(double Height, double Gap, Option<WidgetStyle> Divider, Seq<StripCell> Tiles);

    private readonly record struct StripCell(StripTile Tile, double Left, double Width) {
        public double Right => Left + Width;
    }

    private static Seq<Seq<StripCell>> Wrapped(StripRow row, double room) {
        double uniform = row.Uniform && !row.Tiles.IsEmpty ? row.Tiles.Max(static tile => tile.Width) : 0d;
        return row.Tiles.Fold((Lines: Seq<Seq<StripCell>>(), Line: Seq<StripCell>(), Edge: 0d), (held, tile) => {
            double width = double.Min(room, row.Uniform ? uniform : tile.Width);
            double left = held.Line.IsEmpty ? 0d : held.Edge + row.Gap;
            StripCell cell = new(tile, left, width);
            return cell.Right <= room
                ? (held.Lines, held.Line.Add(cell), cell.Right)
                : (held.Lines.Add(held.Line), Seq(cell with { Left = 0d }), width);
        }) switch {
            (_, { IsEmpty: true }, _) => [],
            (var lines, var last, _) => lines.Add(last).Map(line => {
                double margin = (room - line[^1].Right) / 2d;
                return line.Map(cell => cell with { Left = cell.Left + margin });
            }),
        };
    }

    private static Handle Tile(Point3d at, Vector2d center, Vector2d size, StripTile member, QuantityFormat format, Option<Bound> scroll) {
        WidgetPart plate = Plate(at, center, size);
        WidgetStyle style = member.Style;
        Option<WidgetPaint> clear = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0d);
        WidgetStyle surface = member.Highlight.IsSome ? style with { States = style.States.Map(ink => ink with { Fill = clear }) } : style;
        WidgetStyle focus = surface.States.Find(WidgetStyleState.Focused).IfNone(WidgetStyle.Empty) with { Width = Some<Scalar>(0d) };
        WidgetPart tile = plate with {
            Input = member.Input is PartInput.Press press ? press with { Key = member.Key | press.Key } : member.Input,
            Role = WidgetRole.Tile,
            HoverInstance = member.Input is PartInput.Press ? None : member.Key,
            Scroll = scroll,
            Style = plate.Style.Combine(surface with { States = surface.States.AddOrUpdate(WidgetStyleState.Focused, focus) }) with { Width = plate.Style.Width },
            Tooltip = member.Help.Map(help => help.Written(format, ScalarScope.Still)).Filter(static help => help.Length > 0),
        };
        (Vector2d label, Seq<Primitive> art) = member.Artwork.Map(artwork => artwork.Placed(center, size)).IfNone((center, Seq<Primitive>()));
        double bottom = center.Y - size.Y / 2d;
        Seq<Primitive> underline = member.UnderlineInset.Filter(inset => size.X > 2d * inset).Map<Primitive>(inset =>
            new Primitive.Path(new Point3d(center.X - size.X / 2d + inset, bottom, 0d), new Point3d(center.X + size.X / 2d - inset, bottom, 0d))).ToSeq();
        WidgetStyle Clear(WidgetStyle ink) => ink with { Fill = clear, HaloWidth = 0d, Shadow = None };
        WidgetStyle Text(WidgetStyle ink) => Clear(ink) with { Width = Some<Scalar>(0d) };
        WidgetStyle Linework(WidgetStyle ink) => Clear(ink) with { States = ink.States.Map(Clear) };
        Option<WidgetPart> highlight = member.Highlight.Map(ink => {
            Scalar rising = new Scalar.StateWeight(tile, WidgetStyleState.Hover, WidgetStyleState.Focused, WidgetStyleState.Pressed).Max(0d).Min(1d);
            Scalar top = bottom + size.Y * (rising > 0d).Choose(rising, 1d);
            double left = center.X - size.X / 2d;
            double right = center.X + size.X / 2d;
            return new WidgetPart(new Primitive.Path(new ScalarPoint(left, bottom, 0d), new ScalarPoint(right, bottom, 0d),
                new ScalarPoint(right, top, 0d), new ScalarPoint(left, top, 0d)) { Closed = true }) {
                Frame = tile.Frame, Role = WidgetRole.Content, Group = Some(tile), Shown = Some(rising > 0d),
                Style = new WidgetStyle { Fill = Some(ink), Width = Some<Scalar>(0d) },
            };
        });
        return new Handle(tile) {
            Beside = [
                .. highlight.ToSeq(),
                new WidgetPart(new Primitive.Label(member.Label, new Point3d(label.X, label.Y, 0d)) { Priority = 10 }) {
                    Frame = tile.Frame, Role = WidgetRole.Content, Group = Some(tile), Style = Text(style) with { States = style.States.Map(Text) },
                },
                .. art.Head.Map(_ => new WidgetPart(art) {
                    Frame = tile.Frame, Role = WidgetRole.Content, Group = Some(tile), Style = Linework(style.Combine(member.Artwork.Map(static row => row.Style).IfNone(WidgetStyle.Empty))),
                }).ToSeq(),
                .. underline.Head.Map(_ => new WidgetPart(underline) {
                    Frame = tile.Frame, Role = WidgetRole.Content, Group = Some(tile), Style = Linework(style) with { Width = Some<Scalar>(1.35d) },
                }).ToSeq(),
            ],
        };
    }

    public static WidgetPart Plate(ScalarPoint at, Vector2d middle, Vector2d size)
        => Plate(at, new ScalarPoint(middle.X, middle.Y, 0d), (size.X, size.Y));

    public static WidgetPart Plate(ScalarPoint at, ScalarPoint middle, (Scalar Width, Scalar Height) size)
        => new(new Primitive.Path(Seq((-0.5d, -0.5d), (0.5d, -0.5d), (0.5d, 0.5d), (-0.5d, 0.5d))
            .Map(corner => new ScalarPoint(middle.X + corner.Item1 * size.Width, middle.Y + corner.Item2 * size.Height, middle.Z))) { Closed = true, ScreenRectangle = true }) {
            Role = WidgetRole.Readout, Frame = new PartFrame.Facing(at), Style = new WidgetStyle { Width = Some<Scalar>(0d), Reveal = WidgetReveal.Always },
        };

    private static WidgetPart Caption(Seq<(StripTile Choice, Handle Placed, Scalar Active)> tiles, (Readout Text, WidgetStyle Style) resting,
        SolvedTheme theme, double width, ScalarPoint at, Vector2d middle) {
        float size = (float)resting.Style.FontSize.Map(static points => points.Value(ScalarScope.Still)).IfNone(theme.Typed(TypeRole.Note).Size);
        TextFace face = resting.Style.Typeface(WidgetStyle.DefaultFace(Some(theme)));
        QuantityFormat format = theme.Host.Format;
        bool Fits(Readout text) => theme.Host.Shaping.Width(text.Written(format, ScalarScope.Still), face, size, format.Culture) <= width;
        Seq<(Readout Name, Scalar When)> named = tiles.Choose(tile => (tile.Choice.Caption | tile.Choice.Help).Bind(help =>
            (Some(help).Filter(Fits) || Some(tile.Choice.Label).Filter(Fits)).Map(name => (name, tile.Active)))).Strict();
        return new WidgetPart(new Primitive.Label(
            named.Fold(resting.Text.Shown(named.Fold((Scalar)1d, static (rest, row) => rest - row.When)), static (said, row) => said + row.Name.Shown(row.When)),
            new Point3d(middle.X, middle.Y, 0d))) {
            Role = WidgetRole.Content, Frame = new PartFrame.Facing(at), Style = resting.Style,
        };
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

    // --- [TRACKS]

    internal static Option<Track> Traced(Handle handle, Motion motion, Seq<Motion> outer) {
        WidgetPart grip = handle.Grip;
        Seq<Graduation> graduations = handle.Graduations;
        return from rows in motion.By.Rows.ToOption()
               from row in rows.Head
               let scaling = motion.Spans.IsEmpty ? new ScaleCurve.Linear() : row.Scale.Curve
               from track in motion switch { { Ruled: false } or { MovesPlane: true } => None,
                   _ when handle.Baseline.IsSome => handle.Baseline.Map(place => Straight(grip, motion, row, outer, graduations, new ScaleCurve.Linear(), place)),
                   Motion.Translate { Plane: var plane, Axes: { Single: true } axes }
                       => Some(Straight(grip, motion, row, outer, graduations, scaling, at => ScalarPoint.On(Across(plane, axes), 0d, 0d, motion.Mapped(row, at)))),
                   Motion.Outward outward
                       => Some(Straight(grip, motion, row, outer.Add(outward with { Spans = [(0d, 0d)], FollowsTangent = true }), graduations, scaling,
                           at => new ScalarPoint(0d, 0d, motion.Mapped(row, at)))),
                   Motion.Rotate { Plane: var plane, Axes: { Single: true } axes }
                       => Some(Turned(grip, motion, row, outer, Across(plane, axes), motion.Origin.IfNone(plane.Origin), graduations)),
                   Motion.Scale { Plane: var plane }
                       => Some(Straight(grip, motion, row, outer, graduations, scaling,
                           at => motion.Origin.IfNone(plane.Origin).Toward(ScalarPoint.Of(grip), motion.Mapped(row, at) / motion.Mapped(row, motion.By.Number())))),
                   Motion.Along { Rail: var rail } => Some(Railed(grip, motion, row, outer, graduations, rail)),
                   Motion.Translate or Motion.Rotate => None,
               }
               select track;
    }

    private static Track Straight(WidgetPart grip, Motion motion, ComponentRow row, Seq<Motion> outer, Seq<Graduation> graduations, ScaleCurve scaling,
        Func<Scalar, ScalarPoint> place) {
        Track track = new(grip, motion, row, outer) {
            Span = (from, to) => new Primitive.Path(place(from), place(to)),
            Bar = (at, half) => Barred(new Rail(new Primitive.Path(place(at).Toward(place(at + 1d), -1d), place(at + 1d)), at - 1d, at + 1d), row, at, half),
            Place = Some(place),
            Whole = None,
        };
        Rail rail = new(new Primitive.Path(place(track.From), place(track.To)), track.From, track.To) { Scaling = scaling };
        return track with { Ticks = Some<Primitive>(new Primitive.Ruler(rail, Graded(row, graduations)) { Ends = false, SnapTo = Some(motion.By) }) };
    }

    private static Track Railed(WidgetPart grip, Motion motion, ComponentRow row, Seq<Motion> outer, Seq<Graduation> graduations, Rail rail)
        => new(grip, motion, row, outer) {
            Span = (from, to) => new Primitive.Ruler(rail, []) { Drawn = Some((from, to)), Labeled = false, Ends = false },
            Bar = (at, half) => Barred(rail, row, at, half),
            Place = rail.Place,
            Whole = Some((rail.From, rail.To)),
            Ticks = Some<Primitive>(new Primitive.Ruler(rail, Graded(row, graduations)) {
                Ends = false, SnapTo = motion.Spans.IsEmpty ? Some(motion.By) : None,
            }),
        };

    private static Track Turned(WidgetPart grip, Motion motion, ComponentRow row, Seq<Motion> outer, Plane plane, ScalarPoint center, Seq<Graduation> graduations) {
        Scalar radius = ScalarPoint.Of(grip).Distance(center);
        Scalar point = new Scalar.PointAt(grip);
        ScalarPoint At(Scalar at) => center.Around(plane, radius, motion.Mapped(row, at));
        Seq<Graduation> divisions = graduations.IsEmpty ? Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees) : graduations;
        Track track = new(grip, motion, row, outer) {
            Span = (from, to) => new Primitive.Sector(plane, radius, motion.Mapped(row, from), motion.Mapped(row, to)) { Origin = Some(center) },
            Bar = (at, half) => new Primitive.Path(center.Around(plane, radius - half * point, motion.Mapped(row, at)),
                center.Around(plane, radius + half * point, motion.Mapped(row, at))),
            Place = Some(At),
            Whole = row.Range.IsValid && double.IsFinite(row.Range.Length)
                ? Some<(Scalar, Scalar)>((row.Scale.Signed ? -row.Range.T1 : row.Range.T0, row.Range.T1))
                : Some<(Scalar, Scalar)>((-double.Pi, double.Pi)),
        };
        Seq<ScalarPoint> points = toSeq(Range(0, 129)).Map(i => At(track.From + (track.To - track.From) * (i / 128d))).Strict();
        return track with {
            Ticks = Some<Primitive>(new Primitive.Ruler(new Rail(new Primitive.Path(points), track.From, track.To) { ByLength = false }, divisions) {
                Ends = false, SnapTo = Some(motion.By),
            }),
        };
    }

    private static Primitive.Ruler Barred(Rail rail, ComponentRow row, Scalar at, double half)
        => new(rail, [new Graduation(1d, row.Format) { Marks = [at] }]) { Drawn = Some((at, at)), Labeled = false, Side = RulerSide.Both, Major = half };

    internal static Seq<Graduation> Graded(ComponentRow row, Seq<Graduation> graduations)
        => graduations.IsEmpty ? Graduation.Number(row.Scale.Step > 0d ? (int)-double.Floor(double.Log10(row.Scale.Step)) : 6, row.Format) : graduations;

    internal static Plane Across(Plane plane, Axes axes)
        => axes == Axes.X ? new Plane(plane.Origin, plane.YAxis, plane.ZAxis) : axes == Axes.Y ? new Plane(plane.Origin, plane.ZAxis, plane.XAxis) : plane;

    internal static Option<Interval> Ranged(Bound bound)
        => bound.Rows.ToOption().Bind(static rows => rows.Head)
            .Map(static row => row.Range)
            .Filter(static range => range.IsValid && double.IsFinite(range.Length));
}
