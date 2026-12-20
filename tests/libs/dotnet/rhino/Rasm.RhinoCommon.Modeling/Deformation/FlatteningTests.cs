using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Deformation;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Deformation;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FlatteningTests {

    // --- [SQUISH_MAPPING]

    [Fact]
    public async Task RestoringASquishedMarkReturnsItToItsOriginalStationOnTheTiltedSheet() {
        Plane frame = new(new Point3d(3, -5, 11), Vector3d.YAxis, Vector3d.ZAxis);
        using Mesh sheet = Mesh.CreateFromPlane(frame, new Interval(0, 10), new Interval(0, 8), 5, 4);
        using Point mark = new(frame.PointAt(3.5, 6.25));
        using SquishParameters parameters = new() { SaveMapping = true };
        using FlatShapes pattern = await RhinoHost.RunAsync(new Flattening.Squished(parameters)
            .Run(ModelGrid.Model, new FlatteningSubject(sheet) { Marks = [mark] }));
        (Mesh planar, Mesh original) = Assert.Single(pattern.Meshes.ToSeq());
        Assert.True(planar.IsValidWithLog(out string log), log);
        Assert.All(planar.Vertices.ToPoint3dArray(), static point => Assert.Equal(0d, point.Z, ModelGrid.Model.Absolute));
        Assert.All(original.Vertices.ToPoint3dArray(), point => Assert.Equal(frame.OriginX, point.X, ModelGrid.Model.Absolute));
        Mesh flat = Assert.IsType<Mesh>(Assert.Single(pattern.Values));
        Point transferred = Assert.IsType<Point>(Assert.Single(pattern.Marks).Mark);
        using FlatShapes restored = await RhinoHost.RunAsync(new Flattening.Restored()
            .Run(ModelGrid.Model, new FlatteningSubject(flat) { Marks = [transferred] }));
        RhinoHost.PointsClose(frame.PointAt(3.5, 6.25), Assert.IsType<Point>(Assert.Single(restored.Marks).Mark).Location, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task APlanarMeshWithoutASavedSquishMappingCannotRestoreMarks() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 10), new Interval(0, 8), 5, 4);
        using Point mark = new(new Point3d(3, 2, 0));
        _ = await Expect.FailReasonAsync(new Flattening.Restored().Run(ModelGrid.Model, new FlatteningSubject(sheet) { Marks = [mark] }), RhinoReason.Mismatched);
    }

    // --- [UNROLLED_MARKS]

    [Fact]
    public async Task TakingTheUnrolledSheetReleasesItsMarksWithoutLosingTheirSourceIndices() {
        using PlaneSurface sheet = new(Plane.WorldYZ, new Interval(0, 8), new Interval(0, 5));
        using Point pin = new(new Point3d(0, 1, 1));
        using LineCurve seam = new(pin.Location, new Point3d(0, 5, 4));
        Flattening.Unrolled unroll = new() { Explode = OperatingSystem.IsMacOS() ? None : Some(0d) };
        using FlatShapes flat = await RhinoHost.RunAsync(RhinoHost.Bound(unroll.Run(ModelGrid.Model, new FlatteningSubject(sheet) { Marks = [pin, seam] })));
        (GeometryBase mark, Option<int> source) = Assert.Single(flat.Marks, static row => row.Mark is Curve);
        Assert.Equal(Some(1), source);
        Assert.Equal(5d, Assert.IsType<Curve>(mark, exactMatch: false).GetLength(), ModelGrid.Model.Absolute);
        Assert.Equal(Some(0), Assert.Single(flat.Marks, static row => row.Mark is Point).Source);
        using GeometryBase result = await RhinoHost.RunAsync(flat.Only);
        Assert.All(flat.Marks, static row => Assert.True(row.Mark.Disposed));
        Assert.Equal(40d, Assert.IsType<Brep>(result).GetArea(), 26d * ModelGrid.Model.Absolute);
        Assert.False(pin.Disposed);
        Assert.False(seam.Disposed);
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
}
