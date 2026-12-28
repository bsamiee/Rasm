using System.ComponentModel;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Drawings;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.Traversals;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ProjectedCurves(params Seq<Curve> Values) : Shapes<Curve>(Values) {
    [Description("Position of the target each curve lies on")]
    public Seq<int> Targets { get; init; }
}

[Description("Lays curves or points on a plane, or on any number of meshes, surfaces and solids together. Without a direction each goes to its nearest place")]
public sealed record CurveProjection(Operand Onto) : IOperation<Seq<Curve>, ProjectedCurves> {
    public Option<Vector3d> Along { get; init; }

    public bool Loose { get; init; }

    private IO<T> Laid<T>(Func<Plane, IO<T>> flat, Func<Seq<GeometryBase>, IO<T>> onto)
        => IO.lift(() => Fault.Unless(Along.ForAll(static direction => direction.IsValid && !direction.IsZero), RhinoReason.Invalid, Along)).Bind(_ => Onto.Value switch {
            Plane plane => flat(plane),
            GeometryBase or Seq<GeometryBase> => Operations.Detached(Onto.Geometry, held => held.MapM(shape => shape switch {
                Mesh or Brep => IO.pure(shape),
                BrepFace when Along.IsNone => IO.pure(shape),
                _ => BrepConversion.Scoped(shape).Map(static GeometryBase (brep) => brep),
            }).Bind(onto)),
            var other => IO.fail<T>(Fault.Of(RhinoReason.Unsupported, other)),
        }).Bracket();

    private Fin<Transform> Flattened(Plane plane)
        => Along.Map(along => Transform.ProjectAlong(plane, along)).IfNone(() => Transform.PlanarProjection(plane)) switch {
            { IsValid: true, IsIdentity: false } xform => xform,
            _ => Fault.Of(RhinoReason.Invalid, (plane, Along)),
        };

    // --- [CURVES]

    public IO<ProjectedCurves> Run(Conditions conditions, Seq<Curve> curves) {
        double tolerance = conditions.Tolerances.Absolute;
        return curves.MapM(static curve => Scopes.Acquired(Calls.OnGeometry([curve], Calls.Of(curve.DuplicateCurve)))).Bind(held => Laid(
            plane => Gathered(held.Map((curve, source) => (source, 0, Along.IsNone
                ? Calls.Of(() => Curve.ProjectToPlane(curve, plane)).Map(static flat => Seq(flat))
                : IO.lift(() => Flattened(plane)).Bind(xform => Scopes.Transfer(Calls.Copied(curve), copy => Calls.Accepted(() => copy.Transform(xform)).Map(_ => Seq(copy))))))),
            shapes => Along.ToSeq() is [var along]
                ? Thrown(tolerance, held, shapes, along)
                : Pulled(tolerance, held, shapes.Map(static (shape, target) => shape is Brep brep
                    ? toSeq(brep.Edges.Concat<GeometryBase>(brep.Faces)).Map(part => (Shape: part, Target: target))
                    : Seq((Shape: shape, Target: target))).Flatten().Strict()))).Bracket();
    }

    private IO<ProjectedCurves> Thrown(double tolerance, Seq<Curve> curves, Seq<GeometryBase> shapes, Vector3d along) {
        Seq<(Mesh Mesh, int Target)> meshes = shapes.Choose(static (target, shape) => shape is Mesh mesh ? Some((Mesh: mesh, Target: target)) : None).Strict();
        Seq<(Brep Brep, int Target)> breps = shapes.Choose(static (target, shape) => shape is Brep brep ? Some((Brep: brep, Target: target)) : None).Strict();
        return (from onMeshes in Scopes.Acquired(Gathered(curves.Map((curve, source) => meshes.Map(row => (source, row.Target,
                    Calls.Many(() => Curve.ProjectToMesh([curve], [row.Mesh], along, tolerance, Loose), minimum: 0)))).Flatten().Strict()))
                from onBreps in Scopes.Acquired(breps.IsEmpty ? IO.pure(new Shapes<Curve>()) : Shapes<Curve>.Mapped(() => (
                    Curve.ProjectToBrep(curves, breps.Map(static row => row.Brep), along, tolerance, Loose, out int[] sources, out int[] targets),
                    Conversions.Rows(sources).Zip(Conversions.Rows(targets), static (source, target) => new[] { source, target }))))
                from known in IO.lift(Calls.Each(onBreps.Sources, (at, _) => (Conversions.Within(at[0], curves.Count), Conversions.Within(at[1], breps.Count)).Apply(static (_, _) => unit).As()))
                select new ProjectedCurves(onMeshes.Values + onBreps.Values) {
                    Sources = onMeshes.Sources + onBreps.Sources.Map(static at => Seq(at[0])).Strict(),
                    Targets = onMeshes.Targets + onBreps.Sources.Map(at => breps[at[1]].Target).Strict(),
                }).BracketFail();
    }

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
        => Laid(
            plane => IO.lift(() => Flattened(plane).Bind(xform => Calls.Each(points, (point, source) => Conversions.Present(point).Map(valid => xform * valid).Bind(Conversions.Present)
                .Map(flat => (Point: flat, Source: source)).ToFin(Fault.Of(RhinoReason.Invalid, point, source))))),
            shapes => points.IsEmpty ? IO.pure(Seq<(Point3d Point, int Source)>())
                : IO.lift(() => Along.ToSeq() is [var along] ? Thrown(conditions.Tolerances.Absolute, points, shapes, along) : Calls.Each(points, (point, source) =>
                    shapes.Traverse(shape => Closest.Foot(shape, point, None)).As()
                        .Map(feet => toSeq(feet.Somes().Map(static foot => foot.Point).OrderBy(at => at.DistanceTo(point))).Head.Map(at => (Point: at, Source: source))))
                    .Map(static rows => rows.Somes().Strict())));

    private static Fin<Seq<(Point3d Point, int Source)>> Thrown(double tolerance, Seq<Point3d> points, Seq<GeometryBase> shapes, Vector3d along) {
        Seq<Mesh> meshes = shapes.Choose(static shape => shape is Mesh mesh ? Some(mesh) : None).Strict();
        Seq<Brep> breps = shapes.Choose(static shape => shape is Brep brep ? Some(brep) : None).Strict();
        return (meshes.IsEmpty ? Seq<(Point3d Point, int Source)>() : Struck(Intersection.ProjectPointsToMeshesEx(meshes, points, along, tolerance, out int[] onMeshes), onMeshes),
            breps.IsEmpty ? Seq<(Point3d Point, int Source)>() : Struck(Intersection.ProjectPointsToBrepsEx(breps, points, along, tolerance, out int[] onBreps), onBreps))
            .Apply(static (first, second) => first + second).As();

        Fin<Seq<(Point3d Point, int Source)>> Struck(Point3d[]? projected, int[]? sources)
            => from found in Conversions.Required(projected)
               from indices in Conversions.Required(sources)
               from paired in Fault.Unless(found.Length == indices.Length, RhinoReason.Mismatched, (found.Length, indices.Length))
               from rows in Calls.Each(toSeq(indices), (source, index) => Conversions.Within(source, points.Count).Map(_ => (Point: found[index], Source: source)))
               select rows;
    }
}
