using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Deformation;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Deformation;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FlatteningTests {
    [Fact]
    public async Task AMarkOnASquishedPatternGoesBackToItsStationOnTheTiltedSheet() {
        Plane frame = new(new Point3d(3, -5, 11), Vector3d.YAxis, Vector3d.ZAxis);
        using Mesh sheet = Mesh.CreateFromPlane(frame, new Interval(0, 10), new Interval(0, 8), 5, 4);
        using Point mark = new(frame.PointAt(3.5, 6.25));
        using SquishParameters parameters = new() { SaveMapping = true };
        using FlatShapes pattern = await RhinoHost.RunAsync(new Flattening.Squished(parameters).Run(ModelGrid.Model, new FlatteningSubject(sheet) { Marks = [mark] }));
        Point laid = Assert.IsType<Point>(Assert.Single(pattern.Marks).Mark);
        Assert.Equal(0d, laid.Location.Z, ModelGrid.Model.Absolute);
        using FlatShapes restored = await RhinoHost.RunAsync(
            Flattening.Restored.Run(ModelGrid.Model, new FlatteningSubject(Assert.Single(pattern.Values)) { Marks = [laid] }));
        RhinoHost.PointsClose(mark.Location, Assert.IsType<Point>(Assert.Single(restored.Marks).Mark).Location, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task EveryMarkFollowsAnUnrolledSheetUnderItsOwnPlaceOrIsRefusedByIt() {
        using PlaneSurface sheet = new(Plane.WorldYZ, new Interval(0, 8), new Interval(0, 5));
        using Point pin = new(new Point3d(0, 1, 1));
        using LineCurve seam = new(pin.Location, new Point3d(0, 5, 4));
        using PointCloud cloud = new([pin.Location]);
        Flattening.Unrolled unroll = new() { Explode = OperatingSystem.IsMacOS() ? None : Some(0d) };
        using FlatShapes flat = await RhinoHost.RunAsync(RhinoHost.Bound(unroll.Run(ModelGrid.Model, new FlatteningSubject(sheet) { Marks = [pin, seam] })));
        Assert.Equal(40d, Assert.IsType<Brep>(Assert.Single(flat.Values)).GetArea(), 26d * ModelGrid.Model.Absolute);
        (GeometryBase mark, Option<int> source) = Assert.Single(flat.Marks, static row => row.Mark is Curve);
        Assert.Equal(Some(1), source);
        Assert.Equal(5d, Assert.IsType<Curve>(mark, exactMatch: false).GetLength(), ModelGrid.Model.Absolute);
        Assert.Equal(Some(0), Assert.Single(flat.Marks, static row => row.Mark is Point).Source);
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(unroll.Run(ModelGrid.Model, new FlatteningSubject(sheet) { Marks = [pin, cloud] }), RhinoReason.Mismatched);
        Assert.Equal(Some(1), fault.Index);
    }
}
