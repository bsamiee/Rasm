using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Input.Gumballs;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rhino;
using Rhino.DocObjects;
using Rhino.UI.Gumball;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Handle<TState> where TState : notnull {
    public abstract Property<TState> Value { get; }
    public Func<TState, bool> Offered { get; init; } = static _ => true;
    public Func<TState, Widget> Explanation { get; init; } = static _ => Widget.Empty;
    public Func<TState, Landmark, Widget> Matched { get; init; } = static (_, _) => Widget.Empty;
    public Func<TState, Readout> Follows { get; init; } = static _ => new Readout();

    internal abstract Widget In(WidgetState<TState> state);
}

public sealed record Handle<TState, T>(Property<TState, T> Member, Func<Bound<T>, WidgetState<TState>, Seq<Handle>> Placed) : Handle<TState> where TState : notnull where T : notnull {
    public override Property<TState> Value => Member;

    internal override Widget In(WidgetState<TState> state)
        => Offered(state.Value) ? Drawn(state, state.Of(Member)) : Widget.Empty;

    private Widget Drawn(WidgetState<TState> state, Bound<T> value)
        => Placed(value, state).Fold(Widget.Empty, (widget, handle) => widget + (handle with {
            Grip = handle.Grip with { Readout = handle.Grip.Readout.Map(shown => shown + state.Reached(Member)) },
            Follows = handle.Follows + Follows(state.Value),
        }))
            + (state.Holds(Member)
                ? (Explanation(state.Value)
                    + (from held in Member.Read(state.Value)
                       from mark in Member.Domain(state.Value).LandmarkAt(held)
                       select Matched(state.Value, mark)).IfNone(Widget.Empty)).Styled(new WidgetStyle { InactiveOpacity = 1d, InactiveWidth = 1d })
                : Widget.Empty);
}

public sealed record Handle(WidgetPart Grip) {
    public Seq<Graduation> Graduations { get; init; }
    public Option<Axes> Axis { get; init; }
    public Readout Follows { get; init; } = new();
    public Seq<WidgetPart> Beside { get; init; }

    public static implicit operator Widget(Handle handle) => handle.Shown;

    public static Widget operator +(Handle left, Widget right) => left.Shown + right;

    // --- [SHAPE]

    public Handle Drawn(GeometryBase shape)
        => this with {
            Grip = Grip with {
                Role = shape is Rhino.Geometry.Point ? Grip.Role : WidgetRole.Edge,
                Primitives = [(Grip.Motions.Exists(static motion => motion is Motion.Outward) ? shape : Returned(shape)) switch {
                    Rhino.Geometry.Point { Location: var at } => new Primitive.Path(at),
                    var drawn => new Primitive.Geometry(drawn),
                }],
                Motions = Grip.Motions.Filter(static motion => motion is not Motion.Outward).Strict(),
            },
        };

    public Handle Arrowed(Plane plane, double away = 0d)
        => this with {
            Grip = Grip with {
                Primitives = [new Primitive.Path(new ScalarPoint(0d, 0d, away), new ScalarPoint(0d, 0d, away + 26d)) { End = DimensionStyle.ArrowType.SolidTriangle }],
                Role = WidgetRole.Axis,
                Style = Painted(WidgetReveal.Always),
                Frame = new PartFrame.Sized(plane),
            },
        };

    private GeometryBase Returned(GeometryBase shape)
        => (from placed in Grip.Motions.FoldM(Transform.Identity, static (outer, motion) => motion.Placed(ScalarScope.Still).Map(inner => outer * inner)).As()
            from inverse in placed.TryGetInverse(out Transform back) ? Fin.Succ(back) : Fault.Of(RhinoReason.Declined, placed)
            let moved = shape.Duplicate()
            from changed in Fault.Unless(moved.Transform(inverse), RhinoReason.Declined, shape.ObjectType)
            select moved).IfFail(shape);

    // --- [RAILS]

    private Widget Shown => Beside.IsEmpty ? Railed : Railed + new Widget(Beside);

    private Widget Railed
        => Grip.Input switch {
            PartInput.Hold { Drag: var drag } => Ruled(drag, drag.Motions
                .Map((motion, index) => (Motion: motion, Outer: Grip.Motions.Filter(held => !drag.Motions.Exists(moved => ReferenceEquals(moved, held))).Strict() + drag.Motions.Take(index)))
                .Choose(row => Handles.Traced(Grip, row.Motion, row.Outer, Graduations))),
            PartInput.Passive or PartInput.Press or PartInput.Choose or PartInput.Enclose or PartInput.Carry => Grip,
        };

    private Widget Ruled(Drag drag, Seq<Track> tracks)
        => new([
            Grip with {
                Style = new WidgetStyle { States = HashMap((WidgetStyleState.Pressed, tracks.Last.Map(Loud).Map(static loud => loud with { Fill = loud.Stroke }).IfNone(WidgetStyle.Empty))) }.Combine(Grip.Style),
                Readout = Grip.Readout.Map(readout => readout + tracks.Last.Map(static track => track.Refusals).IfNone(new Readout()) + (Follows.Runs.IsEmpty ? Follows : "\n" + Follows)),
            },
            .. tracks.Bind(track => Guided(track)),
        ]);

    private Seq<WidgetPart> Guided(Track track)
        => [
            Guide(track, track.Span(track.From, track.To)) with { Role = WidgetRole.Rail, Style = Painted() },
            .. track.Ticks.Map(ruler => Guide(track, ruler) with { Role = WidgetRole.Tick, Style = Painted(WidgetReveal.Held) }).ToSeq(),
            .. track.Outside.Map(outside => Guide(track, outside) with { Role = WidgetRole.Rail, Style = Painted(WidgetReveal.Held).Combine(new WidgetStyle { Opacity = Some<Scalar>(0.3d), HaloWidth = 0d }) }).ToSeq(),
            .. track.Stops.Map(stop => Guide(track, track.Bar(stop.At, 7d)) with { Role = WidgetRole.Stop, Style = Painted(WidgetReveal.Held), Shown = Some(stop.Reached) }),
            Guide(track, track.Span(track.Initial, track.Value)) with { Role = WidgetRole.Travel, Style = Loud(track) with { Reveal = WidgetReveal.Held }, Shown = Some(track.Travelled) },
            Guide(track, track.Start) with { Role = WidgetRole.Modified, Style = Painted(WidgetReveal.Held), Shown = Some(track.Travelled) },
            .. Named(track),
        ];

    private static Seq<WidgetPart> Named(Track track)
        => track.Landmarks.IsEmpty ? [] : [
            Guide(track, track.Landmarks.Map(mark => track.Bar(mark.At * track.Side, 4.5d))) with { Role = WidgetRole.Landmark },
            Guide(track, track.Bar(track.Value, 4.5d)) with { Role = WidgetRole.Caught, Shown = Some(track.Caught) },
            .. track.Named(track.Landmarks.OrderBy(track.Distance).Take(4), mark => 1d - track.Stands(mark), priority: 20, most: 31d)
                .Map(names => Guide(track, names) with { Role = WidgetRole.Label, Style = Handles.Held, Shown = Some(1d - track.Refused) }).ToSeq(),
            .. track.Named(track.Landmarks, track.Stands, priority: 30, most: double.PositiveInfinity)
                .Map(name => Guide(track, name) with { Role = WidgetRole.Caught, Style = Handles.Held, Shown = Some(track.Caught) }).ToSeq(),
        ];

    private static WidgetPart Guide(Track track, params Seq<Primitive> primitives)
        => new(primitives) { Group = Some(track.Grip), Motions = track.Outer, Style = Handles.Engaged };

    private WidgetStyle Painted(Option<WidgetReveal> reveal = default)
        => new() { Stroke = Some<WidgetPaint>(WidgetStyleSheet.Directed(Axis)), Reveal = reveal || Some(WidgetReveal.Engaged) };

    private WidgetStyle Loud(Track track)
        => new() {
            Stroke = Some<WidgetPaint>(new WidgetPaint.Ramp(track.Caught + 2d * track.Refused, [
                new GradientStop(0d, WidgetStyleSheet.Directed(Axis)), new GradientStop(1d, WidgetStyleSheet.Captured), new GradientStop(2d, WidgetStyleSheet.Refused),
            ])),
        };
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

    public Seq<Landmark> Landmarks => Row.Scale.Landmarks;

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
        => Seq((At: Row.Scale.Low.At, Reached: (Scalar)1d), (At: Row.Scale.High.At, Reached: Whole.IsSome ? 1d : Reach >= Row.Scale.High.At))
            .Filter(end => double.IsFinite(end.At) && !(Row.Scale.Signed && end.At <= 0d))
            .Map(end => (Side * end.At, end.Reached));

    public Primitive Start => Place.Map(place => (Primitive)new Primitive.Path(place(Initial))).IfNone(() => Bar(Initial, 2.4d));

    // --- [STATES]

    public Scalar Travelled => (Value - Initial).Max(Initial - Value) > 1.5d * Point;

    public Scalar Caught => Landmarks.Fold((Scalar)0d, (held, mark) => held.Max(Stands(mark)));

    public Scalar Refused => Passed.Fold((Scalar)0d, static (held, end) => held.Max(end.When));

    public Readout Refusals
        => Passed.Fold(new Readout(), static (held, end) => held + end.Refusal.Map(reason => ((Readout)$"\n{reason.Message}").Shown(end.When)).IfNone(new Readout()));

    public Scalar Stands(Landmark mark) => Size.Is(mark.At);

    private Seq<(Option<Error> Refusal, Scalar When)> Passed
        => Seq((End: Row.Scale.Low, When: Asked < Row.Scale.Low.At - 3d * Point), (End: Row.Scale.High, When: Asked > Row.Scale.High.At + 3d * Point))
            .Filter(static side => double.IsFinite(side.End)).Map(static side => (side.End.Refusal, side.When));

    // --- [NAMES]

    public double Distance(Landmark mark) => BoundComponents.For(Motion.By).ToOption().Bind(codec => codec.Values(Motion.By).Head).Map(held => double.Abs(double.Abs(held) - mark.At)).IfNone(mark.At);

    public Option<Seq<Primitive>> Named(IEnumerable<Landmark> marks, Func<Landmark, Scalar> when, int priority, double most)
        => Place.Map(place => toSeq(marks).Filter(static mark => mark.Name.Length > 0).Map(mark => (Primitive)new Primitive.Label(((Readout)mark.Title).Shown(when(mark)), place(mark.At * Side)) {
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
            Readout = drag.Motions.Last.Map(static motion => ((Readout)motion.By).Weighted(Font.FontWeight.Semibold) + $" {motion.By.Name.ToLowerInvariant()}"),
        });

    public static Handle Point(Bound<Point3d> at, Option<Plane> on = default)
        => Of(new Drag(new Motion.Translate(at, Plane.WorldXY, Axes.XYZ)) {
            Guide = new Guide { Constraint = on.Map(static plane => (GuideConstraint)new GuideConstraint.OnPlane(plane)) },
        });

    public static Handle Along(Bound value, Either<Ray3d, Curve> path, double share = 1d)
        => Of(path.Match(
            Left: ray => new Motion.Translate(value, new Plane(ray.Position, ray.Direction), Axes.Z).Times(share),
            Right: curve => new Motion.Along(value, Ranged(value).Map(range => new Rail(curve, range.T0, range.T1)).IfNone(() => new Rail(curve, 0d, curve.GetLength())))));

    public static Handle Around(Bound angle, Circle path)
        => Of(new Motion.Along(angle, new Rail(new ArcCurve(path), 0d, double.Tau))) with { Graduations = Graduation.Angular(DimensionStyle.AngleDisplayFormat.DecimalDegrees) };

    public static Handle Outward(Bound distance, Curve from, Plane plane)
        => Of(new Motion.Outward(distance, new Rail(from, 0d, from.GetLength()), plane)).Drawn(from);

    public static Handle Reach(Bound distance, Bound heading, Plane plane, double share = 1d)
        => Of(new Drag(new Motion.Rotate(heading, plane) { Ruled = false }, new Motion.Translate(distance, plane, Axes.X).Times(share)) {
            SnapCurves = Seq(plane.XAxis, plane.YAxis).Map(axis => new SnapCurve(new Rail(new LineCurve(plane.Origin, plane.Origin + axis), 0d, 1d)) { Extent = CurveExtent.Infinite }),
        });

    public static Seq<Handle> Strip<T>(Bound<T> choice, ScalarPoint at, Plane plane, Func<T, Curve> shape, Vector2d offset, Vector2d size) where T : notnull
        => (choice.Domain is Domain<T>.Offered { Items: var items } ? items : Seq<T>())
            .Map((item, index) => Tile(choice, at, plane, item, shape(item), offset + new Vector2d(index * (size.X + 2d), 0d), size)).Strict();

    private static Handle Tile<T>(Bound<T> choice, ScalarPoint at, Plane plane, T item, Curve shape, Vector2d corner, Vector2d size) where T : notnull {
        WidgetPart tile = new(
            new Primitive.Path(Seq(corner, corner + new Vector2d(size.X, 0d), corner + size, corner + new Vector2d(0d, size.Y)).Map(static held => (ScalarPoint)new Point3d(held.X, held.Y, 0d))) { Closed = true },
            new Primitive.Geometry(Fitted(shape, plane, corner, size))) {
            Role = WidgetRole.Tile,
            Frame = new PartFrame.Facing(at),
            Input = BoundComponents.For(choice).ToOption().Bind(codec => codec.Values(choice with { Value = Some(item), Mixed = false }).Head).Map(value => (PartInput)new PartInput.Choose(choice, value)).IfNone(new PartInput.Passive()),
            Tooltip = (choice with { Value = Some(item), Mixed = false }).Text,
        };
        return new Handle(tile) { Beside = [new WidgetPart(new Primitive.Geometry(shape)) { Role = WidgetRole.Caught, Shown = Some(tile.In(WidgetStyleState.Hover)) }] };
    }

    private static Curve Fitted(Curve shape, Plane plane, Vector2d corner, Vector2d size) {
        Curve drawn = shape.DuplicateCurve();
        BoundingBox box = drawn.GetBoundingBox(plane);
        double share = 0.72d * double.Min(size.X / double.Max(box.Diagonal.X, RhinoMath.ZeroTolerance), size.Y / double.Max(box.Diagonal.Y, RhinoMath.ZeroTolerance));
        return drawn.Transform(Transform.Translation(corner.X + size.X / 2d, corner.Y + size.Y / 2d, 0d) * Transform.Scale(Point3d.Origin, share)
            * Transform.Translation(Point3d.Origin - box.Center) * Transform.PlaneToPlane(plane, Plane.WorldXY)) ? drawn : shape;
    }

    public static Handle Frame(Bound<Plane> frame, GumballDirections directions)
        => new(new WidgetPart(s_origin) {
            Role = WidgetRole.Handle,
            Frame = new PartFrame.Model(frame.Value.IfNone(Plane.WorldXY)),
            Readout = Some(new Readout(new ReadoutRun.Displacement())),
            Input = new PartInput.Press(new StateEdit((doc, _, _) =>
                from plane in IO.lift(frame.Value.ToFin(Fault.Of(RhinoReason.Missing, frame.Key)))
                from moved in Prompt.Of(frame.Name, new GumballRequest(new GumballFrame { Plane = plane }, []) { Directions = Some(directions) }).Ask(doc)
                from written in frame.Write(EditPhase.Commit, new Plane(moved.Moved * plane.Origin, moved.Moved * plane.XAxis, moved.Moved * plane.YAxis))
                select written)),
        });

    // --- [TRACKS]

    internal static Option<Track> Traced(WidgetPart grip, Motion motion, Seq<Motion> outer, Seq<Graduation> graduations)
        => from row in BoundComponents.For(motion.By).Bind(codec => codec.Rows(motion.By)).ToOption().Bind(static rows => rows.Head)
           from track in motion switch {
               { Ruled: false } => None,
               Motion.Translate { Plane: var plane, Axes: var axes } when uint.IsPow2(axes.Mask)
                   => Some(Straight(grip, motion, row, outer, graduations, at => ScalarPoint.On(Across(plane, axes), 0d, 0d, motion.Mapped(row, at)))),
               Motion.Outward outward
                   => Some(Straight(grip, motion, row, outer.Add(outward with { Spans = [(0d, 0d)], FollowsTangent = true }), graduations, at => new ScalarPoint(0d, 0d, motion.Mapped(row, at)))),
               Motion.Rotate { Plane: var plane, Axes: var axes } when uint.IsPow2(axes.Mask)
                   => Some(Turned(grip, motion, row, outer, Across(plane, axes), motion.Origin.IfNone(plane.Origin))),
               Motion.Scale { Plane: var plane }
                   => Some(Straight(grip, motion, row, outer, graduations, at => ((ScalarPoint)plane.Origin).Toward(ScalarPoint.Of(grip), motion.Mapped(row, at) / motion.Mapped(row, motion.By.Number())))),
               Motion.Along { Rail: var rail } => Some(Railed(grip, motion, row, outer, graduations, rail)),
               Motion.Translate or Motion.Rotate => None,
           }
           select track;

    private static Track Straight(WidgetPart grip, Motion motion, ComponentRow row, Seq<Motion> outer, Seq<Graduation> graduations, Func<Scalar, ScalarPoint> place) {
        Track track = new(grip, motion, row, outer) {
            Span = (from, to) => new Primitive.Path(place(from), place(to)),
            Bar = (at, half) => Barred(new Rail(new Primitive.Path(place(at - 1d), place(at + 1d)), at - 1d, at + 1d), row, at, half),
            Place = Some(place),
            Whole = None,
        };
        return track with { Ticks = Some<Primitive>(new Primitive.Ruler(new Rail(new Primitive.Path(place(track.From), place(track.To)), track.From, track.To), Graded(row, graduations)) { Ends = false }) };
    }

    private static Track Railed(WidgetPart grip, Motion motion, ComponentRow row, Seq<Motion> outer, Seq<Graduation> graduations, Rail rail)
        => new(grip, motion, row, outer) {
            Span = (from, to) => new Primitive.Ruler(rail, []) { Drawn = Some((from, to)), Labeled = false, Ends = false },
            Bar = (at, half) => Barred(rail, row, at, half),
            Place = rail.Place,
            Whole = Some((rail.From, rail.To)),
            Ticks = Some<Primitive>(new Primitive.Ruler(rail, Graded(row, graduations)) { Ends = false }),
        };

    private static Track Turned(WidgetPart grip, Motion motion, ComponentRow row, Seq<Motion> outer, Plane plane, ScalarPoint center) {
        Scalar radius = ScalarPoint.Of(grip).Distance(center);
        Scalar point = new Scalar.PointAt(grip);
        return new Track(grip, motion, row, outer) {
            Span = (from, to) => new Primitive.Sector(plane, radius, motion.Mapped(row, from), motion.Mapped(row, to)) { Origin = Some(center) },
            Bar = (at, half) => new Primitive.Path(center.Around(plane, radius - half * point, motion.Mapped(row, at)), center.Around(plane, radius + half * point, motion.Mapped(row, at))),
            Place = Some<Func<Scalar, ScalarPoint>>(at => center.Around(plane, radius, motion.Mapped(row, at))),
            Whole = double.IsFinite(row.Range.Length) ? Some<(Scalar, Scalar)>((row.Scale.Signed ? -row.Range.T1 : row.Range.T0, row.Range.T1)) : Some<(Scalar, Scalar)>((-double.Pi, double.Pi)),
        };
    }

    private static Primitive Barred(Rail rail, ComponentRow row, Scalar at, double half)
        => new Primitive.Ruler(rail, [new Graduation(1d, row.Format) { Marks = [at] }]) { Drawn = Some((at, at)), Labeled = false, Side = RulerSide.Both, Major = half };

    internal static Seq<Graduation> Graded(ComponentRow row, Seq<Graduation> graduations)
        => graduations.IsEmpty ? Graduation.Number(row.Scale.Step > 0d ? (int)-double.Floor(double.Log10(row.Scale.Step)) : 6, row.Format) : graduations;

    internal static Plane Across(Plane plane, Axes axes)
        => axes == Axes.X ? new Plane(plane.Origin, plane.YAxis, plane.ZAxis) : axes == Axes.Y ? new Plane(plane.Origin, plane.ZAxis, plane.XAxis) : plane;

    internal static Option<Interval> Ranged(Bound bound)
        => BoundComponents.For(bound).Bind(codec => codec.Rows(bound)).ToOption().Bind(static rows => rows.Head)
            .Map(static row => row.Range)
            .Filter(static range => double.IsFinite(range.Length));
}
