using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rhino.ApplicationSettings;
using Rhino.Display;

namespace Rasm.RhinoCommon.Widgets.Interaction;

public sealed record Drag(params Seq<Motion> Motions) {
    private static readonly Guide s_guide = new();

    public Guide Guide { get; init; } = s_guide;
    public Option<ScalarPoint> Base { get; init; }
    public Option<double> Distance { get; init; }
    public Seq<(Scalar When, Bound Of)> Joins { get; init; }
    public Seq<Point3d> SnapPoints { get; init; }
    public Seq<SnapCurve> SnapCurves { get; init; }
    public Seq<Point3d> ConstructionPoints { get; init; }
    public Seq<Guid> Previews { get; init; }
    public Option<Bound> Pressure { get; init; }

    internal Option<(Seq<Factor> Steps, Metric Pitch)> Scrub { get; init; }

    public bool GridSnap { get; init; }
    public Option<(Seq<Graduation> Steps, bool Enabled)> Ruling { get; init; }

    public Drag Lanes(Seq<Factor> steps, Metric pitch) => this with { Scrub = Some((steps.Strict(), pitch)) };

    internal Fin<double> Scrubbed(Point3d motion, Option<SolvedTheme> theme)
        => ScrubReading(motion, theme).Map(static reading => reading.Requested);

    private Fin<(int Lane, double Requested, Limit Value)> ScrubReading(Point3d motion, Option<SolvedTheme> theme)
        => from lanes in Scrub.ToFin(Fault.Of(RhinoReason.Missing, this))
           from points in (theme.Map(held => held.Points(lanes.Pitch)) | (lanes.Pitch is Metric.Points absolute ? Some(absolute.Value) : Option<float>.None))
               .ToFin(Fault.Of(RhinoReason.Missing, lanes.Pitch))
           from pitch in Factor.Validated(points)
           from bound in Motions.Head.ToFin(Fault.Of(RhinoReason.Missing, Motions))
           from rows in bound.By.Rows
           from row in rows.Head.ToFin(Fault.Of(RhinoReason.Missing, bound.By.Key))
           from reading in row.Scale.Scrubbed(motion.X, motion.Y, motion.Z, pitch, pitch, lanes.Steps)
           select reading;

    public static implicit operator Drag(Motion motion) => new(motion);

    public Drag Under(Drag shared)
        => this with {
            Guide = Guide == s_guide ? shared.Guide : Guide,
            Base = Base | shared.Base,
            Distance = Distance | shared.Distance,
            Joins = Joins + shared.Joins,
            SnapPoints = SnapPoints + shared.SnapPoints,
            SnapCurves = SnapCurves + shared.SnapCurves,
            ConstructionPoints = ConstructionPoints + shared.ConstructionPoints,
            Previews = Previews + shared.Previews,
            Pressure = Pressure | shared.Pressure,
            Scrub = Scrub | shared.Scrub,
            GridSnap = GridSnap || shared.GridSnap,
            Ruling = Ruling | shared.Ruling,
        };

    // --- [PATHS]

    private IO<Option<GuideConstraint>> Path(ScalarScope scope, Point3d at)
        => Motions switch {
            [var motion] => motion.Path(scope, at),
            [var first, ..] => first.Path(scope, at).Map(guide => Freedom(guide, at)).Bind(initial => Motions.Tail.FoldM(initial, (held, motion) =>
                held.IsNone ? IO.pure(held) : motion.Path(scope, at).Map(guide =>
                from left in held
                from right in Freedom(guide, at)
                from aligned in (left, right) switch {
                    (GuideConstraint.OnLine a, GuideConstraint.OnLine b) => a.Line.Direction.IsParallelTo(b.Line.Direction) is not 0
                        ? Some(left) : new GuideConstraint.OnPlane(new Plane(at, a.Line.Direction, b.Line.Direction)),
                    (GuideConstraint.OnPlane a, GuideConstraint.OnLine b) when b.Line.Direction.IsPerpendicularTo(a.Plane.ZAxis) => left,
                    (GuideConstraint.OnLine a, GuideConstraint.OnPlane b) when a.Line.Direction.IsPerpendicularTo(b.Plane.ZAxis) => right,
                    (GuideConstraint.OnPlane a, GuideConstraint.OnPlane b) when a.Plane.ZAxis.IsParallelTo(b.Plane.ZAxis) is not 0 => left,
                    _ => None,
                }
                select aligned))),
            _ => IO.pure(Option<GuideConstraint>.None),
        };

    private static Option<GuideConstraint> Freedom(Option<GuideConstraint> constraint, Point3d at)
        => constraint.Bind(held => held switch {
            GuideConstraint.OnLine { Line: var line } when line.Length > Rhino.RhinoMath.ZeroTolerance
                => Some<GuideConstraint>(new GuideConstraint.OnLine(new Line(at, line.Direction))),
            GuideConstraint.OnPlane or GuideConstraint.OnCircle { Circle.IsValid: true } or GuideConstraint.OnArc { Arc.IsValid: true }
                => held.Frame(at).Map<GuideConstraint>(static plane => new GuideConstraint.OnPlane(plane)),
            GuideConstraint.OnGeometry { Geometry: Curve curve } when curve.TryGetPlane(out Plane flat) && flat.IsValid
                => new GuideConstraint.OnPlane(flat with { Origin = at }),
            GuideConstraint.OnLine or GuideConstraint.OnCircle or GuideConstraint.OnArc or GuideConstraint.OnGeometry
                or GuideConstraint.OnSphere or GuideConstraint.OnCylinder or GuideConstraint.OnConstructionPlane or GuideConstraint.OnTargetPlane
                or GuideConstraint.OnVirtualPlane => None,
        });

    // --- [WRITES]

    internal IO<(PointRequest Request, Func<PointPick, IO<Unit>> Commit)> Requested(
        Rhino.RhinoDoc doc, ScalarScope scope, Point3d anchor, PickMoment moment, Func<IO<Unit>, IO<Unit>> together, Option<SolvedTheme> theme,
        Option<Func<Seq<(Key Key, Seq<double> Values)>, IO<Unit>>> feedback = default)
        => Guide.Constraint.Match(Some: static guide => IO.pure(Some(guide)), None: () => Path(scope, anchor))
            .Map(path => Request(doc, scope, anchor, moment, together, theme, path, feedback));

    private (PointRequest Request, Func<PointPick, IO<Unit>> Commit) Request(
        Rhino.RhinoDoc doc, ScalarScope scope, Point3d anchor, PickMoment moment, Func<IO<Unit>, IO<Unit>> together, Option<SolvedTheme> theme,
        Option<GuideConstraint> path, Option<Func<Seq<(Key Key, Seq<double> Values)>, IO<Unit>>> feedback) {
        Point3d basis = Base.Map(place => place.Value(scope)).IfNone(anchor);
        Option<Vector3d> direction = path.Bind(constraint => constraint switch {
            GuideConstraint.OnLine line => Some(line.Line.UnitTangent),
            GuideConstraint.OnGeometry { Geometry: Curve curve } when curve.ClosestPoint(anchor, out double at) => Some(curve.TangentAt(at)),
            _ => None,
        });

        IO<Unit> Follow(Point3d point, Option<System.Drawing.Point> window, Option<PointSnap> snap, Option<ViewFrame> view, HeldKey keys, bool typed, EditPhase phase)
            => together(view.Match(
                Some: frame => Viewports.With(doc, frame.Viewport, active => Settled(point, window, snap, Some(active.Viewport), keys, typed, phase)),
                None: () => Settled(point, window, snap, None, keys, typed, phase)));

        IO<Unit> Settled(Point3d point, Option<System.Drawing.Point> window, Option<PointSnap> snap, Option<RhinoViewport> view, HeldKey keys, bool typed, EditPhase phase) {
            KeyModifiers modifiers = HeldKeys.Modifiers(keys);
            ScalarScope held = scope with { Held = () => modifiers };
            return (typed || snap.Exists(static captured => captured.Mode is not OsnapModes.None || captured.At.IsSome)
                ? Some(point)
                : from port in view
                  from client in window
                  where !SnapCurves.IsEmpty && Guide.Permits.HasFlag(GuidePermits.ObjectSnap)
                  from candidate in ClosestSnap(held, basis, point, port, client)
                  select candidate).Match(
                Some: candidate => Moved(held, anchor, candidate, phase, snapped: true, feedback: feedback),
                None: () => (from port in view
                             from client in window
                             from write in ScrubAt(held, anchor, direction, port, client, theme, phase, feedback)
                             select write).IfNone(() =>
                    (from port in view
                     from constraint in path
                     where GridSnap && !keys.HasFlag(HeldKey.Option)
                     from project in Grid(DraftingAids.Current(port), constraint, direction)
                     select project(point)).Match(
                        Some: candidate => Moved(held, anchor, candidate, phase, snapped: true, feedback: feedback),
                        None: () => Moved(held, anchor, point, phase, ruling: view.Map(port => (port, keys)), feedback: feedback)));
        }

        return (new PointRequest {
            Guide = Guide with { Constraint = path },
            Base = Some(basis),
            Distance = Distance,
            On = moment,
            SnapPoints = SnapPoints,
            ConstructionPoints = ConstructionPoints,
            Handlers = [PointHandler.MouseMove(move => Follow(move.At, move.WindowPoint, move.Snap, Some(move.View), move.Keys, move.Typed.IsSome, EditPhase.Preview))],
        }, pick => HeldKeys.Read.Bind(keys => Follow(pick.Point, pick.WindowPoint, pick.Snap, pick.View, keys, pick.WindowPoint.IsNone, EditPhase.Commit)));
    }

    private Option<Func<Point3d, Point3d>> Grid(DraftingAids aids, GuideConstraint path, Option<Vector3d> direction)
        => path switch {
            GuideConstraint.OnPlane { Plane: var plane } => aids.Lattice(plane).Map<Func<Point3d, Point3d>>(lattice => point =>
                lattice.Plane.RemapToPlaneSpace(point, out Point3d local)
                    ? lattice.Plane.PointAt(Rounded(local.X, lattice.Spacing), Rounded(local.Y, lattice.Spacing), local.Z) : point),
            GuideConstraint.OnLine or GuideConstraint.OnGeometry { Geometry: Curve } when Motions is [Motion.Translate or Motion.Along]
                && (path is not GuideConstraint.OnGeometry { Geometry: Curve curve } || curve.IsLinear())
                => direction.Bind(aids.Lattice).Map<Func<Point3d, Point3d>>(line => point => {
                    double at = line.ClosestParameter(point);
                    return point + (Rounded(at) - at) * line.Direction;
                }),
            _ => None,
        };

    private Option<IO<Unit>> ScrubAt(ScalarScope scope, Point3d anchor, Option<Vector3d> direction, RhinoViewport viewport,
        System.Drawing.Point at, Option<SolvedTheme> theme, EditPhase phase, Option<Func<Seq<(Key Key, Seq<double> Values)>, IO<Unit>>> feedback)
        => from _ in Scrub
           from motion in Motions.Head
           from encoding in BoundComponents.For(motion.By).ToOption()
           let origin = viewport.WorldToClient(anchor)
           let tangent = direction.Map(along => viewport.WorldToClient(anchor + along) - origin).IfNone(Vector2d.Zero)
           let reversed = motion.Spans.Head.Exists(span => span.To.Value(scope) < span.From.Value(scope))
               ^ (motion is Motion.Along slide && slide.Rail.To.Value(scope) < slide.Rail.From.Value(scope))
           let axis = tangent.Length > Rhino.RhinoMath.ZeroTolerance ? tangent * ((reversed ? -1d : 1d) / tangent.Length) : new Vector2d(1d, 0d)
           let delta = (new Point2d(at.X, at.Y) - origin) / (viewport.ParentView?.DisplayPipeline.DpiScale ?? 1d)
           let travel = new Point3d(scope.Component(motion.By, 0), delta * axis, double.Abs(delta.X * axis.Y - delta.Y * axis.X))
           select (from reading in IO.lift(ScrubReading(travel, theme))
                   let retained = encoding.Values.Tail
                   from edit in IO.lift(encoding.Written([reading.Value.At, .. retained], phase))
                   from sent in feedback.Map(show => show([(motion.By.Key, reading.Requested.Cons(retained))])).IfNone(unitIO) >> edit
                   select unit);

    private static double Rounded(double value, double spacing = 1d) => spacing * double.Round(value / spacing, MidpointRounding.AwayFromZero);

    private Option<Point3d> ClosestSnap(ScalarScope scope, Point3d origin, Point3d point, RhinoViewport port, System.Drawing.Point client) {
        Point2d cursor = new(client.X, client.Y);
        double radius = ModelAidSettings.OsnapPickboxRadius * (port.ParentView?.DisplayPipeline.DpiScale ?? 1d);
        Plane plane = port.ConstructionPlane();
        return Closest(SnapCurves.Bind(curve => curve.Candidates(scope, origin, point, plane)), radius * radius,
            candidate => port.WorldToClient(candidate) is { IsValid: true } projected ? projected.DistanceToSquared(cursor) : double.PositiveInfinity);
    }

    private static Option<T> Closest<T>(Seq<T> candidates, double radius, Func<T, double> distance) where T : struct
        => candidates.Map(value => (Value: Some(value), Distance: distance(value))).Filter(hit => hit.Distance <= radius)
            .DefaultIfEmpty().MinBy(static hit => hit.Distance).Value;

    internal IO<Unit> Moved(ScalarScope scope, Point3d start, Point3d end, EditPhase phase, bool snapped = false,
        Option<(RhinoViewport Viewport, HeldKey Keys)> ruling = default, Option<Func<Seq<(Key Key, Seq<double> Values)>, IO<Unit>>> feedback = default)
        => phase == EditPhase.Begin || phase == EditPhase.Cancel
            ? Motions.IterM(motion => motion.By.Read(new PhaseEdit(motion.By, phase)))
            : IO.lift(Motions.Map(static (motion, index) => (Motion: motion, Index: index))
                    .FoldM(new Draft(scope, start, end, [], []), (outer, step) => Carried(outer, step, phase, snapped, ruling)).As())
                .Bind(outer => feedback.Map(show => show(outer.Requested)).IfNone(unitIO) >> outer.Writes.IterM(identity));

    private readonly record struct Draft(ScalarScope Scope, Point3d Start, Point3d End, Seq<IO<Unit>> Writes, Seq<(Key Key, Seq<double> Values)> Requested);

    private sealed record PhaseEdit(Bound Bound, EditPhase Phase) : IShapeReader<IO<Unit>> {
        public IO<Unit> Read<T>() where T : notnull => ((Bound<T>)Bound).Edited(new Edit<T>(Phase, static value => value));
    }

    private Fin<Draft> Carried(Draft outer, (Motion Motion, int Index) step, EditPhase phase, bool snapped, Option<(RhinoViewport Viewport, HeldKey Keys)> ruling)
        => from codec in BoundComponents.For(step.Motion.By)
           let rows = codec.Rows
           from asked in step.Motion.Moved(outer.Scope, outer.Start, outer.End, snapped)
           let last = step.Index == Motions.Count - 1
           let values = asked.Map((value, index) =>
               (last && rows.Count is 1 ? ruling.Bind(active => Ruling.Map(rule =>
                    Ruled(step.Motion, outer.Scope, outer.Start, rows[index], value, active, rule))) : None)
               .IfNone(() => rows[index].Scale.Nearest(value).At)).ToArray()
           from write in codec.Written(values, phase)
           let moved = Holding(outer.Scope, step.Motion.By, values)
           from carried in last
               ? (outer.Start, outer.End)
               : (Returned(step.Motion, outer.Scope), Returned(step.Motion, moved))
                   .Apply((before, after) => (Start: before * outer.Start, End: after * outer.End)).As()
           select new Draft(moved, carried.Start, carried.End, outer.Writes.Add(write), outer.Requested.Add((step.Motion.By.Key, asked)));

    private static ScalarScope Holding(ScalarScope scope, Bound by, double[] values)
        => scope with { Component = (bound, index) => ReferenceEquals(bound, by) ? values[index] : scope.Component(bound, index) };

    private static double Ruled(Motion motion, ScalarScope scope, Point3d start, ComponentRow row,
        double asked, (RhinoViewport Viewport, HeldKey Keys) active, (Seq<Graduation> Steps, bool Enabled) ruling) {
        Scale scale = row.Scale;
        double inside = scale.Nearest(asked).At;
        return active.Keys.HasFlag(HeldKey.Option) || inside != asked ? inside : Graduated();

        double Graduated() {
            bool coarse = active.Keys.HasFlag(HeldKey.Shift);
            Option<Point3d> startLocal = Returned(motion, scope).ToOption().Map(inverse => inverse * start);
            Point2d Project(double value)
                => (from local in startLocal
                    from trial in motion.Placed(Holding(scope, motion.By, [value])).ToOption()
                    select active.Viewport.WorldToClient(trial * local)).IfNone(Point2d.Unset);
            Point2d cursor = Project(inside);
            double dpi = active.Viewport.ParentView?.DisplayPipeline.DpiScale ?? 1f;
            double Distance(double value) => cursor.IsValid && Project(value) is { IsValid: true } projected ? cursor.DistanceTo(projected) / dpi : double.PositiveInfinity;
            Option<double> landmark = coarse ? None : Closest(scale.Landmarks.Map(mark => scale.Signed ? double.CopySign(mark.At, inside) : mark.At), 8d, Distance);
            return landmark.IfNone(() => ruling.Enabled || coarse
                ? ruling.Steps.Find(tick => {
                    double adjacent = scale.Nearest(inside + tick.Step).At == inside + tick.Step ? inside + tick.Step : inside - tick.Step;
                    double distance = Distance(adjacent);
                    return scale.Nearest(adjacent).At == adjacent && double.IsFinite(distance) && distance >= (coarse ? 56d : 12d);
                }).Map(tick => scale.Nearest(scale.Origin + tick.Step * double.Round((inside - scale.Origin) / tick.Step, MidpointRounding.AwayFromZero)).At).IfNone(inside)
                : inside);
        }
    }

    private static Fin<Transform> Returned(Motion motion, ScalarScope scope)
        => motion.Placed(scope).Bind(static placed => placed.TryGetInverse(out Transform inverse) ? Fin.Succ(inverse) : Fault.Of(RhinoReason.Declined, placed));
}
