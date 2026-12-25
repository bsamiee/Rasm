#if !WINDOWS
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
#endif
using CsCheck;
using Rasm.Geometry.Fields;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Placement;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeshFieldTests {

#if !WINDOWS
    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task IntegratedGaussianCurvatureCountsClosedShellsAcrossUnweldedSeams()
        => Gen.Int[1, 4].Select(Gen.Int[1, 5], ModelGrid.Size).SampleAsync(static async (count, divisions, side) => {
            using Mesh shells = new();
            toSeq(Enumerable.Range(0, count)).Iter(index => {
                Point3d corner = new(2d * index * side, 0d, 0d);
                BoundingBox bounds = new(corner, corner + new Vector3d(side, 2d * side, 3d * side));
                using Mesh box = Mesh.CreateFromBox(bounds, divisions, divisions, divisions);
                shells.Append(box);
            });
            shells.Unweld(0.5d, modifyNormals: true);
            int samples = shells.Vertices.Count;
            Assert.True(samples > shells.TopologyVertices.Count);
            MeshField curvature = await RhinoHost.RunAsync(RhinoHost.Bound(MeshField.Of(shells, MeshFieldKind.Gaussian)));
            Assert.Equal(samples, curvature.Values.Count);
            Assert.Equal(samples, shells.Vertices.Count);
            Assert.Equal(4d * double.Pi * count, Assert.Single(curvature.TotalAngleDefect.ToSeq()), ModelGrid.Model.Angle);
        }, iter: 12);
#endif

    [Fact]
    public void MeshFieldReportsEveryNonFiniteScalarAtItsOriginalVertex() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 8), new Interval(0, 4), 1, 1);
        Error failure = MeshField.Validated(sheet, MeshVertexSpace.Vertex, [double.NaN, 4d, double.PositiveInfinity, double.NegativeInfinity]).RequireFailure();
        Assert.Equal([Some(0), Some(2), Some(3)], failure.Failures<Fault<RhinoReason>>().Select(static fault => {
            Assert.Equal(Some(RhinoReason.OutOfRange), fault.Reason);
            return fault.Index;
        }));
    }

    [Fact]
    public async Task TheLaplacianRefusesVertexValuesEvenWhenTheTopologyHasTheSameCount() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 8), new Interval(0, 4), 1, 1);
        MeshField field = MeshField.Validated(sheet, MeshVertexSpace.Vertex, [0d, 4d, 8d, 12d]).ThrowIfFail();
        _ = await Expect.FailReasonAsync(field.Laplacian(), RhinoReason.Mismatched);
    }

    [Fact]
    public Task HeightLevelsOfAFoldedMeshAreItsHorizontalPlaneSections()
        => Gen.Int[1, 4].Select(Gen.Int[0, 7], Gen.Bool, Gen.Bool).SampleAsync(static async (divisions, eighth, welded, topology) => {
            using Mesh? mesh = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 12, 6, 8), divisions, divisions, divisions);
            Assert.NotNull(mesh);
            mesh.Unweld(0.5d, modifyNormals: true);
            mesh.Vertices.CombineIdentical(ignoreNormals: welded, ignoreAdditional: welded);
            double level = eighth + 0.3;
            ScalarField height = ScalarField.HalfSpace.Validated(Point3d.Origin.ToVector3D(), Vector3d.ZAxis.ToVector3D()).ThrowIfFail();
            MeshField field = await RhinoHost.RunAsync(MeshField.Of(mesh, topology ? MeshVertexSpace.TopologyVertex : MeshVertexSpace.Vertex, height));
            using MeshContours contours = await RhinoHost.RunAsync(field.Levels(ModelGrid.Model, [level]));
            Curve section = Assert.Single(Assert.Single(contours.Cuts).Curves);
            Assert.True(section.IsClosed);
            Assert.Equal(36d, section.GetLength(), ModelGrid.Model.Absolute);
            BoundingBox bounds = section.GetBoundingBox(accurate: true);
            RhinoHost.PointsClose(new Point3d(0d, 0d, level), bounds.Min, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(12d, 6d, level), bounds.Max, ModelGrid.Model.Absolute);
        });

    [Fact]
    public async Task AFailedLevelIdentifiesItsRequestEvenWhenEarlierHeightsWereUsable() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 8), new Interval(0, 4), 1, 1);
        MeshField field = MeshField.Validated(sheet, MeshVertexSpace.Vertex, [0d, 4d, 8d, 12d]).ThrowIfFail();
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(field.Levels(ModelGrid.Model, [6d, 2d, double.NaN]), RhinoReason.OutOfRange);
        Assert.Equal(Some(2), fault.Index);
    }
}
