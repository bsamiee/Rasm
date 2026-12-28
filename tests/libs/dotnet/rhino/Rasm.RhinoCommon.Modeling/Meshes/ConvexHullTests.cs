using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ConvexHullTests {
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task HullFacetsNameTheSamplesAsGivenEvenWhenAnInteriorOneComesFirst(bool quick) {
        Seq<Point3d> samples = [Point3d.Origin, new(4, 0, 0), new(-4, 0, 0), new(0, 4, 0), new(0, -4, 0), new(0, 0, 4), new(0, 0, -4)];
        using HullMesh hull = await RhinoHost.RunAsync(new ConvexHull { Quick = quick }.Run(ModelGrid.Model, samples));
        Seq<(int, int, int)> facets = [(1, 3, 5), (1, 3, 6), (1, 4, 5), (1, 4, 6), (2, 3, 5), (2, 3, 6), (2, 4, 5), (2, 4, 6)];
        Assert.Equal(facets, hull.Facets.Select(static facet => facet.Order().ToArray() is [var a, var b, var c] ? (a, b, c) : default).Order());
    }

    [Fact]
    public Task PolesOfACubeAreItsDualOctahedronHoweverItsSidesAreSplit()
        => ModelGrid.Size.Select(ModelGrid.Point, Gen.Bool).SampleAsync(static async (radius, centre, split) => {
            Vector3d reach = new(radius, radius, radius);
            Seq<Seq<int>> sides = [Seq(0, 3, 7, 4), Seq(1, 5, 6, 2), Seq(0, 4, 5, 1), Seq(3, 2, 6, 7), Seq(0, 1, 2, 3), Seq(4, 7, 6, 5)];
            using HullMesh cube = await RhinoHost.RunAsync(HullMesh.Validated(toSeq(new BoundingBox(centre - reach, centre + reach).GetCorners()),
                split ? sides.Bind(static side => Seq(Seq(side[0], side[1], side[2]), Seq(side[0], side[2], side[3]))) : sides));
            Seq<Point3d> poles = cube.Poles(ModelGrid.Model, centre).ThrowIfFail();
            Assert.Equal(6, poles.Count);
            Assert.All(Seq(Vector3d.XAxis, Vector3d.YAxis, Vector3d.ZAxis).Bind(static axis => Seq(axis, -axis)),
                axis => Assert.Single(poles, pole => pole.DistanceTo(centre + axis / radius) <= RhinoMath.SqrtEpsilon));
            _ = Expect.FailedReason(cube.Poles(ModelGrid.Model, centre + radius * Vector3d.XAxis), RhinoReason.OutOfRange);
        }, iter: 24);
}
