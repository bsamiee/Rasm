using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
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
        => Calls.OnGeometry([.. Guides, .. curves], IO.lift(() => Directed).Bind(_ => Along.Match(
            Some: along => Projected(conditions.Tolerances.Absolute, curves, along),
            None: () => Pulled(conditions.Tolerances.Absolute, curves))));

    private IO<ProjectedCurves> Projected(double tolerance, Seq<Curve> curves, Vector3d along)
        => Onto switch {
            Plane plane => IO.lift(() => Flattened(plane)).Bind(xform => Each(curves, 1, (curve, _) =>
                Scopes.Transfer(Calls.Copied(curve), copy => Calls.Accepted(() => copy.Transform(xform)).Map(_ => Seq(copy))))),
            BrepFace face => BrepConversion.Scoped(face).Bind(brep => OntoBreps(tolerance, curves, [brep], along)).Bracket(),
            Seq<Mesh> meshes => Each(curves, meshes.Count, (curve, target) =>
                Calls.Many(() => Curve.ProjectToMesh([curve], [meshes[target]], along, tolerance, Loose), minimum: 0)),
            Seq<Brep> breps => OntoBreps(tolerance, curves, breps, along),
            null => IO.fail<ProjectedCurves>(Fault.Of(RhinoReason.Missing, nameof(Onto))),
        };

    private IO<ProjectedCurves> Pulled(double tolerance, Seq<Curve> curves)
        => Onto switch {
            Plane plane => Each(curves, 1, (curve, _) => Calls.Of(() => Curve.ProjectToPlane(curve, plane)).Map(static flat => Seq(flat))),
            BrepFace face => Each(curves, 1, (curve, _) => Calls.Many(() => Curve.PullToBrepFace(curve, face, tolerance, Loose), minimum: 0)),
            Seq<Mesh> { Count: 1 } meshes => Each(curves, 1, (curve, _) => Calls.Of(() => curve.PullToMesh(meshes[0], tolerance, Loose)).Map(static pulled => Seq(pulled))),
            Seq<Mesh> meshes => IO.fail<ProjectedCurves>(Fault.Of(RhinoReason.Unsupported, (nameof(Curve.PullToMesh), meshes.Count))),
            Seq<Brep> breps => IO.fail<ProjectedCurves>(Fault.Of(RhinoReason.Unsupported, (nameof(Curve.PullToBrepFace), breps.Count))),
            null => IO.fail<ProjectedCurves>(Fault.Of(RhinoReason.Missing, nameof(Onto))),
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

    private static IO<ProjectedCurves> Each(Seq<Curve> curves, int targets, Func<Curve, int, IO<Seq<Curve>>> made)
        => Scopes.Transfer(curves.Bind(curve => toSeq(Range(0, targets)).Map(target => made(curve, target)))).Map(rows => new ProjectedCurves(rows.Flatten().Strict()) {
            Sources = rows.Map((row, at) => row.Map(_ => Seq(at / targets))).Flatten().Strict(),
            Targets = rows.Map((row, at) => row.Map(_ => at % targets)).Flatten().Strict(),
        });

    // --- [POINTS]

    public IO<Seq<(Point3d Point, int Source)>> Points(Conditions conditions, Seq<Point3d> points)
        => Calls.OnGeometry(Guides, IO.lift(() => Directed).Bind(_ => Along.Match(
            Some: along => Projected(conditions.Tolerances.Absolute, points, along),
            None: () => IO.lift(() => Pulled(points)))));

    private IO<Seq<(Point3d Point, int Source)>> Projected(double tolerance, Seq<Point3d> points, Vector3d along)
        => Onto switch {
            null => IO.fail<Seq<(Point3d Point, int Source)>>(Fault.Of(RhinoReason.Missing, nameof(Onto))),
            Plane plane => IO.lift(() => Flattened(plane, points)),
            _ when points.IsEmpty => IO.pure(Seq<(Point3d Point, int Source)>()),
            BrepFace face => BrepConversion.Scoped(face).Bind(brep => IO.lift(() => OntoBreps(tolerance, points, [brep], along))).Bracket(),
            Seq<Mesh> meshes => IO.lift(() => Indexed(points.Count, Intersection.ProjectPointsToMeshesEx(meshes, points, along, tolerance, out int[] sources), sources)),
            Seq<Brep> breps => IO.lift(() => OntoBreps(tolerance, points, breps, along)),
        };

    private Fin<Seq<(Point3d Point, int Source)>> Pulled(Seq<Point3d> points) {
        Seq<GeometryBase> guides = Guides;
        return Onto switch {
            null => Fault.Of(RhinoReason.Missing, nameof(Onto)),
            Plane plane => Flattened(plane, points),
            BrepFace or Seq<Mesh> or Seq<Brep> => Calls.Each(points, (point, source) => guides.Traverse(guide => Closest.Foot(guide, point, None)).As()
                    .Map(feet => toSeq(feet.Somes().Map(static foot => foot.Point).OrderBy(at => at.DistanceTo(point))).Head.Map(at => (Point: at, Source: source))))
                .Map(static rows => rows.Somes().Strict()),
        };
    }

    private Fin<Seq<(Point3d Point, int Source)>> Flattened(Plane plane, Seq<Point3d> points)
        => Flattened(plane).Bind(xform => Calls.Each(points, (point, source) => Conversions.Present(point).Map(valid => xform * valid).Bind(Conversions.Present)
            .Match<Fin<(Point3d Point, int Source)>>(flat => (flat, source), () => Fault.Of(RhinoReason.Invalid, point, source))));

    private static Fin<Seq<(Point3d Point, int Source)>> OntoBreps(double tolerance, Seq<Point3d> points, Seq<Brep> breps, Vector3d along)
        => Indexed(points.Count, Intersection.ProjectPointsToBrepsEx(breps, points, along, tolerance, out int[] sources), sources);

    private static Fin<Seq<(Point3d Point, int Source)>> Indexed(int count, Point3d[]? projected, int[]? sources)
        => from found in Conversions.Required(projected)
           from indices in Conversions.Required(sources)
           from paired in Fault.Unless(found.Length == indices.Length, RhinoReason.Mismatched, (found.Length, indices.Length))
           from rows in Calls.Each(toSeq(indices), (source, index) => Conversions.Within(source, count).Map(_ => (Point: found[index], Source: source)))
           select rows;
}
