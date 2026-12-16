using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Placement;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class FieldGrid : IDisposable {
    public Mesh Sheet { get; } = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 8), new Interval(0, 4), 1, 1);
    public void Dispose() => Sheet.Dispose();
}

public sealed class SectionsTests(FieldGrid grid) : IClassFixture<FieldGrid> {
#if !WINDOWS
    [Fact]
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
            MeshField curvature = await RhinoHost.RunAsync(RhinoHost.Bound(MeshField.Of(shells, MeshFieldKind.Gaussian)));
            Assert.Equal(4d * double.Pi * count, Assert.Single(curvature.TotalAngleDefect.ToSeq()), ModelGrid.Model.Angle);
        }, iter: 12);
#endif

    [Theory]
    [InlineData(3)]
    [InlineData(5)]
    public void MeshFieldRequiresOneScalarPerVertex(int count) {
        _ = Expect.FailedReason(MeshField.Validated(grid.Sheet, MeshVertexSpace.Vertex, toSeq(Enumerable.Repeat(1d, count))), RhinoReason.Mismatched);
    }

    [Fact]
    public void MeshFieldReportsEveryNonFiniteScalarAtItsOriginalVertex() {
        Error failure = MeshField.Validated(grid.Sheet, MeshVertexSpace.Vertex, [double.NaN, 4d, double.PositiveInfinity, double.NegativeInfinity]).RequireFailure();
        Assert.Equal([Some(0), Some(2), Some(3)], failure.Failures<Fault<RhinoReason>>().Select(static fault => {
            Assert.Equal(Some(RhinoReason.OutOfRange), fault.Reason);
            return fault.Index;
        }));
    }

    [Fact]
    public async Task TheLaplacianRefusesVertexValuesEvenWhenTheTopologyHasTheSameCount() {
        MeshField field = MeshField.Validated(grid.Sheet, MeshVertexSpace.Vertex, [0d, 4d, 8d, 12d]).ThrowIfFail();
        _ = await Expect.FailReasonAsync(field.Laplacian(grid.Sheet), RhinoReason.Mismatched);
    }

    [Fact]
    public Task HeightLevelsOfAFoldedMeshAreItsHorizontalPlaneSections()
        => Gen.Int[1, 4].Select(Gen.Int[0, 7], Gen.Bool, Gen.Bool).SampleAsync(static async (divisions, eighth, welded, topology) => {
            using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 12, 6, 8), divisions, divisions, divisions);
            mesh.Unweld(0.5d, modifyNormals: true);
            mesh.Vertices.CombineIdentical(ignoreNormals: welded, ignoreAdditional: welded);
            double level = eighth + 0.3;
            MeshField field = (topology
                ? MeshField.Validated(mesh, MeshVertexSpace.TopologyVertex, toSeq(Enumerable.Range(0, mesh.TopologyVertices.Count).Select(i => (double)mesh.TopologyVertices[i].Z)))
                : MeshField.Validated(mesh, MeshVertexSpace.Vertex, toSeq(mesh.Vertices.Select(static at => (double)at.Z)))).ThrowIfFail();
            (_, Seq<Curve> curves) = Assert.Single(await RhinoHost.RunAsync(field.Levels(ModelGrid.Model, mesh, [level])));
            using Curve section = Assert.Single(curves);
            Assert.True(section.IsClosed);
            Assert.Equal(36d, section.GetLength(), ModelGrid.Model.Absolute);
            BoundingBox bounds = section.GetBoundingBox(accurate: true);
            RhinoHost.PointsClose(new Point3d(0d, 0d, level), bounds.Min, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(12d, 6d, level), bounds.Max, ModelGrid.Model.Absolute);
        });

    [Fact]
    public async Task CloudCannotBypassItsSectionSpecificSettings() {
        using PointCloud cloud = new([Point3d.Origin]);

        _ = await Expect.FailReasonAsync(new Section(new FrameArray.Through([Plane.WorldXY])).Run(ModelGrid.Model, new SectionSubject.Shape(cloud)), RhinoReason.Mismatched);
    }

    [Fact]
    public async Task ASingularPlacementCannotFlattenTheSubjectIntoTheCutPlane() {
        SectionSubject.Shape placed = new(grid.Sheet) { Xform = Transform.PlanarProjection(Plane.WorldXY) };
        _ = await Expect.FailReasonAsync(new Section(new FrameArray.Through([Plane.WorldXY])).Run(ModelGrid.Model, placed), RhinoReason.Declined);
    }

    [Fact]
    public async Task AFailedLevelIdentifiesItsRequestEvenWhenEarlierHeightsWereUsable() {
        MeshField field = MeshField.Validated(grid.Sheet, MeshVertexSpace.Vertex, [0d, 4d, 8d, 12d]).ThrowIfFail();
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(field.Levels(ModelGrid.Model, grid.Sheet, [6d, 2d, double.NaN]), RhinoReason.OutOfRange);
        Assert.Equal(Some(2), fault.Index);
    }

    [Fact]
    public async Task ASectionMissKeepsItsSlotBetweenTwoCutsOfATranslatedBox() {
        using Brep box = new Box(new BoundingBox(0, 0, 4, 8, 6, 14)).ToBrep();
        SectionSubject subject = new SectionSubject.Shape(box) { Xform = Transform.Translation(17, -9, 10) };
        Seq<Plane> planes = Seq(21d, 8d, 17d).Map(static height => new Plane(new Point3d(0, 0, height), Vector3d.ZAxis));
        using SectionShapes result = await RhinoHost.RunAsync(new Section(new FrameArray.Through(planes)).Run(ModelGrid.Model, subject));
        Assert.Equal(3, result.Cuts.Count);
        Assert.Empty(result.Cuts[1].Curves);
        Assert.All(result.Cuts, static cut => Assert.Empty(cut.Points));
        Assert.All(Seq(0, 2), index => {
            Curve curve = Assert.Single(result.Cuts[index].Curves);
            using AreaMassProperties area = AreaMassProperties.Compute(curve);
            Assert.Equal(48d, area.Area, 28d * ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(21, -6, planes[index].OriginZ), area.Centroid, ModelGrid.Model.Absolute);
        });
        Assert.Equal(new Point3d(0, 0, 4), box.GetBoundingBox(accurate: true).Min);
    }

    [Fact]
    public async Task AFittedScanUsesTheSliceInCloudCoordinatesAndReturnsTheRingInWorldCoordinates() {
        const double Radius = 5d;
        double error = ModelGrid.Model.Absolute;
        using PointCloud cloud = new(
            from layer in Enumerable.Range(-2, 5)
            from step in Enumerable.Range(0, 720)
            let angle = step * double.Tau / 720d
            let distance = (layer == 0 ? Radius : 2d * Radius) + error * double.Sin(7d * angle) / 5d
            select new Point3d(distance * double.Cos(angle), distance * double.Sin(angle), 5d + layer * 0.25));
        Plane frame = new(new Point3d(17, -3, 9), Vector3d.YAxis, Vector3d.ZAxis);
        Plane slice = new(frame.PointAt(0, 0, 5), frame.XAxis, frame.YAxis);
        SectionSubject.Cloud scan = new(cloud) {
            Xform = Transform.PlaneToPlane(Plane.WorldXY, frame),
            Form = new CloudSection.Fitted(Slab: 0.1, Spacing: 0.05),
        };
        using SectionShapes result = await RhinoHost.RunAsync(new Section(new FrameArray.Through([slice])).Run(ModelGrid.Model, scan));
        Curve ring = Assert.Single(Assert.Single(result.Cuts).Curves);
        Assert.True(ring.IsClosed);
        Assert.Equal(double.Tau * Radius, ring.GetLength(), double.Tau * 2d * error);
        Assert.All(Enumerable.Range(0, 96), index => {
            Point3d point = ring.PointAtNormalizedLength(index / 96d);
            Assert.InRange(double.Abs(slice.DistanceTo(point)), 0d, error);
            Assert.Equal(Radius, point.DistanceTo(slice.Origin), 2d * error);
        });
    }
}
