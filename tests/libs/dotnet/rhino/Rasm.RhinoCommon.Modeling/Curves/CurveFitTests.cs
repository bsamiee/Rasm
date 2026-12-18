using CsCheck;
using Rasm.RhinoCommon.Modeling.Curves;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Curves;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CurveFitTests {
    [Fact]
    public Task AChainSuspendedBetweenEqualHeightsReportsItsAnalyticSagAndLength()
        => Gen.Int[3, 12].Select(Gen.Int[3, 12], ModelGrid.Frame).SampleAsync(static async (halfSpan, scale, frame) => {
            CurveFit.Catenary chain = new(-frame.ZAxis, new CatenaryShape.Parameter(scale));
            Seq<Point3d> ends = [frame.PointAt(-halfSpan, 0d), frame.PointAt(halfSpan, 0d)];
            using Shapes<Curve> result = await RhinoHost.RunAsync(chain.Run(ModelGrid.Model, ends));
            Finding.Catenary fit = Assert.Single(result.Findings.OfType<Finding.Catenary>());
            double wide = (double)halfSpan / scale;
            double sag = scale * (double.Cosh(wide) - 1d);
            Assert.Equal(2d * scale * double.Sinh(wide), fit.Length, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(frame.Origin - sag * frame.ZAxis, fit.Apex, ModelGrid.Model.Absolute);
        }, iter: 12);
}
