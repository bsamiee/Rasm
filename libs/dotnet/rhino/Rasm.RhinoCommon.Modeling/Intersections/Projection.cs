using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Drawings;
using Rasm.RhinoCommon.Modeling.Solids;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union ProjectionTarget(Plane, BrepFace, Seq<Mesh>, Seq<Brep>);

public sealed record ProjectedCurves(params Seq<Curve> Values) : Shapes<Curve>(Values) {
    public Seq<int> Targets { get; init; }
}

public sealed record Projection(ProjectionTarget Onto) : IOperation<Seq<Curve>, ProjectedCurves> {
    public Option<Vector3d> Along { get; init; }

    public bool Loose { get; init; }

    private Fin<Unit> Directed
        => Fault.Unless(Along.ForAll(static direction => direction.IsValid && !direction.IsZero), RhinoReason.Invalid, Along);

    private Seq<GeometryBase> Guides
        => Onto switch {
            BrepFace face => [face],
            Seq<Mesh> meshes => meshes.Map(static GeometryBase (mesh) => mesh),
            Seq<Brep> breps => breps.Map(static GeometryBase (brep) => brep),
            Plane or null => [],
        };

    private Fin<Transform> Flattened(Plane plane)
        => Along.Map(along => Transform.ProjectAlong(plane, along)).IfNone(() => Transform.PlanarProjection(plane)) switch {
            { IsValid: true, IsIdentity: false } xform => xform,
            _ => Fault.Of(RhinoReason.Invalid, (plane, Along)),
        };

    // --- [CURVES]

    public IO<ProjectedCurves> Run(Conditions conditions, Seq<Curve> curves)
        => IO.lift(() => Directed).Bind(_ => curves.MapM(static curve => Scopes.Acquired(Calls.OnGeometry([curve], Calls.Of(curve.DuplicateCurve))))).Bind(held => Onto switch {
            Seq<Mesh> meshes => Operations.Detached(meshes, targets => (this with { Onto = targets }).Projected(conditions.Tolerances.Absolute, held)),
            Seq<Brep> breps => Operations.Detached(breps, targets => (this with { Onto = targets }).Projected(conditions.Tolerances.Absolute, held)),
            Plane or BrepFace or null => Calls.OnGeometry(Guides, Projected(conditions.Tolerances.Absolute, held)),
        }).Bracket();

    private IO<ProjectedCurves> Projected(double tolerance, Seq<Curve> curves)
        => (Onto, Along.ToSeq()) switch {
            (Plane plane, [_, ..]) => IO.lift(() => Flattened(plane)).Bind(xform => Gathered(curves.Map((curve, source) => (source, 0,
                Scopes.Transfer(Calls.Copied(curve), copy => Calls.Accepted(() => copy.Transform(xform)).Map(_ => Seq(copy))))))),
            (Plane plane, _) => Gathered(curves.Map((curve, source) => (source, 0, Calls.Of(() => Curve.ProjectToPlane(curve, plane)).Map(static flat => Seq(flat))))),
            (Seq<Mesh> meshes, [var along, ..]) => Gathered(curves.Map((curve, source) => meshes.Map((mesh, target) => (source, target,
                Calls.Many(() => Curve.ProjectToMesh([curve], [mesh], along, tolerance, Loose), minimum: 0)))).Flatten()),
            (Seq<Brep> breps, [var along, ..]) => OntoBreps(tolerance, curves, breps, along),
            (BrepFace face, [var along, ..]) => BrepConversion.Scoped(face).Bind(brep => OntoBreps(tolerance, curves, [brep], along)).Bracket(),
            (Seq<Mesh> meshes, _) => Pulled(tolerance, curves, meshes.Map(static (mesh, target) => (Shape: (GeometryBase)mesh, target)).Strict()),
            (Seq<Brep> breps, _) => Pulled(tolerance, curves, breps.Map(static (brep, target) => toSeq(brep.Edges.Concat<GeometryBase>(brep.Faces)).Map(shape => (shape, target))).Flatten().Strict()),
            (BrepFace face, _) => Pulled(tolerance, curves, [(face, 0)]),
            (null, _) => IO.fail<ProjectedCurves>(Fault.Of(RhinoReason.Missing, nameof(Onto))),
        };

    private IO<ProjectedCurves> OntoBreps(double tolerance, Seq<Curve> curves, Seq<Brep> breps, Vector3d along)
        => (from answer in Scopes.Captured(() => (
                Values: Curve.ProjectToBrep(curves, breps, along, tolerance, Loose, out int[] sources, out int[] targets),
                Sources: sources, Targets: targets), static made => made.Values ?? [])
            from made in Calls.Many(() => answer.Values, minimum: 0)
            let sources = Conversions.Rows(answer.Sources)
            let targets = Conversions.Rows(answer.Targets)
            from paired in IO.lift(Fault.Unless(sources.Count == made.Count && targets.Count == made.Count, RhinoReason.Mismatched, (made.Count, sources.Count, targets.Count)))
            from indices in IO.lift(Calls.Each(sources.Zip(targets), (pair, _) =>
                (Conversions.Within(pair.First, curves.Count), Conversions.Within(pair.Second, breps.Count)).Apply(static (_, _) => unit).As()))
            select new ProjectedCurves(made) { Sources = sources.Map(static source => Seq(source)).Strict(), Targets = targets }).BracketFail();

    private static IO<ProjectedCurves> Gathered(Seq<(int Source, int Target, IO<Seq<Curve>> Made)> rows)
        => Scopes.Transfer(rows.Map(static row => row.Made)).Map(made => new ProjectedCurves(made.Flatten().Strict()) {
            Sources = rows.Zip(made).Bind(static row => row.Second.Map(_ => Seq(row.First.Source))).Strict(),
            Targets = rows.Zip(made).Bind(static row => row.Second.Map(_ => row.First.Target)).Strict(),
        });

    // --- [NEAREST_TARGETS]

    private IO<ProjectedCurves> Pulled(double tolerance, Seq<Curve> curves, Seq<(GeometryBase Shape, int Target)> guides)
        => from token in cancelToken
           from boxes in IO.lift(() => guides.Map(static guide => guide.Shape.GetBoundingBox(accurate: false)).Strict())
           from parts in IO.lift(() => Calls.Each(curves, (curve, _) => Nearest(tolerance, curve, guides.Map(static guide => guide.Shape).Strict(), boxes, token)))
           from pulled in Gathered(parts.Map((spans, source) => spans.Map(part => (source, guides[part.Guide].Target, (
               from piece in part.Span == curves[source].Domain ? IO.pure(curves[source]) : Scopes.Acquired(Calls.Of(() => curves[source].Trim(part.Span)))
               from made in Pulled(tolerance, piece, guides[part.Guide].Shape)
               select made).Bracket()))).Flatten().Strict())
           select pulled;

    private IO<Seq<Curve>> Pulled(double tolerance, Curve curve, GeometryBase guide)
        => guide switch {
            BrepFace face => Calls.Many(() => Curve.PullToBrepFace(curve, face, tolerance, Loose), minimum: 0),
            Mesh mesh => Calls.Maybe(() => curve.PullToMesh(mesh, tolerance, Loose)).Map(static pulled => pulled.ToSeq()),
            BrepEdge edge => Calls.Maybe(() => {
                bool found = edge.ClosestPoint(curve.PointAtStart, out double start) & edge.ClosestPoint(curve.PointAtEnd, out double end);
                Interval span = new(double.Min(start, end), double.Max(start, end));
                Curve? part = found && edge.GetLength(span) > tolerance ? edge.Trim(span) : null;
                _ = start <= end || part?.Reverse() is true;
                return part;
            }).Map(static part => part.ToSeq()),
            _ => IO.fail<Seq<Curve>>(Fault.Of(RhinoReason.Mismatched, guide.ObjectType)),
        };

    private static Fin<Seq<(Interval Span, int Guide)>> Nearest(double tolerance, Curve curve, Seq<GeometryBase> guides, Seq<BoundingBox> boxes, CancellationToken token) {
        double coarse = double.Max(tolerance, boxes.Fold(0d, static (sum, box) => sum + box.Diagonal.Length) / int.Max(boxes.Count, 1));
        return Within(curve.Domain, toSeq(Range(0, guides.Count)).Strict()).Map(static parts => parts.Runs(static (prior, next) => prior.Guide == next.Guide)
            .Map(static run => (new Interval(run[0].Span.T0, run[^1].Span.T1), run[0].Guide)).Strict());

        Fin<Seq<(Interval Span, int Guide)>> Within(Interval span, Seq<int> held) {
            double length = curve.GetLength(span);
            return (token.IsCancellationRequested, held.Count) switch {
                (true, _) => Errors.Cancelled,
                (_, < 2) => held.Map(guide => (span, guide)).Strict(),
                _ when length > coarse => Halved(span, held),
                _ => from near in Near(span.Mid, held, 2d * length)
                     from ends in near.Together && near.Left.Count > 1 && length > tolerance
                         ? Calls.Each(Seq(span.T0, span.T1), (at, _) => Near(at, near.Left, double.PositiveInfinity)) : Seq<(Seq<int> Left, int First, bool Together)>()
                     from parts in near.Left.Count is 1 || length <= tolerance || (!ends.IsEmpty && ends.ForAll(static end => end.Together)) ? Seq((span, near.First)) : Halved(span, near.Left)
                     select parts,
            };
        }

        Fin<Seq<(Interval Span, int Guide)>> Halved(Interval span, Seq<int> held)
            => from first in Within(new Interval(span.T0, span.Mid), held)
               from second in Within(new Interval(span.Mid, span.T1), held)
               select first + second;

        Fin<(Seq<int> Left, int First, bool Together)> Near(double at, Seq<int> held, double reach) {
            Point3d point = curve.PointAt(at);
            double Apart(int guide) => boxes[guide].ClosestPoint(point).DistanceTo(point);

            Fin<(int Guide, Point3d At, double Distance)> Foot(int guide)
                => Closest.Foot(guides[guide], point, None).Bind(found => found.ToFin(Fault.Of(RhinoReason.Missing, (guides[guide].ObjectType, point))))
                    .Map(foot => (guide, foot.Point, foot.Point.DistanceTo(point)));

            return from nearest in Foot(Enumerable.MinBy(held, Apart))
                   from feet in Calls.Each(held.Filter(guide => Apart(guide) <= nearest.Distance + reach).Strict(), (guide, _) => Foot(guide))
                   let best = Enumerable.MinBy(feet, static foot => foot.Distance)
                   let left = feet.Filter(foot => foot.Distance <= best.Distance + reach).Strict()
                   let joined = left.Filter(foot => foot.At.DistanceTo(best.At) <= tolerance).Strict()
                   select (left.Map(static foot => foot.Guide).Strict(), joined[0].Guide, joined.Count == left.Count);
        }
    }

    // --- [POINTS]

    public IO<Seq<(Point3d Point, int Source)>> Points(Conditions conditions, Seq<Point3d> points)
        => Calls.OnGeometry(Guides, IO.lift(() => Directed).Bind(_ => (Onto, Along.ToSeq()) switch {
            (null, _) => IO.fail<Seq<(Point3d Point, int Source)>>(Fault.Of(RhinoReason.Missing, nameof(Onto))),
            (Plane plane, _) => IO.lift(() => Flattened(plane).Bind(xform => Calls.Each(points, (point, source) => Conversions.Present(point).Map(valid => xform * valid).Bind(Conversions.Present)
                .Map(flat => (Point: flat, Source: source)).ToFin(Fault.Of(RhinoReason.Invalid, point, source))))),
            _ when points.IsEmpty => IO.pure(Seq<(Point3d Point, int Source)>()),
            (Seq<Mesh> meshes, [var along, ..]) => IO.lift(() => Indexed(points.Count,
                Intersection.ProjectPointsToMeshesEx(meshes, points, along, conditions.Tolerances.Absolute, out int[] sources), sources)),
            (Seq<Brep> breps, [var along, ..]) => IO.lift(() => OntoBreps(conditions.Tolerances.Absolute, points, breps, along)),
            (BrepFace face, [var along, ..]) => BrepConversion.Scoped(face).Bind(brep => IO.lift(() => OntoBreps(conditions.Tolerances.Absolute, points, [brep], along))).Bracket(),
            _ => IO.lift(() => Calls.Each(points, (point, source) => Guides.Traverse(guide => Closest.Foot(guide, point, None)).As()
                    .Map(feet => toSeq(feet.Somes().Map(static foot => foot.Point).OrderBy(at => at.DistanceTo(point))).Head.Map(at => (Point: at, Source: source))))
                .Map(static rows => rows.Somes().Strict())),
        }));

    private static Fin<Seq<(Point3d Point, int Source)>> OntoBreps(double tolerance, Seq<Point3d> points, Seq<Brep> breps, Vector3d along)
        => Indexed(points.Count, Intersection.ProjectPointsToBrepsEx(breps, points, along, tolerance, out int[] sources), sources);

    private static Fin<Seq<(Point3d Point, int Source)>> Indexed(int count, Point3d[]? projected, int[]? sources)
        => from found in Conversions.Required(projected)
           from indices in Conversions.Required(sources)
           from paired in Fault.Unless(found.Length == indices.Length, RhinoReason.Mismatched, (found.Length, indices.Length))
           from rows in Calls.Each(toSeq(indices), (source, index) => Conversions.Within(source, count).Map(_ => (Point: found[index], Source: source)))
           select rows;
}
