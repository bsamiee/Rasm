using System.Collections.Generic;
using MathNet.Numerics;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class PointGroup {
    private static readonly Seq<Seq<int>> s_orders = toSeq(Enumerable.Range(0, 4).Permutations()).Map(static order => toSeq(order)).Strict();

    public static readonly PointGroup T = new(Rotations([[1d, 0d, 0d, 0d], [0.5d, 0.5d, 0.5d, 0.5d]], s_orders));
    public static readonly PointGroup Td = new(Reflected(T.Elements, new(1d, -1d, 0d)));
    public static readonly PointGroup Th = new(Reflected(T.Elements, Vector3d.XAxis));
    public static readonly PointGroup O = new(T.Elements + Rotations([[Constants.Sqrt1Over2, Constants.Sqrt1Over2, 0d, 0d]], s_orders));
    public static readonly PointGroup Oh = new(Reflected(O.Elements, Vector3d.XAxis));
    public static readonly PointGroup I = new(T.Elements + Rotations(
        [[Constants.GoldenRatio / 2d, 0d, 1d / (2d * Constants.GoldenRatio), 0.5d]],
        s_orders.Filter(static order => int.IsEvenInteger(new Permutation([.. order]).ToInversions().Index().Count(static step => step.Index != step.Item)))));
    public static readonly PointGroup Ih = new(Reflected(I.Elements, Vector3d.XAxis));

    public Seq<Transform> Elements { get; }

    public Seq<Point3d> Orbit(Tolerances tolerances, Seq<Point3d> seeds) => Conversions.Rows(Point3d.CullDuplicates(from map in Elements from seed in seeds select map * seed, tolerances.Absolute));

    private static Seq<Transform> Rotations(Seq<Seq<double>> seeds, Seq<Seq<int>> orders)
        => (from seed in seeds
            from signs in seed.Traverse(static value => value is 0d ? Seq(0d) : Seq(-value, value)).As()
            from order in orders
            let components = order.Map(index => signs[index]).Strict()
            where components.Find(static component => component is not 0d).Exists(static component => component > 0d)
            select new Quaternion(components[0], components[1], components[2], components[3]))
        .Distinct()
        .Map(static root => Decomposition.Turned(root).ThrowIfFail())
        .Strict();

    private static Seq<Transform> Reflected(Seq<Transform> rotations, Vector3d normal) {
        Transform mirror = Transform.Mirror(Point3d.Origin, normal);
        return rotations + rotations.Map(rotation => mirror * rotation).Strict();
    }
}

public sealed record ConvexHull : IOperation<Seq<Point3d>, HullMesh> {
    public bool Quick { get; init; }

    public IO<HullMesh> Run(Conditions conditions, Seq<Point3d> points)
        => (from made in Shapes.Captured<(Mesh Mesh, IEnumerable<int[]> Facets)>(() => Quick
                ? (Mesh.CreateQuickHull3D(points, out List<int[]> quick), quick)
                : (Mesh.CreateConvexHull3D(points, out int[][] facets, conditions.Tolerances.Absolute, conditions.Tolerances.Angle), facets),
                static row => [row.Mesh])
            from hull in Calls.Of(() => made.Mesh)
            from faces in IO.lift(Conversions.Required(made.Facets))
            select new HullMesh(hull, points, toSeq(faces).Map(static facet => toSeq(facet)).Strict())).BracketFail();
}

public sealed record HullMesh(Mesh Mesh, Seq<Point3d> Points, Seq<Seq<int>> Facets) : Shapes {
    public override Seq<GeometryBase> Geometry => [Mesh];

    // --- [DUALS]

    public Fin<Seq<Point3d>> Poles(Tolerances tolerances, Point3d centre) {
        Point3d inside = Middle(Points);
        return from valid in Fault.Unless(centre.IsValid && inside.IsValid, RhinoReason.Invalid, (centre, inside))
               from feet in Calls.Each(Facets, (facet, index) =>
                   from bounded in Bounded(facet, Points.Count, index)
                   let corners = facet.Map(at => Points[at]).Strict()
                   let spokes = corners.Tail.Map(corner => corner - corners[0]).Strict()
                   let area = spokes.Zip(spokes.Tail).Fold(Vector3d.Zero, static (sum, pair) => sum + Vector3d.CrossProduct(pair.First, pair.Second))
                   let middle = Middle(corners)
                   let sense = area * (middle - inside)
                   from regular in Fault.Unless(double.IsFinite(sense) && area.Length > RhinoMath.SqrtEpsilon * spokes.Max(static spoke => spoke.SquareLength), RhinoReason.Invalid, facet, index)
                   let outward = area * (double.Sign(sense) / area.Length)
                   let distance = outward * (middle - centre)
                   from clear in Fault.Unless(distance > tolerances.Absolute && double.IsFinite(distance), RhinoReason.OutOfRange, distance, index)
                   select Point3d.Origin + outward * distance)
               select Conversions.Rows(Point3d.CullDuplicates(feet, tolerances.Absolute)).Map(foot => centre + new Vector3d(foot) / Point3d.Origin.DistanceToSquared(foot)).Strict();
    }

    public IO<HullMesh> Polar(Conditions conditions, ConvexHull hull, Point3d centre) => IO.lift(() => Poles(conditions.Tolerances, centre)).Bind(poles => hull.Run(conditions, poles));

    // --- [CONSTRUCTION]

    public static IO<HullMesh> Validated(Seq<Point3d> points, Seq<Seq<int>> facets)
        => (from mesh in use(static () => new Mesh())
            from vertices in IO.lift(() => mesh.Vertices.AddVertices(points))
            from faces in IO.lift(() => Calls.Each(facets, (facet, index) => Bounded(facet, points.Count, index).Bind(_ => Faced(mesh, facet, index))))
            from made in Calls.Of(() => mesh)
            select new HullMesh(made, points, facets)).BracketFail();

    private static Fin<Unit> Bounded(Seq<int> facet, int count, int index)
        => Fault.Unless(facet.Count >= 3 && facet.ForAll(at => at >= 0 && at < count), RhinoReason.OutOfRange, facet, index);

    private static Fin<Unit> Faced(Mesh mesh, Seq<int> facet, int index) {
        int[] added = mesh.Faces.AddFaces(facet.Count switch {
            3 => [new MeshFace(facet[0], facet[1], facet[2])],
            4 => [new MeshFace(facet[0], facet[1], facet[2], facet[3])],
            _ => Enumerable.Range(1, facet.Count - 2).Select(at => new MeshFace(facet[0], facet[at], facet[at + 1])),
        });
        return Fault.Unless(added.All(static face => face >= 0) && (facet.Count <= 4 || mesh.Ngons.AddNgon(MeshNgon.Create([.. facet], added)) >= 0),
            RhinoReason.Declined, facet, index);
    }

    private static Point3d Middle(Seq<Point3d> points) => points.IsEmpty ? Point3d.Unset : points[0] + points.Tail.Fold(Vector3d.Zero, (sum, point) => sum + (point - points[0])) / points.Count;
}
