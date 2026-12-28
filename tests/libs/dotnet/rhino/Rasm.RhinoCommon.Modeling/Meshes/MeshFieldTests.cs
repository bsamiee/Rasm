using CsCheck;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Placement;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeshFieldTests {
    [Fact]
    public void AFieldNamesEveryVertexWithoutAFiniteValue() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 8), new Interval(0, 4), 1, 1);
        Error failure = MeshField.Validated(sheet, MeshVertexSpace.Vertex, [double.NaN, 4d, double.PositiveInfinity, double.NegativeInfinity]).RequireFailure();
        Assert.Equal([Some(0), Some(2), Some(3)], failure.Failures<Fault<RhinoReason>>().Select(static fault => fault.Index));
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
    public async Task TheTotalOfALinearFieldIsExactWhereTheFacesAreUneven() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 8), new Interval(0, 4), 1, 1);
        using Mesh finer = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(8, 12), new Interval(0, 4), 4, 3);
        sheet.Append(finer);
        MeshField across = MeshField.Validated(sheet, MeshVertexSpace.Vertex, toSeq(sheet.Vertices.ToPoint3dArray()).Map(static point => point.X)).ThrowIfFail();
        (double total, double area) = await RhinoHost.RunAsync(across.Integral());
        Assert.Equal(48d, area, ModelGrid.Model.Absolute);
        Assert.Equal(288d, total, ModelGrid.Model.Absolute);
    }
}

public sealed class ImplicitMeshTests {
    [Fact]
    public async Task ASphereMeshedFromItsFieldIsClosedAndLiesOnItsRadius() {
        Point3d center = new(3, -2, 5);
        ScalarField field = ScalarField.Sphere.Validated(center.ToVector3D(), 4d).ThrowIfFail();
        using Mesh mesh = await RhinoHost.RunAsync(new ImplicitMesh(32) { RootSteps = 5 }.Single(ModelGrid.Model, field));
        Assert.True(mesh.IsValidWithLog(out string log), log);
        Assert.True(mesh.IsClosed);
        const double Cell = 8d / 32d;
        Assert.All(mesh.Vertices.ToPoint3dArray(), point => Assert.Equal(4d, center.DistanceTo(point), Cell / 4d));
    }

    [Fact]
    public async Task AFieldWithoutAValueSomewhereGivesNoMesh() {
        ScalarField field = new ScalarField.Function(static point => point.X > 5d ? double.NaN : point.Length() - 4d, None);
        _ = await Expect.FailReasonAsync(new ImplicitMesh(16) { Within = new BoundingBox(-6, -6, -6, 6, 6, 6) }.Run(ModelGrid.Model, field), RhinoReason.Invalid);
    }
}
