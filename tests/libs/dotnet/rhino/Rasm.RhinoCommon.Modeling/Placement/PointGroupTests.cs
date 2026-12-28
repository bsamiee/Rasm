using CsCheck;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Placement;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PointGroupTests {
    [Fact]
    public void PolyhedralSymmetriesPreserveDistancesAndAreClosedUnderComposition()
        => Gen.OneOf((PointGroup.T, 12, 0), (PointGroup.Td, 24, 12), (PointGroup.Th, 24, 12),
                (PointGroup.O, 24, 0), (PointGroup.Oh, 48, 24), (PointGroup.I, 60, 0), (PointGroup.Ih, 120, 60))
            .SelectMany(static group => Gen.Int[0, group.Item2 - 1].Select(Gen.Int[0, group.Item2 - 1],
                (first, second) => (group, first, second)))
            .Sample(static sample => {
                ((PointGroup group, int order, int reflections), int first, int second) = sample;
                Seq<Transform> symmetries = group.Elements;
                Assert.Equal(order, symmetries.Count);
                Assert.Equal(reflections, symmetries.Count(static symmetry => symmetry.Determinant < 0d));
                Transform symmetry = symmetries[first];
                Assert.Equal(Point3d.Origin, symmetry * Point3d.Origin);
                Vector3d x = symmetry * Vector3d.XAxis;
                Vector3d y = symmetry * Vector3d.YAxis;
                Vector3d z = symmetry * Vector3d.ZAxis;
                Assert.All(Seq(x.Length, y.Length, z.Length), static length => Assert.Equal(1d, length, RhinoMath.SqrtEpsilon));
                Assert.All(Seq(x * y, y * z, z * x), static dot => Assert.Equal(0d, dot, RhinoMath.SqrtEpsilon));
                Transform composed = symmetry * symmetries[second];
                Seq<Point3d> frame = [Point3d.Origin, new(1, 0, 0), new(0, 1, 0), new(0, 0, 1)];
                Assert.Single(symmetries, candidate => frame.ForAll(point => (candidate * point).DistanceTo(composed * point) <= RhinoMath.SqrtEpsilon));
            });
}
