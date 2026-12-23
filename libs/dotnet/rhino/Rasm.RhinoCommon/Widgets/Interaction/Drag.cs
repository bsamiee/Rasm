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

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DragReading(Bound Binding, Seq<double> Initial, Seq<double> Requested, Seq<double> Resolved);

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
    internal Option<Primitive.Ruler> Ruler { get; init; }

    public bool GridSnap { get; init; }
    public bool AcrossViewports { get; init; }
    public Option<(Seq<Graduation> Steps, bool Enabled)> Ruling { get; init; }

    public Drag Lanes(Seq<Factor> steps, Metric pitch) => this with { Scrub = Some((steps.Strict(), pitch)) };

    internal Fin<double> Scrubbed(Point3d motion, Option<SolvedTheme> theme)
        => from lanes in Scrub.ToFin(Fault.Of(RhinoReason.Missing, this))
           from points in (theme.Map(held => held.Points(lanes.Pitch)) | (lanes.Pitch is Metric.Points absolute ? Some(absolute.Value) : Option<float>.None))
               .ToFin(Fault.Of(RhinoReason.Missing, lanes.Pitch))
           from pitch in Factor.Validated(points)
           from bound in Motions.Last.ToFin(Fault.Of(RhinoReason.Missing, Motions))
           from rows in bound.By.Rows
           from row in rows.Head.ToFin(Fault.Of(RhinoReason.Missing, bound.By.Key))
           from scalar in Fault.Unless(rows.Count is 1, RhinoReason.Unsupported, bound.By.Key)
           from reading in row.Scale.Scrubbed(motion.X, motion.Y, motion.Z, pitch, pitch, lanes.Steps)
           select reading.Requested;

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
            AcrossViewports = AcrossViewports || shared.AcrossViewports,
            Ruling = Ruling | shared.Ruling,
            Ruler = Ruler | shared.Ruler,
        };

    // --- [PATHS]

    private IO<Option<GuideConstraint>> Path(ScalarScope scope, Point3d at)
        => Motions is [var motion] ? motion.Path(scope, at)
            : Motions.MapM(step => step.Path(scope, at).Map(static guide => guide.Map(Directions).IfNone([])))
                .Map(spans => spans.ForAll(static span => !span.IsEmpty) ? Motion.Spanned(at, spans.Bind(identity)) : None);

    private static Seq<Vector3d> Directions(GuideConstraint constraint)
        => constraint switch {
            GuideConstraint.OnLine { Line: { IsValid: true, Length: > Rhino.RhinoMath.ZeroTolerance } line } => Seq(line.UnitTangent),
            GuideConstraint.OnPlane { Plane: { IsValid: true } plane } => Seq(plane.XAxis, plane.YAxis),
            GuideConstraint.OnCircle { Circle: { IsValid: true } circle } => Seq(circle.Plane.XAxis, circle.Plane.YAxis),
            GuideConstraint.OnArc { Arc: { IsValid: true } arc } => Seq(arc.Plane.XAxis, arc.Plane.YAxis),
            GuideConstraint.OnGeometry { Geometry: Curve curve } when curve.IsLinear()
                && curve.TangentAtStart is { IsValid: true, Length: > Rhino.RhinoMath.ZeroTolerance } tangent => Seq(tangent),
            GuideConstraint.OnGeometry { Geometry: Curve curve } when curve.TryGetPlane(out Plane flat) && flat.IsValid
                => Seq(flat.XAxis, flat.YAxis),
            GuideConstraint.OnLine or GuideConstraint.OnArc or GuideConstraint.OnCircle or GuideConstraint.OnPlane
                or GuideConstraint.OnSphere or GuideConstraint.OnCylinder or GuideConstraint.OnGeometry
                or GuideConstraint.OnConstructionPlane or GuideConstraint.OnTargetPlane or GuideConstraint.OnVirtualPlane => [],
        };

    // --- [REQUESTS]

    private readonly record struct Pointer(Point3d At, Option<System.Drawing.Point> Parent, Option<PointSnap> Snap, Option<ViewFrame> View, HeldKey Keys, bool Typed) {
        internal bool Exact => Typed || Snap.Exists(static snap => snap.Mode is not OsnapModes.None || snap.At.IsSome);
    }

    private sealed record PointerReading(PointMove Pointer, Seq<DragReading> Values, Option<Transform> Preview);

    internal IO<(PointRequest Request, Func<PointPick, IO<Unit>> Commit)> Requested(
        Rhino.RhinoDoc doc, ScalarScope scope, Point3d anchor, PickMoment moment, Func<IO<Unit>, IO<Unit>> together, Option<SolvedTheme> theme,
        Option<Func<Seq<(Key Key, Seq<double> Values)>, IO<Unit>>> feedback = default,
        Option<(Guid Viewport, Point2d Client, double Dpi, Option<Point3d> Surface)> contact = default, Seq<Motion> carriers = default)
        => (from supported in IO.lift(() => Fault.Unless(Pressure.IsNone, RhinoReason.Unsupported, Pressure))
            from pressed in IO.lift(() => AtPress(scope, carriers))
            from placement in IO.lift(() => Motion.Placement(pressed.Scope, Carriers(carriers)))
            from inverse in IO.lift(Returned(placement))
            from start in IO.lift(() => (contact.Bind(static held => held.Surface).Filter(static at => at.IsValid) | Conversions.Present(anchor))
                .ToFin(Fault.Of(RhinoReason.Invalid, anchor)))
            from motions in Motions.MapM(motion => motion.Captured(pressed.Scope))
            let drag = pressed.Drag with { Motions = motions }
            from path in Guide.Constraint.Match(Some: static guide => IO.pure(Some(guide)),
                None: () => drag.Path(pressed.Scope, inverse * start).Bind(guide =>
                    guide.Traverse(value => WorldGuide(value, placement)).As()))
            let direction = path.Bind(constraint => Direction(constraint, start))
            from scrub in contact.Filter(_ => Scrub.IsSome).Traverse(held => Viewports.With(doc, new ViewportTarget.Id(held.Viewport),
                active => IO.lift(() => Viewports.Screen(active.Viewport).Map(screen => (held.Client, Axis: drag.Axis(pressed.Scope, start, placement, inverse, screen), held.Dpi))
                    .ToFin(Fault.Of(RhinoReason.Unavailable, held.Viewport))))).As()
            from current in atomIO(Option<PointerReading>.None)
            select drag.Request(doc, pressed.Scope, start, moment, together, theme, path, feedback, current,
                placement, inverse, direction, contact.Filter(_ => !AcrossViewports || Scrub.IsSome)
                    .Map(static held => (ViewportTarget)new ViewportTarget.Id(held.Viewport)), scrub)).OnMainThread;

    internal Seq<Motion> Carriers(Seq<Motion> motions)
        => motions.Filter(held => !Motions.Exists(motion => ReferenceEquals(motion, held))).Strict();

    private static IO<GuideConstraint> WorldGuide(GuideConstraint constraint, Transform placement) {
        return placement.IsIdentity ? IO.pure(constraint) : constraint switch {
            GuideConstraint.OnLine { Line: var line } => IO.pure<GuideConstraint>(new GuideConstraint.OnLine(new Line(placement * line.From, placement * line.To))),
            GuideConstraint.OnPlane plane => IO.lift(() => PlacedPlane(plane)),
            GuideConstraint.OnCircle { Circle: var circle } => Geometry(circle.ToNurbsCurve),
            GuideConstraint.OnArc { Arc: var arc } => Geometry(arc.ToNurbsCurve),
            GuideConstraint.OnSphere { Sphere: var sphere } => Geometry(sphere.ToNurbsSurface),
            GuideConstraint.OnGeometry { Geometry: var geometry } => Geometry(geometry.Duplicate),
            GuideConstraint.OnCylinder or GuideConstraint.OnConstructionPlane or GuideConstraint.OnTargetPlane or GuideConstraint.OnVirtualPlane
                => IO.fail<GuideConstraint>(Fault.Of(RhinoReason.Unsupported, constraint)),
        };

        Fin<GuideConstraint> PlacedPlane(GuideConstraint.OnPlane guide) {
            Plane plane = guide.Plane;
            return plane.Transform(placement) ? guide with { Plane = plane } : Fault.Of(RhinoReason.Declined, placement);
        }

        IO<GuideConstraint> Geometry(Func<GeometryBase> build)
            => Scopes.Acquired(IO.lift(build)).Bind(shape => Calls.Accepted(() => shape.Transform(placement))
                .Map<GuideConstraint>(_ => new GuideConstraint.OnGeometry(shape)));
    }

    private Seq<(Scalar When, Bound Of)> ActiveJoins(ScalarScope scope)
        => Joins.Filter(joined => joined.Of.Settable && Scalar.Equal(joined.When.Value(scope), 1d)).Strict();

    internal Fin<(Drag Drag, ScalarScope Scope)> AtPress(ScalarScope scope, Seq<Motion> carriers = default) {
        Drag drag = this with { Joins = ActiveJoins(scope).Map(static joined => (When: (Scalar)1d, joined.Of)).Strict() };
        return drag.Bindings(carriers).TraverseM(BoundComponents.For).As().Map(codecs => {
            HashMap<Key, Seq<double>> values = toHashMap(codecs.Map(codec => (codec.Bound.Key, Initial(scope, codec))));
            double At(Bound binding, int index) => values.Find(binding.Key).Bind(parts => parts.At(index))
                .IfNone(() => scope.InitialComponent.IfNone(scope.Component)(binding, index));
            return (drag, scope with { Component = At, InitialComponent = Some<Func<Bound, int, double>>(At) });
        });
    }

    private (PointRequest Request, Func<PointPick, IO<Unit>> Commit) Request(
        Rhino.RhinoDoc doc, ScalarScope scope, Point3d start, PickMoment moment, Func<IO<Unit>, IO<Unit>> together, Option<SolvedTheme> theme,
        Option<GuideConstraint> path, Option<Func<Seq<(Key Key, Seq<double> Values)>, IO<Unit>>> feedback, Atom<Option<PointerReading>> current,
        Transform placement, Transform inverse, Option<Vector3d> direction, Option<ViewportTarget> captured,
        Option<(Point2d Client, Vector2d Axis, double Dpi)> scrub) {
        Option<Point3d> basis = Base.Map(place => place.Value(scope));
        Seq<Guid> previews = toSeq(Previews.Distinct()).Strict();
        Point3d origin = inverse * start;

        IO<Seq<DragReading>> Read(Pointer pointer, Option<PointerReading> previous)
            => IO.lift(() => Fault.Unless(captured.ForAll(id => pointer.View.Exists(frame => frame.Viewport == id)),
                    RhinoReason.Declined, pointer.View))
                .Bind(_ => {
                    Seq<DragReading> retained = previous.Map(static sample => sample.Values).IfNone([]);
                    return pointer.View.Match(
                        Some: frame => Viewports.With(doc, frame.Viewport, active => IO.lift(() => Resolve(pointer, Some(active.Viewport), retained))),
                        None: () => IO.lift(() => Resolve(pointer, None, retained)));
                });

        Fin<Seq<DragReading>> Resolve(Pointer pointer, Option<RhinoViewport> view, Seq<DragReading> previous) {
            KeyModifiers modifiers = HeldKeys.Modifiers(pointer.Keys);
            ScalarScope held = scope with { Held = () => modifiers };
            Option<(RhinoViewport Viewport, ViewportScreen Screen, Point2d Client, double Dpi)> client =
                from port in view
                from screen in Viewports.Screen(port)
                from parent in pointer.Parent.Filter(static at => at.X is not Rhino.RhinoMath.UnsetIntIndex && at.Y is not Rhino.RhinoMath.UnsetIntIndex)
                select (port, screen, Viewports.ToLocal(screen.Port, new Point2d(parent.X, parent.Y)), Dpi(port));
            Option<Point3d> snapped = pointer.Exact
                ? Some(pointer.At)
                : client.Filter(_ => !SnapCurves.IsEmpty && Guide.Permits.HasFlag(GuidePermits.ObjectSnap))
                    .Bind(at => ClosestSnap(held, basis.IfNone(start), pointer.At, at.Viewport, at.Screen, at.Client, at.Dpi));
            return snapped.Map(at => At(at, exact: true)).IfNone(() =>
                Scrub.IsSome && pointer.Parent.IsSome
                ? (from at in client.ToFin(Fault.Of(RhinoReason.Declined, pointer.View))
                   from input in (scrub || at.Screen.Project(start).Map(atStart => (Client: atStart, Axis: Axis(held, start, placement, inverse, at.Screen), at.Dpi)))
                       .ToFin(Fault.Of(RhinoReason.Declined, start))
                   select (input.Axis, Delta: (at.Client - input.Client) / input.Dpi))
                    .Bind(move => ScrubAt(held, move.Axis, move.Delta, theme))
                :
                    (from port in view
                     from constraint in path
                     where GridSnap && !pointer.Keys.HasFlag(HeldKey.Option)
                     from project in Grid(DraftingAids.Current(port), constraint, direction)
                     select project(pointer.At)).Match(Some: at => At(at, exact: true), None: () => At(pointer.At, exact: false)));

            Fin<Seq<DragReading>> At(Point3d at, bool exact)
                => Solved(held, origin, inverse * at, exact, view.Map(port => (port, pointer.Keys, placement)), previous, basis.Map(point => inverse * point));
        }

        IO<Unit> Preview(PointMove move)
            => (from previous in current.ValueIO
                from readings in Read(new Pointer(move.At, move.WindowPoint, move.Snap, move.View, move.Keys, move.Typed.IsSome), previous)
                from written in together(Applied(readings, EditPhase.Preview, feedback))
                let shown = previews.IsEmpty ? None : Displacement(scope, readings).ToOption().Map(transform => placement * transform * inverse)
                from kept in current.SwapIO(_ => Some(new PointerReading(move, readings, shown)))
                select unit) | @catch(static error => error.Only(RhinoReason.Declined), static _ => unitIO);

        IO<Unit> Commit(PointPick pick)
            => from keys in HeldKeys.Read
               from observed in current.ValueIO
               let matching = observed.Filter(sample => Matches(pick, keys, sample.Pointer))
               from readings in matching.Match(
                   Some: static sample => IO.pure(sample.Values),
                   None: () => Read(new Pointer(pick.Point, pick.WindowPoint, pick.Snap, pick.View, keys, pick.GotDefault || pick.WindowPoint.IsNone), observed))
               from applied in together(Applied(readings, EditPhase.Commit, feedback))
               select unit;

        static bool Matches(PointPick pick, HeldKey keys, PointMove sample)
            => pick.WindowPoint == Some(sample.WindowPoint) && pick.View.Exists(view => view.Viewport == sample.View.Viewport)
                && !pick.GotDefault && pick.Snap == sample.Snap && HeldKeys.Modifiers(keys) == HeldKeys.Modifiers(sample.Keys)
                && sample.At == pick.Point && sample.Resolved == pick.Resolved;

        PointHandler painted = PointHandler.DynamicDraw(args => current.ValueIO.Bind(held =>
            held.Bind(static sample => sample.Preview).Filter(static moved => !moved.IsIdentity)
                .Map(moved => IO.lift(() => previews.Iter(id => Optional(doc.Objects.FindId(id)).Iter(obj => args.Display.DrawObject(obj, moved)))))
                .IfNone(unitIO)));

        return (new PointRequest {
            Guide = Guide with { Constraint = path },
            Base = basis | Some(start),
            Distance = Distance,
            On = moment,
            SnapPoints = SnapPoints,
            ConstructionPoints = ConstructionPoints,
            Handlers = previews.IsEmpty ? [PointHandler.MouseMove(Preview)] : [PointHandler.MouseMove(Preview), painted],
        }, Commit);
    }

    private static Option<Vector3d> Direction(GuideConstraint constraint, Point3d anchor)
        => constraint switch {
            GuideConstraint.OnLine { Line: { IsValid: true, Length: > Rhino.RhinoMath.ZeroTolerance } line } => Conversions.Present(line.UnitTangent),
            GuideConstraint.OnCircle { Circle: var circle } when circle.ClosestParameter(anchor, out double at)
                => Conversions.Present(circle.TangentAt(at)),
            GuideConstraint.OnArc { Arc: { IsValid: true } arc } => Conversions.Present(arc.TangentAt(arc.ClosestParameter(anchor))),
            GuideConstraint.OnGeometry { Geometry: Curve curve } when curve.ClosestPoint(anchor, out double at) => Conversions.Present(curve.TangentAt(at)),
            GuideConstraint.OnLine or GuideConstraint.OnArc or GuideConstraint.OnCircle or GuideConstraint.OnPlane
                or GuideConstraint.OnSphere or GuideConstraint.OnCylinder or GuideConstraint.OnGeometry
                or GuideConstraint.OnConstructionPlane or GuideConstraint.OnTargetPlane or GuideConstraint.OnVirtualPlane => None,
        };

    private Option<Func<Point3d, Point3d>> Grid(DraftingAids aids, GuideConstraint path, Option<Vector3d> direction)
        => path switch {
            GuideConstraint.OnPlane { Plane: var plane } when Motions.Count > 1 || Motions is [Motion.Translate { Axes.Single: false }]
                => aids.Lattice(plane).Map<Func<Point3d, Point3d>>(static lattice => point =>
                    lattice.Plane.RemapToPlaneSpace(point, out Point3d local)
                        ? lattice.Plane.PointAt(Rounded(local.X, lattice.Spacing), Rounded(local.Y, lattice.Spacing), local.Z) : point),
            GuideConstraint.OnLine or GuideConstraint.OnGeometry { Geometry: Curve }
                when Motions is [Motion.Translate { Axes.Single: true } or Motion.Along]
                    && (path is not GuideConstraint.OnGeometry { Geometry: Curve curve } || curve.IsLinear())
                => direction.Bind(aids.Lattice).Map<Func<Point3d, Point3d>>(static line => point => {
                    double at = line.ClosestParameter(point);
                    return point + (Rounded(at) - at) * line.Direction;
                }),
            GuideConstraint.OnLine or GuideConstraint.OnArc or GuideConstraint.OnCircle or GuideConstraint.OnPlane
                or GuideConstraint.OnSphere or GuideConstraint.OnCylinder or GuideConstraint.OnGeometry
                or GuideConstraint.OnConstructionPlane or GuideConstraint.OnTargetPlane or GuideConstraint.OnVirtualPlane => None,
        };

    private Vector2d Axis(ScalarScope scope, Point3d start, Transform placement, Transform inverse, ViewportScreen screen)
        => (from motion in Motions is [var single] && !single.MovesPlane
                && BoundComponents.For(single.By).ToOption().Exists(static codec => codec.Count is 1) ? Some(single) : None
            let value = scope.InitialComponent.IfNone(scope.Component)(motion.By, 0)
            where Rhino.RhinoMath.IsValidDouble(value)
            from back in Returned(motion, scope).ToOption()
            from origin in screen.Project(start)
            select (motion, value, Local: back * (inverse * start), origin, Delta: 1e-3d * double.Max(1d, double.Abs(value))))
            .Bind(step => Perturb(step.motion, scope, placement, screen, step.Local, step.origin, step.value, step.Delta, sign: 1d)
                || Perturb(step.motion, scope, placement, screen, step.Local, step.origin, step.value, step.Delta, sign: -1d))
            .IfNone(new Vector2d(1d, 0d));

    private static Option<Vector2d> Perturb(Motion motion, ScalarScope scope, Transform placement, ViewportScreen screen,
        Point3d local, Point2d origin, double value, double delta, double sign)
        => from moved in motion.Placed(Holding(scope, motion.By, [value + sign * delta])).ToOption()
           from next in screen.Project(placement * moved * local)
           let tangent = (next - origin) * sign
           where tangent.Length > Rhino.RhinoMath.ZeroTolerance
           select tangent / tangent.Length;

    private Fin<Seq<DragReading>> ScrubAt(ScalarScope scope, Vector2d axis, Vector2d delta, Option<SolvedTheme> theme)
        => (from primary in Motions.Last.ToFin(Fault.Of(RhinoReason.Missing, Motions))
            let start = scope.InitialComponent.IfNone(scope.Component)(primary.By, 0)
            let travel = new Point3d(start, delta * axis, double.Abs(delta.X * axis.Y - delta.Y * axis.X))
            from value in Scrubbed(travel, theme)
            select (primary.By, value)).Bind(entry => Typed(scope, entry.By, entry.value));

    private static double Rounded(double value, double spacing = 1d) => spacing * double.Round(value / spacing, MidpointRounding.AwayFromZero);

    private Option<Point3d> ClosestSnap(ScalarScope scope, Point3d origin, Point3d point, RhinoViewport port, ViewportScreen screen, Point2d cursor, double dpi) {
        Plane construction = port.ConstructionPlane();
        double radius = ModelAidSettings.OsnapPickboxRadius * dpi;
        return Closest(SnapCurves.Bind(curve => curve.Candidates(scope, origin, point, construction)), radius * radius,
            candidate => screen.Project(candidate).Map(projected => projected.DistanceToSquared(cursor)).IfNone(double.PositiveInfinity));
    }

    private static double Dpi(RhinoViewport viewport)
        => viewport.ParentView?.DisplayPipeline?.DpiScale is > 0f and < float.PositiveInfinity and var dpi ? dpi : 1d;

    private static Option<T> Closest<T>(Seq<T> candidates, double radius, Func<T, double> distance) where T : struct
        => candidates.Map(value => (Value: Some(value), Distance: distance(value))).Filter(hit => hit.Distance <= radius)
            .DefaultIfEmpty().MinBy(static hit => hit.Distance).Value;

    // --- [SOLVING]

    internal IO<Unit> Moved(ScalarScope scope, Point3d start, Point3d end, EditPhase phase, bool snapped = false,
        Option<(RhinoViewport Viewport, HeldKey Keys)> ruling = default, Option<Func<Seq<(Key Key, Seq<double> Values)>, IO<Unit>>> feedback = default,
        Seq<Motion> carriers = default)
        => phase == EditPhase.Begin || phase == EditPhase.Cancel
            ? (this with { Joins = ActiveJoins(scope) }).Bindings().Filter(static binding => binding.Settable)
                .IterM(binding => binding.Read(new PhaseEdit(binding, phase)))
            : IO.lift(() => FromWorld(scope, start, end, snapped, carriers, ruling)).Bind(rows => Applied(rows, phase, feedback));

    internal Fin<Seq<StagedEdit>> Prepared(ScalarScope scope, Point3d start, Point3d end, Seq<Motion> carriers)
        => FromWorld(scope, start, end, snapped: false, carriers)
            .Bind(static readings => Encoded(readings, static (codec, values) => codec.Prepared(values)));

    public Fin<Seq<DragReading>> Solve(ScalarScope scope, Point3d start, Point3d end, bool snapped = false, Seq<DragReading> previous = default,
        Seq<Motion> carriers = default)
        => FromWorld(scope, start, end, snapped, carriers, previous: previous);

    private Fin<Seq<DragReading>> FromWorld(ScalarScope scope, Point3d start, Point3d end, bool snapped, Seq<Motion> carriers,
        Option<(RhinoViewport Viewport, HeldKey Keys)> ruling = default, Seq<DragReading> previous = default)
        => (from supported in Fault.Unless(Pressure.IsNone, RhinoReason.Unsupported, Pressure)
            from captured in AtPress(scope, carriers)
            from outer in Motion.Placement(captured.Scope, Carriers(carriers))
            from inverse in Returned(outer)
            select (captured.Drag, captured.Scope, outer, inverse))
            .Bind(state => state.Drag.Solved(state.Scope, state.inverse * start, state.inverse * end, snapped,
                ruling.Map(held => (held.Viewport, held.Keys, state.outer)), previous, Base.Map(place => state.inverse * place.Value(state.Scope))));

    public Fin<Seq<DragReading>> Solve(ScalarScope scope, Bound binding, double requested)
        => AtPress(scope).Bind(captured => captured.Drag.Typed(captured.Scope, binding, requested));

    private Fin<Seq<DragReading>> Typed(ScalarScope scope, Bound binding, double requested)
        => (from writable in Fault.Unless(binding.Settable, RhinoReason.Declined, binding.Key)
            from scalar in Fault.Unless(binding is not Bound<Plane>, RhinoReason.Unsupported, binding.Key)
            from codec in BoundComponents.For(binding)
            from row in codec.Rows.Head.ToFin(Fault.Of(RhinoReason.Missing, binding.Key))
            let initial = Initial(scope, codec)
            from value in Conversions.Present(requested).ToFin(Fault.Of(RhinoReason.OutOfRange, requested))
            from represented in codec.Canonical(row.Scale.Nearest(value).At.Cons(initial.Tail))
            select new DragReading(binding, initial, value.Cons(initial.Tail), represented))
            .Bind(reading => Motions.IsEmpty || Motions.Exists(motion => motion.By.Key == binding.Key) ? Joined(scope, [reading]) : Seq(reading));

    internal IO<Unit> Entered(ScalarScope scope, Bound binding, double value, Option<Func<Seq<(Key Key, Seq<double> Values)>, IO<Unit>>> feedback)
        => IO.lift(() => Solve(scope, binding, value)).Bind(readings => Applied(readings, EditPhase.Commit, feedback));

    public Fin<Transform> Displacement(ScalarScope scope, Seq<DragReading> readings)
        => from initial in Motion.Placement(readings.Fold(scope, static (held, reading) => Holding(held, reading.Binding, reading.Initial)), Motions)
           from inverse in Returned(initial)
           let resolved = readings.Fold(scope, static (held, reading) => Holding(held, reading.Binding, reading.Resolved))
           from posed in Motion.Placement(resolved, Motions)
           select posed * inverse;

    private Fin<Seq<DragReading>> Solved(ScalarScope scope, Point3d start, Point3d end, bool snapped,
        Option<(RhinoViewport Viewport, HeldKey Keys, Transform Placement)> ruling, Seq<DragReading> previous, Option<Point3d> basis)
        => Motions.Map((motion, index) => (Motion: motion, Last: index == Motions.Count - 1))
            .FoldM(new Draft(scope, start, end, [], Transform.Identity, basis), (position, step) => Carried(position, step, snapped, ruling, previous)).As()
            .Bind(resolved => Joined(scope, toSeq(resolved.Readings.GroupBy(static row => row.Binding.Key).Select(static rows => rows.Last())).Strict()));

    private Seq<Bound> Bindings(Seq<Motion> carriers = default)
        => toSeq((Carriers(carriers).Map(static motion => motion.By) + Joins.Map(static joined => joined.Of) + Motions.Map(static motion => motion.By)).Rev()
            .DistinctBy(static binding => binding.Key)).Rev();

    private static Seq<double> Initial(ScalarScope scope, BoundComponents codec)
        => codec.Rows.Map((_, index) => scope.InitialComponent.IfNone(scope.Component)(codec.Bound, index)).Strict();

    private static IO<Unit> Applied(Seq<DragReading> readings, EditPhase phase, Option<Func<Seq<(Key Key, Seq<double> Values)>, IO<Unit>>> feedback)
        => from writes in IO.lift(Encoded(readings, (codec, values) => codec.Written(values, phase)))
           from written in feedback.Map(send => send(readings.Map(static row => (row.Binding.Key, row.Requested)))).IfNone(unitIO) >> writes.IterM(identity)
           select unit;

    private static Fin<Seq<T>> Encoded<T>(Seq<DragReading> readings, Func<BoundComponents, ReadOnlySpan<double>, Fin<T>> encode)
        => readings.Filter(static row => row.Binding.Settable).TraverseM(row => BoundComponents.For(row.Binding)
            .Bind(codec => encode(codec, row.Resolved.AsSpan()))).As();

    private readonly record struct Draft(ScalarScope Scope, Point3d Start, Point3d End, Seq<DragReading> Readings, Transform Placement, Option<Point3d> Base);

    private sealed record PhaseEdit(Bound Bound, EditPhase Phase) : IShapeReader<IO<Unit>> {
        public IO<Unit> Read<T>() where T : notnull => ((Bound<T>)Bound).Edited(new Edit<T>(Phase, static value => value));
    }

    private Fin<Draft> Carried(Draft outer, (Motion Motion, bool Last) step, bool snapped,
        Option<(RhinoViewport Viewport, HeldKey Keys, Transform Placement)> ruling, Seq<DragReading> previous)
        => (from codec in BoundComponents.For(step.Motion.By)
            let rows = codec.Rows
            let initial = Initial(outer.Scope, codec)
            let priorReading = previous.Find(row => row.Binding.Key == step.Motion.By.Key)
            let near = priorReading.Map(static row => row.Requested).IfNone([])
            from asked in step.Motion.By.Settable ? step.Motion.Moved(outer.Scope, outer.Start, outer.End, snapped, near, outer.Base) : initial
            from usable in Fault.Unless(asked.ForAll(Rhino.RhinoMath.IsValidDouble), RhinoReason.Declined, step.Motion.By.Key)
            let limited = step.Motion.MovesPlane switch {
                true when asked.Count == rows.Count && asked.Zip(rows).ForAll(static pair => pair.Second.Scale.Nearest(pair.First).Refusal.IsNone) => asked,
                true => priorReading.Map(static row => row.Resolved).IfNone(initial),
                false => asked.Map((value, index) =>
                    (!snapped && rows.Count is 1 ? ruling.Map(active =>
                        Ruled(step.Motion, outer.Scope, outer.Start, rows[index], value, (active.Viewport, active.Keys, active.Placement * outer.Placement), step.Last)) : None)
                    .IfNone(() => rows[index].Scale.Nearest(value).At)).Strict(),
            }
            from values in step.Motion.By.Settable ? codec.Canonical(limited) : asked
            let moved = Holding(outer.Scope, step.Motion.By, values)
            select outer with { Scope = moved, Readings = outer.Readings.Add(new DragReading(codec.Bound, initial, asked, values)) })
            .Bind(updated => step.Last ? updated :
                from prior in Returned(step.Motion, outer.Scope)
                from placed in step.Motion.Placed(updated.Scope)
                from after in Returned(placed)
                select updated with { Start = prior * outer.Start, End = after * outer.End, Placement = outer.Placement * placed, Base = outer.Base.Map(point => prior * point) });

    private static ScalarScope Holding(ScalarScope scope, Bound by, Seq<double> values)
        => scope with { Component = (bound, index) => bound.Key == by.Key ? values.At(index).IfNone(() => scope.Component(bound, index)) : scope.Component(bound, index) };

    private Fin<Seq<DragReading>> Joined(ScalarScope scope, Seq<DragReading> readings) {
        Seq<Bound> targets = toSeq(Joins.Map(static joined => joined.Of).Filter(static bound => bound.Settable).DistinctBy(static bound => bound.Key)
            .Where(bound => !readings.Exists(row => row.Binding.Key == bound.Key))).Strict();
        return (targets, readings) switch {
            ([_, ..], [.., var driver]) when driver.Binding.Settable && driver.Resolved.Count is 1 =>
                (from others in targets.TraverseM(BoundComponents.For).As()
                 from compatible in Fault.Unless(others.ForAll(static codec => codec.Count is 1), RhinoReason.Unsupported, driver.Binding.Key)
                 select others).Bind(others => Coupled(scope, readings.Take(readings.Count - 1), driver, others)),
            ([_, ..], [.., var driver]) => Fault.Of(RhinoReason.Unsupported, driver.Binding.Key),
            _ => readings,
        };
    }

    private static Fin<Seq<DragReading>> Coupled(ScalarScope scope, Seq<DragReading> kept, DragReading driver, Seq<BoundComponents> others) {
        return others.IsEmpty ? kept.Add(driver) :
            from codec in BoundComponents.For(driver.Binding)
            let driverScale = codec.Rows[0].Scale
            let requested = driver.Requested[0] - driver.Initial[0]
            let delta = Displacement(driverScale, driver.Initial[0], driver.Requested[0], driver.Resolved[0])
            let members = others.Add(codec).Map(held => (Codec: held, held.Rows[0].Scale, Initial: Initial(scope, held)[0])).Strict()
            from valid in Fault.Unless(members.ForAll(static member => Rhino.RhinoMath.IsValidDouble(member.Initial)), RhinoReason.Declined, driver.Binding.Key)
            let spans = members.Map(static member => Travel(member.Scale, member.Initial)).Strict()
            let low = spans.Max(static span => span.Bounds.Min)
            let high = spans.Min(static span => span.Bounds.Max)
            from _ in Fault.Unless(low <= high, RhinoReason.Declined, driver.Binding.Key)
            let fit = double.Clamp(delta, low, high)
            let gaps = spans.Choose(static span => span.Gap).Strict()
            from moved in Common(members, low, high, gaps, fit).ToFin(Fault.Of(RhinoReason.Declined, driver.Binding.Key))
            select kept + moved.Map(row => row.Binding.Key == driver.Binding.Key
                ? driver with { Resolved = row.Resolved }
                : row with { Requested = Seq(row.Initial[0] + requested) });

        static Option<Seq<DragReading>> Common(Seq<(BoundComponents Codec, Scale Scale, double Initial)> members,
            double low, double high, Seq<(double Min, double Max)> gaps, double fit) {
            return At(fit).Match(Some: static moved => Some(moved), None: () => toSeq(gaps.Bind(static gap => Seq(gap.Min, gap.Max)).Add(fit)
                    .Bind(at => members.Choose(member => Represented(member, at).ToOption().Map(static row => row.By)).Add(at))
                    .Distinct().Where(at => at != fit).OrderBy(at => double.Abs(at - fit))).Choose(At).Head);

            Option<Seq<DragReading>> At(double by)
                => by >= low && by <= high && gaps.ForAll(gap => by <= gap.Min || by >= gap.Max)
                    ? members.TraverseM(member => Represented(member, by)).As().ToOption().Filter(rows => rows.ForAll(row =>
                        Rhino.RhinoMath.EpsilonEquals(row.By, by, Rhino.RhinoMath.ZeroTolerance * double.Max(1d, double.Abs(row.Reading.Initial[0])))))
                        .Map(static rows => rows.Map(static row => row.Reading).Strict())
                    : None;
        }

        static Fin<(double By, DragReading Reading)> Represented((BoundComponents Codec, Scale Scale, double Initial) member, double by) {
            double requested = member.Initial + by;
            return member.Codec.Canonical(Seq(member.Scale.Nearest(requested).At)).Map(values =>
                (Displacement(member.Scale, member.Initial, requested, values[0]),
                 new DragReading(member.Codec.Bound, Seq(member.Initial), Seq(requested), values)));
        }
    }

    private static double Displacement(Scale scale, double initial, double requested, double resolved)
        => scale.Curve is ScaleCurve.Periodic { Period: > 0d and < double.PositiveInfinity and var turn }
            ? requested - initial - double.Ieee754Remainder(requested - resolved, turn)
            : resolved - initial;

    private static ((double Min, double Max) Bounds, Option<(double Min, double Max)> Gap) Travel(Scale scale, double start)
        => (scale.Curve, scale.Signed) switch {
            (ScaleCurve.Periodic, _) => ((double.NegativeInfinity, double.PositiveInfinity), None),
            (ScaleCurve.Linear or ScaleCurve.Log or ScaleCurve.SymmetricLog or ScaleCurve.Power, true) => ((-scale.High.At - start, scale.High.At - start),
                Conversions.Present(scale.Low.At > 0d, (-scale.Low.At - start, scale.Low.At - start))),
            (ScaleCurve.Linear or ScaleCurve.Log or ScaleCurve.SymmetricLog or ScaleCurve.Power, false) => ((scale.Low.At - start, scale.High.At - start), None),
        };

    private double Ruled(Motion motion, ScalarScope scope, Point3d start, ComponentRow row,
        double asked, (RhinoViewport Viewport, HeldKey Keys, Transform Placement) active, bool primary) {
        Scale scale = row.Scale;
        Limit held = scale.Nearest(asked);
        double inside = held.At;
        return active.Keys.HasFlag(HeldKey.Option) || held.Refusal.IsSome ? inside : Graduated();

        double Graduated() {
            bool coarse = active.Keys.HasFlag(HeldKey.Shift);
            Option<Primitive.Ruler> ruler = Ruler.Filter(held => held.SnapTo.Match(Some: bound => bound.Key == motion.By.Key, None: () => primary));
            bool uncalibrated = ruler.Exists(held => motion is Motion.Along { Rail: var track } && !motion.Spans.IsEmpty && held.Rail == track);
            Option<RailMapping> mapping = uncalibrated ? motion.Spans.Head.Map(span => new RailMapping(scale.Curve, row.Range, span.From, span.To)) : None;
            Option<Point3d> startLocal = Returned(motion, scope).ToOption().Map(inverse => inverse * start);
            Option<ViewportScreen> projection = Viewports.Screen(active.Viewport);
            Option<Point2d> Project(double value)
                => from local in startLocal
                   from trial in motion.Placed(Holding(scope, motion.By, [value])).ToOption()
                   from screen in projection
                   from projected in screen.Project(active.Placement * trial * local)
                   select projected;
            Option<Point2d> cursor = Project(inside);
            double dpi = Dpi(active.Viewport);
            double Distance(double value) => (from at in cursor from projected in Project(value) select at.DistanceTo(projected) / dpi).IfNone(double.PositiveInfinity);
            (Seq<Graduation> steps, bool adaptive, bool free) = (primary ? Ruling : None).Match(
                Some: static rule => (rule.Steps, rule.Enabled, !rule.Enabled),
                None: () => (ruler.Map(static held => held.Graduations).IfNone([]), false, false));
            Seq<double> ticks = adaptive ? steps.Bind(tick => tick.Marks.Choose(mark => {
                double station = mark.Value(scope);
                return Conversions.Present(mapping.Map(map => map.Reverse(scope, station)).IfNone(station));
            })) : [];
            Seq<double> marks = scale.Landmarks.Bind(mark => scale.Signed && mark.At is not 0d ? Seq(mark.At, -mark.At) : Seq(mark.At))
                + row.Resting.ToSeq() + ticks;
            Option<double> fallback = !free && !adaptive && scale.Step is > 0d and < double.PositiveInfinity ? Some(scale.Step) : None;
            return (coarse ? None : Closest(marks.Filter(value => scale.Nearest(value).Refusal.IsNone), ModelAidSettings.MousePickboxRadius, Distance))
                .IfNone(() => ((coarse || adaptive ? Increment() : None) || fallback).Map(Stepped).IfNone(inside));

            Option<double> Increment()
                => ruler.Match(
                    Some: held => (uncalibrated ? motion.Calibration(held.Rail, row) : Some(held.Rail)).Bind(track => {
                        (Scalar from, Scalar to) = held.Drawn.Map(drawn => mapping.Match(
                            Some: map => (map.Reverse(drawn.From), map.Reverse(drawn.To)),
                            None: () => drawn)).IfNone(() => track.Domain);
                        Interval domain = new(from.Value(scope), to.Value(scope));
                        return track.OnCurve<Option<double>>(scope, curve => Graduation.Fitted(steps, inside, dpi * (coarse ? held.Spacing : held.TickSpacing),
                            value => Fits(value, placed => At(track, curve, domain, placed)))).IfFail(None);
                    }),
                    None: () => Graduation.Fitted(steps, inside, dpi * (coarse ? 56d : 12d), value => Fits(value, Project)));

            Option<Point2d> Fits(double value, Func<double, Option<Point2d>> footprint)
                => scale.Nearest(value).Refusal.IsNone ? footprint(value) : None;

            Option<Point2d> At(Rail track, Curve curve, Interval domain, double value)
                => curve.IsClosed || (domain.IsValid && value >= domain.Min && value <= domain.Max)
                    ? projection.Bind(screen => track.Located(scope, curve, value).ToOption().Bind(frame => screen.Project(active.Placement * frame.Origin))) : None;

            double Stepped(double step) => scale.Nearest((scale.Curve, scale.Origin) switch {
                (ScaleCurve.Log, var origin) when scale.Low.At > 0d && origin is not 0d && inside is not 0d && double.IsNegative(origin) == double.IsNegative(inside)
                    && 1d + step / scale.Low.At is > 1d and < double.PositiveInfinity and var ratio
                    => origin * double.Pow(ratio, Rounded((double.Log(double.Abs(inside)) - double.Log(double.Abs(origin))) / double.Log(ratio))),
                (ScaleCurve.Log, _) => inside,
                (ScaleCurve.Linear or ScaleCurve.SymmetricLog or ScaleCurve.Power or ScaleCurve.Periodic, var origin) => origin + Rounded(inside - origin, step),
            }).At;
        }
    }

    private static Fin<Transform> Returned(Motion motion, ScalarScope scope)
        => motion.Placed(scope).Bind(Returned);

    private static Fin<Transform> Returned(Transform placed)
        => placed.TryGetInverse(out Transform inverse) ? inverse : Fault.Of(RhinoReason.Declined, placed);
}
