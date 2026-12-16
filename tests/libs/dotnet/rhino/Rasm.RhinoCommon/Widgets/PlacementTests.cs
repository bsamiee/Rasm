using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Widgets;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Widgets;

public sealed class PlacementTests {
    [Fact]
    public void APolarOffsetFollowsTheLocalAxesAsTheViewportPointSizeChanges()
        => ModelGrid.Frame.Select(ModelGrid.Size, ModelGrid.Fraction).Sample(static (frame, radius, share) => {
            ScalarScope scope = new(static (_, _) => throw new InvalidOperationException(), static (_, _) => throw new InvalidOperationException(),
                static (_, _) => false, default, radius);
            double angle = share * Math.Tau;
            ScalarPoint marker = ScalarPoint.Polar(frame, Scalar.PointSize, angle);
            Transform rotation = Transform.Rotation(angle, frame.ZAxis, frame.Origin);
            Point3d expected = rotation * (frame.Origin + radius * frame.XAxis);

            RhinoHost.PointsClose(expected, marker.Value(scope), RhinoMath.SqrtEpsilon);
            RhinoHost.PointsClose(frame.Origin + 2d * (expected - frame.Origin), marker.Value(scope with { PointSize = 2d * radius }), RhinoMath.SqrtEpsilon);
        });

    [Theory]
    [InlineData(2)]
    [InlineData(4)]
    public void APointEditRefusesMissingAndSurplusCoordinatesBeforeWritingAnyComponent(int count)
        => Expect.FailedReason(BoundComponents.With(Point3d.Origin, toSeq(Enumerable.Range(1, count).Select(static value => (double)value))), RhinoReason.Mismatched);
}
