using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ConvexHullTests {
    // --- [FACETS]

    [Fact]
    public Task HullFacetsNameOriginalSamplesEvenWhenAnInteriorSampleComesFirst()
        => ModelGrid.Point.Select(ModelGrid.Size, Gen.Bool).SampleAsync(static async (center, radius, quick) => {
            Seq<Point3d> samples = [center, center + radius * Vector3d.XAxis, center - radius * Vector3d.XAxis,
                center + radius * Vector3d.YAxis, center - radius * Vector3d.YAxis, center + radius * Vector3d.ZAxis, center - radius * Vector3d.ZAxis];
            using HullMesh hull = await RhinoHost.RunAsync(new ConvexHull { Quick = quick }.Run(ModelGrid.Model, samples));
            Seq<(int, int, int)> facets = [(1, 3, 5), (1, 3, 6), (1, 4, 5), (1, 4, 6), (2, 3, 5), (2, 3, 6), (2, 4, 5), (2, 4, 6)];
            Assert.Equal(facets,
                hull.Facets.Select(static facet => facet.Order().ToArray()).Select(static facet => {
                    Assert.Equal(3, facet.Length);
                    return (facet[0], facet[1], facet[2]);
                }).Order());
        }, iter: 24);

    [Fact]
    public void ReplacingTheHullMeshReplacesTheGeometryTheHullReleases() {
        using Mesh original = new();
        using Mesh replacement = new();
        using HullMesh hull = new(original, [], []);
        (hull with { Mesh = replacement }).Dispose();
        Assert.True(replacement.Disposed);
        Assert.False(original.Disposed);
    }

    [Theory]
    [InlineData(-1)]
    [InlineData(3)]
    public async Task HullRejectsFacetNamingAVertexOutsidePointTable(int index) {
        Fault<RhinoReason> fault = (await HullMesh.Validated([new(0, 0, 0), new(2, 0, 0), new(0, 3, 0)], [Seq(0, 1, 2), Seq(0, 1, index)]).RequireFailureAsync())
            .Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(1)), (fault.Reason, fault.Index));
    }

    // --- [POLYHEDRA]

    [Fact]
    public Task CubePolesAreTranslatedDualOctahedronWithReciprocalRadius()
        => ModelGrid.Size.Select(ModelGrid.Point, Gen.Bool).SampleAsync(static async (radius, centre, split) => {
            using HullMesh whole = await CubeHullAsync(radius, centre);
            using HullMesh? triangles = split
                ? await RhinoHost.RunAsync(HullMesh.Validated(
                    whole.Points, whole.Facets.Bind(static facet => Seq(Seq(facet[0], facet[1], facet[2]), Seq(facet[0], facet[2], facet[3])))))
                : null;
            Seq<Point3d> poles = (triangles ?? whole).Poles(ModelGrid.Model, centre).ThrowIfFail();
            Point3d[] expected = [
                centre - Vector3d.XAxis / radius, centre + Vector3d.XAxis / radius,
                centre - Vector3d.YAxis / radius, centre + Vector3d.YAxis / radius,
                centre - Vector3d.ZAxis / radius, centre + Vector3d.ZAxis / radius,
            ];
            Assert.Equal(6, poles.Count);
            Assert.All(expected, point => Assert.Single(poles, pole => pole.DistanceTo(point) <= RhinoMath.SqrtEpsilon));
        });

    [Fact]
    public async Task APolarCenterExactlyOneToleranceFromAFacetIsRefused() {
        double tolerance = ModelGrid.Model.Absolute;
        using HullMesh cube = await CubeHullAsync(4d * tolerance, new Point3d(-4d * tolerance, 0, 0));
        Point3d centre = new(-tolerance, 0, 0);
        Fault<RhinoReason> fault = cube.Poles(ModelGrid.Model, centre).RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(1)), (fault.Reason, fault.Index));
    }

    private static Task<HullMesh> CubeHullAsync(double radius, Point3d centre)
        => RhinoHost.RunAsync(HullMesh.Validated(
            toSeq(new BoundingBox(centre - new Vector3d(radius, radius, radius), centre + new Vector3d(radius, radius, radius)).GetCorners()),
            [Seq(0, 3, 7, 4), Seq(1, 5, 6, 2), Seq(0, 4, 5, 1), Seq(3, 2, 6, 7), Seq(0, 1, 2, 3), Seq(4, 7, 6, 5)]));
}
