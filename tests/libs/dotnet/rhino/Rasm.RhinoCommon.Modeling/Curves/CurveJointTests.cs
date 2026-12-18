using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Curves;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Curves;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CurveJointTests {
    [Theory]
    [InlineData(BlendContinuity.Tangency, BlendContinuity.Curvature)]
    [InlineData(BlendContinuity.G3, BlendContinuity.G3)]
    [InlineData(BlendContinuity.G4, BlendContinuity.G4)]
    public async Task BulgesRequireOneContinuityThroughCurvature(BlendContinuity left, BlendContinuity right) {
        using LineCurve first = new(Point3d.Origin, new Point3d(4, 0, 0));
        using LineCurve second = new(new Point3d(6, 2, 0), new Point3d(6, 8, 0));
        CurveJoint.Blend blend = new(left, right) { Bulges = Some((0.5d, 1.5d)) };
        _ = await Expect.FailReasonAsync(blend.Run(ModelGrid.Model, (new CurvePick(first, first.Domain.T1), new CurvePick(second, second.Domain.T0))),
            RhinoReason.Unsupported);
    }

    [Fact]
    public async Task ABulgedBlendMeetsBothInteriorPicksWithTheirSelectedTangents() {
        using LineCurve first = new(new Point3d(10, 0, 0), Point3d.Origin);
        using LineCurve second = new(new Point3d(12, 8, 0), new Point3d(12, 0, 0));
        CurveJoint.Blend blend = new(BlendContinuity.Tangency, BlendContinuity.Tangency) { Bulges = Some((0.75d, 1.25d)) };
        using Shapes<Curve> made = await RhinoHost.RunAsync(blend.Run(ModelGrid.Model,
            (new CurvePick(first, first.Domain.ParameterAt(0.3d)), new CurvePick(second, second.Domain.ParameterAt(0.75d)))));
        Curve bridge = Assert.Single(made.Values);
        RhinoHost.PointsClose(new Point3d(7, 0, 0), bridge.PointAtStart, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(12, 2, 0), bridge.PointAtEnd, ModelGrid.Model.Absolute);
        Assert.InRange(Vector3d.VectorAngle(Vector3d.XAxis, bridge.TangentAtStart), 0d, ModelGrid.Model.Angle);
        Assert.InRange(Vector3d.VectorAngle(Vector3d.YAxis, bridge.TangentAtEnd), 0d, ModelGrid.Model.Angle);
    }

    [Fact]
    public async Task APositionBlendCanStartAtAReversedEndpoint() {
        using LineCurve first = new(Point3d.Origin, new Point3d(4, 0, 0));
        using LineCurve second = new(new Point3d(6, 2, 0), new Point3d(6, 8, 0));
        CurveJoint.Blend blend = new(BlendContinuity.Position, BlendContinuity.Position) { Bulges = Some((1d, 1d)) };
        using Curve bridge = await RhinoHost.RunAsync(blend.Run(ModelGrid.Model,
            (new CurvePick(first, first.Domain.T0) { Reversed = true }, new CurvePick(second, second.Domain.Mid))).Bind(static made => made.Only));
        Assert.Equal(Point3d.Origin, bridge.PointAtStart);
        Assert.Equal(new Point3d(6, 5, 0), bridge.PointAtEnd);
    }

    [Fact]
    public async Task ThreeTangenciesLocateTheIncenterOfAThreeFourFiveTriangle() {
        using LineCurve a = new(Point3d.Origin, new Point3d(4d, 0d, 0d));
        using LineCurve b = new(new Point3d(4d, 0d, 0d), new Point3d(0d, 3d, 0d));
        using LineCurve c = new(new Point3d(0d, 3d, 0d), Point3d.Origin);
        CurvePick first = new(a, a.Domain.ParameterAt(0.25d));
        CurvePick second = new(b, b.Domain.ParameterAt(0.6d));
        CurvePick third = new(c, c.Domain.ParameterAt(2d / 3d));
        using Shapes<Curve> made = await RhinoHost.RunAsync(new CurveJoint.TangentCircle { Third = third }.Run(ModelGrid.Model, (first, second)));
        ArcCurve circle = Assert.IsType<ArcCurve>(Assert.Single(made.Values));
        Assert.Equal(1d, circle.Radius, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(1d, 1d, 0d), circle.Arc.Center, ModelGrid.Model.Absolute);
    }
}
