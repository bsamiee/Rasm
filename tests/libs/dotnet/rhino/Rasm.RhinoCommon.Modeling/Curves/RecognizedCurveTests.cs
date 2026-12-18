using Rasm.RhinoCommon.Modeling.Curves;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Curves;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RecognizedCurveTests {
    [Fact]
    public async Task RecognizingAnArcPreservesItsOpenSweepWhenRebuilt() {
        using ArcCurve curve = new(new Arc(new Circle(new Point3d(4, 7, -2), 9d), Math.PI / 3d));

        RecognizedCurve.Arcuate shape = Assert.IsType<RecognizedCurve.Arcuate>(Assert.Single(RecognizedCurve.Of(ModelGrid.Model, curve).ToSeq()));
        using Curve lowered = await RhinoHost.RunAsync(Assert.Single(shape.ToCurve().ToSeq()));

        Assert.Equal(Math.PI / 3d, shape.Value.Angle, ModelGrid.Model.Angle);
        Assert.Equal(3d * Math.PI, lowered.GetLength(), ModelGrid.Model.Absolute);
        Assert.False(lowered.IsClosed);
        RhinoHost.PointsClose(new Point3d(13, 7, -2), lowered.PointAtStart, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(8.5, 7 + 4.5 * Math.Sqrt(3d), -2), lowered.PointAtEnd, ModelGrid.Model.Absolute);
    }
}
