using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Placement;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class SectionsTests {
    [Theory]
    [InlineData(2)]
    [InlineData(4)]
    public void MeshFieldRequiresOneScalarPerVertex(int count) {
        using Mesh mesh = FieldTriangle();
        Fault<RhinoReason> fault = MeshField.Validated(mesh, MeshVertexSpace.Vertex, toSeq(Enumerable.Repeat(1d, count))).RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal(RhinoReason.Mismatched, fault.Reason);
    }

    [Theory]
    [InlineData(double.NaN, 0)]
    [InlineData(double.PositiveInfinity, 1)]
    [InlineData(double.NegativeInfinity, 2)]
    public void MeshFieldReportsTheNonFiniteScalarAtItsVertex(double scalar, int vertex) {
        using Mesh mesh = FieldTriangle();
        Seq<double> values = toSeq(Enumerable.Range(0, 3).Select(index => index == vertex ? scalar : index));

        Fault<RhinoReason> fault = MeshField.Validated(mesh, MeshVertexSpace.Vertex, values).RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.OutOfRange), Some(vertex)), (fault.Reason, fault.Index));
    }

    [Fact]
    public Task HeightLevelsOfAFoldedMeshAreItsHorizontalPlaneSections()
        => Gen.Int[1, 4].Select(Gen.Int[0, 7], Gen.Bool).SampleAsync(static async (divisions, eighth, welded) => {
            using Mesh? created = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 12, 6, 8), divisions, divisions, divisions);
            Mesh mesh = Assert.IsType<Mesh>(created);
            mesh.Vertices.CombineIdentical(ignoreNormals: welded, ignoreAdditional: welded);
            double level = eighth + 0.3;
            MeshField field = MeshField.Validated(mesh, MeshVertexSpace.Vertex, toSeq(mesh.Vertices.Select(static at => (double)at.Z))).ThrowIfFail();
            (_, Seq<Curve> curves) = Assert.Single(await RhinoHost.RunAsync(field.Levels(ModelGrid.Model, mesh, [level])));
            using Curve section = Assert.Single(curves);
            Assert.True(section.IsClosed);
            Assert.Equal(36d, section.GetLength(), ModelGrid.Model.Absolute);
            BoundingBox bounds = section.GetBoundingBox(accurate: true);
            Assert.InRange(bounds.Min.DistanceTo(new Point3d(0d, 0d, level)) + bounds.Max.DistanceTo(new Point3d(12d, 6d, level)), 0d, ModelGrid.Model.Absolute);
        });

    [Fact]
    public async Task CloudCannotBypassItsSectionSpecificSettings() {
        using PointCloud cloud = new([Point3d.Origin]);

        Error failure = await new Section(new FrameArray.Through([Plane.WorldXY])).Run(ModelGrid.Model, new SectionSubject.Shape(cloud)).RequireFailureAsync();
        Assert.Equal(RhinoReason.Mismatched, failure.Single<Fault<RhinoReason>>().Reason);
    }

    private static Mesh FieldTriangle() {
        Mesh mesh = new();
        mesh.Vertices.AddVertices([new Point3d(10, 20, 30), new Point3d(16, 21, 32), new Point3d(11, 28, 35)]);
        mesh.Faces.AddFace(0, 1, 2);
        return mesh;
    }

    [Fact]
    public async Task AFailedLevelIdentifiesItsRequestEvenWhenEarlierHeightsWereUsable() {
        using Mesh mesh = FieldTriangle();
        MeshField field = MeshField.Validated(mesh, MeshVertexSpace.Vertex, [0d, 4d, 8d]).ThrowIfFail();
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(field.Levels(ModelGrid.Model, mesh, [6d, 2d, double.NaN]), RhinoReason.OutOfRange);
        Assert.Equal(Some(2), fault.Index);
    }

    [Fact]
    public async Task ASectionMissKeepsItsSlotBetweenTwoCutsOfATranslatedBox() {
        using Brep box = new Box(new BoundingBox(0, 0, 4, 8, 6, 14)).ToBrep();
        SectionSubject subject = new SectionSubject.Shape(box) { Xform = Transform.Translation(17, -9, 10) };
        Seq<Plane> planes = Seq(21d, 8d, 17d).Map(static height => new Plane(new Point3d(0, 0, height), Vector3d.ZAxis));
        using SectionShapes result = await RhinoHost.RunAsync(new Section(new FrameArray.Through(planes)).Run(ModelGrid.Model, subject));
        Assert.Equal(planes, result.Cuts.Map(static cut => cut.Plane));
        Assert.Empty(result.Cuts[1].Curves);
        Assert.All(result.Cuts, static cut => Assert.Empty(cut.Points));
        Assert.All(Seq(0, 2), index => {
            Curve curve = Assert.Single(result.Cuts[index].Curves);
            using AreaMassProperties area = AreaMassProperties.Compute(curve);
            Assert.Equal(48d, area.Area, 28d * ModelGrid.Model.Absolute);
            Assert.InRange(area.Centroid.DistanceTo(new Point3d(21, -6, planes[index].OriginZ)), 0d, ModelGrid.Model.Absolute);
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
