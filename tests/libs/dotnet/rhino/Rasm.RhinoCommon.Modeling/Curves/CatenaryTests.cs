using CsCheck;
using Rasm.RhinoCommon.Modeling.Curves;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Curves;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CatenaryTests {
    [Fact]
    public Task AChainSuspendedBetweenEqualHeightsReportsItsAnalyticSagAndLength()
        => Gen.Int[3, 12].Select(Gen.Int[3, 12], ModelGrid.Frame).SampleAsync(static async (halfSpan, scale, frame) => {
            double wide = (double)halfSpan / scale;
            double length = 2d * scale * double.Sinh(wide);
            Point3d apex = frame.Origin - scale * (double.Cosh(wide) - 1d) * frame.ZAxis;
            (Point3d Start, Point3d End) ends = (frame.PointAt(-halfSpan, 0d), frame.PointAt(halfSpan, 0d));
            await Assert.AllAsync<Catenary>([
                new Catenary.Parameter(-frame.ZAxis, scale), new Catenary.Length(-frame.ZAxis, length), new Catenary.Apex(-frame.ZAxis, apex), new Catenary.Through(-frame.ZAxis, apex),
            ], async chain => {
                using Shapes<Curve> result = await RhinoHost.RunAsync(chain.Run(ModelGrid.Model, ends));
                Curve curve = Assert.Single(result.Values);
                RhinoHost.PointsClose(ends.Start, curve.PointAtStart, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(ends.End, curve.PointAtEnd, ModelGrid.Model.Absolute);
                Finding.Catenary fit = Assert.Single(result.Findings.OfType<Finding.Catenary>());
                Assert.Equal(scale, fit.Parameter, ModelGrid.Model.Absolute);
                Assert.Equal(length, fit.Length, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(apex, fit.Apex, ModelGrid.Model.Absolute);
            });
        }, iter: 12);
}
