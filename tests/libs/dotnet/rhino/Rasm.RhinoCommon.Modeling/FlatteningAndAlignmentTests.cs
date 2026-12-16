using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Deformation;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class FlatteningAndAlignmentTests {
    [Fact]
    public async Task RestoringASquishedMarkReturnsItToItsOriginalStationOnTheTiltedSheet() {
        Plane frame = new(new Point3d(3, -5, 11), Vector3d.YAxis, Vector3d.ZAxis);
        using Mesh sheet = Mesh.CreateFromPlane(frame, new Interval(0, 10), new Interval(0, 8), 5, 4);
        using Point mark = new(frame.PointAt(3.5, 6.25));
        using SquishParameters parameters = new() { SaveMapping = true };
        using FlatShapes pattern = await RhinoHost.RunAsync(new Flattening.Squished(parameters)
            .Run(ModelGrid.Model, new FlatteningSubject(sheet) { Marks = [mark] }));
        Mesh flat = Assert.IsType<Mesh>(Assert.Single(pattern.Values));
        Point transferred = Assert.IsType<Point>(Assert.Single(pattern.Marks).Mark);
        Assert.Equal(0d, transferred.Location.Z, ModelGrid.Model.Absolute);
        using FlatShapes restored = await RhinoHost.RunAsync(new Flattening.Restored()
            .Run(ModelGrid.Model, new FlatteningSubject(flat) { Marks = [transferred] }));
        RhinoHost.PointsClose(frame.PointAt(3.5, 6.25), Assert.IsType<Point>(Assert.Single(restored.Marks).Mark).Location, ModelGrid.Model.Absolute);
        Assert.Empty(restored.Values);
    }

    [Fact]
    public async Task APlanarMeshWithoutASavedSquishMappingCannotRestoreMarks() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8), 5, 4);
        using Point mark = new(new Point3d(3, 2, 0));
        _ = await Expect.FailReasonAsync(new Flattening.Restored().Run(ModelGrid.Model, new FlatteningSubject(sheet) { Marks = [mark] }), RhinoReason.Mismatched);
    }

    [Fact]
    public async Task ACloudMarkCannotSilentlyDisappearFromAnUnrolledSheet() {
        using PlaneSurface sheet = new(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8));
        using Point mark = new(new Point3d(1, 4, 0));
        using PointCloud cloud = new([new Point3d(2, 2, 0)]);
        FlatteningSubject subject = new(sheet) { Marks = [mark, cloud] };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(new Flattening.Unrolled { Explode = Some(0d) }.Run(ModelGrid.Model, subject), RhinoReason.Mismatched);
        Assert.Equal(Some(1), fault.Index);
    }

    [Fact]
    public async Task AveragingMovesOnlySelectedNeighborsAndLeavesTheBorrowedCloudsApart() {
        using PointCloud first = new([Point3d.Origin, new Point3d(9, 0, 0)]);
        using PointCloud second = new([new Point3d(9, 0.2, 0), new Point3d(0, 0.2, 0)]);
        VertexAlignment align = new() { Distance = Some(0.3d), Average = true, Vertices = [Seq(true, false), Seq(false, true)] };
        using AlignedShapes result = await RhinoHost.RunAsync(align.Run(ModelGrid.Model, [first, second]));
        Assert.Equal(2, result.Moved);
        Assert.Collection(result.Values,
            value => {
                PointCloud left = Assert.IsType<PointCloud>(value);
                RhinoHost.PointsClose(new Point3d(0, 0.1, 0), left[0].Location, ModelGrid.Model.Absolute);
                Assert.Equal(new Point3d(9, 0, 0), left[1].Location);
            },
            value => {
                PointCloud right = Assert.IsType<PointCloud>(value);
                RhinoHost.PointsClose(new Point3d(0, 0.1, 0), right[1].Location, ModelGrid.Model.Absolute);
                Assert.Equal(new Point3d(9, 0.2, 0), right[0].Location);
            });
        Assert.Equal(0.2d, first[0].Location.DistanceTo(second[1].Location), ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task AnIncompleteMaskNamesItsSubjectBeforeMovingAnyVertex() {
        using Point point = new(Point3d.Origin);
        using PointCloud cloud = new([new Point3d(0.1, 0, 0), new Point3d(3, 0, 0)]);
        VertexAlignment align = new() { Distance = Some(1d), Vertices = [Seq(true), Seq(true)] };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(align.Run(ModelGrid.Model, [point, cloud]), RhinoReason.Mismatched);
        Assert.Equal(Some(1), fault.Index);
        Assert.Equal(Point3d.Origin, point.Location);
    }
}
