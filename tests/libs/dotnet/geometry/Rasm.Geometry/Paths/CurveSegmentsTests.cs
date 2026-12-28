using System.Numerics;
using CsCheck;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Paths;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests.Paths;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CurveSegmentsTests {
    [Theory]
    [InlineData("M 0 0 L 3 1 Q 5 2 4 4 C 3 6 1 6 0 4")]
    [InlineData("M 2 0 A 2 2 0 0 1 0 2 L 0 0 Z")]
    [InlineData("M 4 1 A 5 3 30 0 1 3 3")]
    public void APathComesBackFromItsCurveWithTheSegmentsItHad(string data) {
        VectorSubpath drawn = Assert.Single(VectorPath.From(data).ThrowIfFail().Subpaths);
        VectorSubpath returned = VectorSubpath.Of(drawn.Curve().ThrowIfFail(), 1e-6d).ThrowIfFail();

        Assert.Equal(drawn.Closed, returned.Closed);
        Assert.Equal(drawn.Spans.Map(static span => span.Segment.GetType()), returned.Segments.Map(static segment => segment.GetType()));
        Expect.Close(new VectorPath(drawn).Length, new VectorPath(returned).Length, 1e-7d);
        ((Complex low, Complex high), (Complex returnedLow, Complex returnedHigh)) = (Boxed(drawn), Boxed(returned));
        Expect.Close(low, returnedLow, 1e-9d);
        Expect.Close(high, returnedHigh, 1e-9d);
    }

    [Fact]
    public void AnyOtherCurveBecomesFewCubicsWithinTheTolerance()
        => Gen.Double[2d, 9d].Select(Gen.OneOf(1e-2d, 1e-4d, 1e-6d)).Sample(static (width, tolerance) => {
            ParametricCurve ellipse = ParametricCurve.Harmonic.Validated([(1, new(width, 0d, 0d), new(0d, 2d, 0d))]).ThrowIfFail();
            VectorSubpath drawn = VectorSubpath.Of(ellipse, tolerance).ThrowIfFail();

            Assert.True(drawn.Closed);
            Assert.InRange(drawn.Segments.Count, 1, 256);
            Assert.All(drawn.Spans, span => {
                VectorSegment.Cubic cubic = Assert.IsType<VectorSegment.Cubic>(span.Segment);
                Assert.All(Enumerable.Range(0, 9), step => {
                    (double share, double rest) = (step / 8d, 1d - step / 8d);
                    Complex at = rest * rest * rest * span.Start + 3d * rest * share * (rest * cubic.StartControl + share * cubic.EndControl) + share * share * share * cubic.End;
                    Assert.InRange(double.Abs(at.Real * at.Real / (width * width) + at.Imaginary * at.Imaginary / 4d - 1d), 0d, 1.1d * tolerance);
                });
            });
        });

    [Fact]
    public void AWholeCircleBecomesTwoArcsAndCloses() {
        ArcChain circle = ArcChain.Validated([new CircularArc(new(1d, 2d), new(4d, 2d), -double.Tau)], 1e-9d).ThrowIfFail();
        VectorSubpath drawn = VectorSubpath.Of(circle);

        Assert.Equal((true, 2), (drawn.Closed, drawn.Segments.Count));
        Expect.Close(6d * double.Pi, new VectorPath(drawn).Length, 1e-9d);
        (Complex low, Complex high) = Boxed(drawn);
        Expect.Close(new Complex(-2d, -1d), low, 1e-9d);
        Expect.Close(new Complex(4d, 5d), high, 1e-9d);
    }

    [Fact]
    public void ACurveThatLeavesThePlaneHasNoPath()
        => Expect.FailedReason(VectorSubpath.Of(ParametricCurve.Spline.Polyline([new(0d, 0d, 0d), new(1d, 0d, 1d)]).ThrowIfFail(), 1e-3d), GeometryReason.Shape);

    private static (Complex Low, Complex High) Boxed(VectorSubpath subpath) => new VectorPath(subpath).Bounds.Map(static box => (box.Min.Planar, box.Max.Planar)).ToFin().ThrowIfFail();
}
