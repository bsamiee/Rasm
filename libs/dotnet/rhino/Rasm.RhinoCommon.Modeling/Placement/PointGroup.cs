using MathNet.Numerics;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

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
