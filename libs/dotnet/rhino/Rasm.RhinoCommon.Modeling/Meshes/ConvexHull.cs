using System.Collections.Generic;
using MathNet.Numerics;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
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

    public Seq<Point3d> Orbit(Tolerances tolerances, Seq<Point3d> seeds)
        => Conversions.Rows(Point3d.CullDuplicates(from map in Elements from seed in seeds select map * seed, tolerances.Absolute));

    private static Seq<Transform> Rotations(Seq<Seq<double>> seeds, Seq<Seq<int>> orders)
        => (from seed in seeds
            from signs in seed.Traverse(static value => Seq(-value, value)).As()
            from order in orders
            let components = order.Map(index => signs[index]).Strict()
            where components.Find(static component => component is not 0d).Exists(static component => component > 0d)
            select new Quaternion(components[0], components[1], components[2], components[3]))
        .Distinct()
        .Map(static root => Fault.Unless(root.GetRotation(out Transform rotation), RhinoReason.Invalid, root).Map(_ => rotation).ThrowIfFail())
        .Strict();

    private static Seq<Transform> Reflected(Seq<Transform> rotations, Vector3d normal)
        => rotations + rotations.Map(rotation => Transform.Mirror(Point3d.Origin, normal) * rotation).Strict();
}

public sealed record ConvexHull : IOperation<Seq<Point3d>, HullMesh> {
    public bool Quick { get; init; }

    public IO<HullMesh> Run(Conditions conditions, Seq<Point3d> points)
        => iff(
                Quick,
                Products.Of<Mesh, IEnumerable<int[]>>(() => (Mesh.CreateQuickHull3D(points, out List<int[]> facets), facets)),
                Products.Of<Mesh, IEnumerable<int[]>>(() => (Mesh.CreateConvexHull3D(points, out int[][] facets, conditions.Tolerances.Absolute, conditions.Tolerances.Angle), facets)))
            .As()
            .Map(made => new HullMesh(made.Value, points, Conversions.Rows(made.Out).Map(static facet => toSeq(facet)).Strict()));
}

public sealed record HullMesh(Mesh Mesh, Seq<Point3d> Points, Seq<Seq<int>> Facets) : Shapes<Mesh>(Mesh) {

    // --- [DUALS]

    public Fin<Seq<Point3d>> Poles(Tolerances tolerances, Point3d centre)
        => Fin.Succ(Middle(Points)).Bind(inside => Products.Each(Facets.Map(facet => facet.Map(at => Points[at]).Strict()), (corners, index) =>
                from normal in FacetNormal(corners, index)
                let middle = Middle(corners)
                let outward = normal * double.Sign(normal * (middle - inside))
                let distance = outward * (middle - centre)
                from clear in Fault.Unless(distance > tolerances.Absolute, RhinoReason.OutOfRange, distance, index)
                select centre + outward * distance))
            .Map(feet => Conversions.Rows(Point3d.CullDuplicates(feet, tolerances.Absolute)).Map(foot => centre + (foot - centre) / centre.DistanceToSquared(foot)).Strict());

    public IO<HullMesh> Polar(Conditions conditions, ConvexHull hull, Point3d centre)
        => IO.lift(() => Poles(conditions.Tolerances, centre)).Bind(poles => hull.Run(conditions, poles));

    // --- [CONSTRUCTION]

    public static IO<HullMesh> Validated(Seq<Point3d> points, Seq<Seq<int>> facets)
        => from valid in IO.lift(() => Products.Each(facets, (facet, index) =>
               Fault.Unless(facet.Count >= 3 && facet.ForAll(at => at >= 0 && at < points.Count), RhinoReason.OutOfRange, facet.Count, index)))
           from mesh in Products.Transfer(static () => new Mesh(), mesh =>
               from vertices in IO.lift(() => mesh.Vertices.AddVertices(points))
               from faces in IO.lift(() => facets.Iter(facet => ignore(facet.Count switch {
                   3 => mesh.Faces.AddFace(facet[0], facet[1], facet[2]),
                   4 => mesh.Faces.AddFace(facet[0], facet[1], facet[2], facet[3]),
                   _ => mesh.Ngons.AddNgon(MeshNgon.Create([.. facet], [.. Enumerable.Range(1, facet.Count - 2).Select(at => mesh.Faces.AddFace(facet[0], facet[at], facet[at + 1]))])),
               })))
               from made in Products.Of(() => mesh)
               select made)
           select new HullMesh(mesh, points, facets);

    // --- [MEASURES]

    private static Point3d Middle(Seq<Point3d> points) => points.Fold(Point3d.Origin, static (sum, point) => sum + point) / points.Count;

    private static Fin<Vector3d> FacetNormal(Seq<Point3d> corners, int index)
        => Fin.Succ(corners.Tail.Map(corner => corner - corners[0]).Strict()).Bind(spokes => (
                Area: spokes.Zip(spokes.Tail).Fold(Vector3d.Zero, static (sum, pair) => sum + Vector3d.CrossProduct(pair.First, pair.Second)),
                Reach: spokes.Fold(0d, static (held, spoke) => double.Max(held, spoke.SquareLength))) switch {
                    var facet when facet.Area.Length > RhinoMath.SqrtEpsilon * facet.Reach => Fin.Succ(facet.Area / facet.Area.Length),
                    _ => Fault.Of(RhinoReason.Invalid, corners.Count, index),
                });
}
