using CsCheck;
using Rasm.RhinoCommon.Modeling.Curves;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Curves;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CurveFitTests {
    [Fact]
    public Task AChainSuspendedBetweenEqualHeightsReportsItsAnalyticSagAndLength()
        => Gen.Int[3, 12].Select(Gen.Int[3, 12], ModelGrid.Frame).SampleAsync(static async (halfSpan, scale, frame) => {
            double wide = (double)halfSpan / scale;
            double length = 2d * scale * double.Sinh(wide);
            Point3d apex = frame.Origin - scale * (double.Cosh(wide) - 1d) * frame.ZAxis;
            Seq<Point3d> ends = [frame.PointAt(-halfSpan, 0d), frame.PointAt(halfSpan, 0d)];
            await Assert.AllAsync<CatenaryShape>([
                new CatenaryShape.Parameter(scale), new CatenaryShape.Length(length), new CatenaryShape.Apex(apex), new CatenaryShape.Through(apex),
            ], async shape => {
                using Shapes<Curve> result = await RhinoHost.RunAsync(new CurveFit.Catenary(-frame.ZAxis, shape).Run(ModelGrid.Model, ends));
                Curve curve = Assert.Single(result.Values);
                RhinoHost.PointsClose(ends[0], curve.PointAtStart, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(ends[1], curve.PointAtEnd, ModelGrid.Model.Absolute);
                Finding.Catenary fit = Assert.Single(result.Findings.OfType<Finding.Catenary>());
                Assert.Equal(scale, fit.Parameter, ModelGrid.Model.Absolute);
                Assert.Equal(length, fit.Length, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(apex, fit.Apex, ModelGrid.Model.Absolute);
            });
        }, iter: 12);
}
