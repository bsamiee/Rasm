using System.Numerics;
using CsCheck;
using Rasm.Geometry.Curves;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests.Curves;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class VectorPathTests {
    private static VectorPath Read(string data) => VectorPath.From(data).ThrowIfFail();

    // --- [READING]

    [Theory]
    [InlineData("M 1.2.3.4.5", "M1.2 .3L.4 .5")]
    [InlineData("M 10-20+30-40", "M10 -20L30 -40")]
    [InlineData("M 1e2-1E2", "M100 -100")]
    [InlineData("M\t100\n100\fL\r200 , 200", "M100 100L200 200")]
    [InlineData("M120,120 h25 a25,25 0 10 -25,25z", "M120 120L145 120A25 25 0 1 0 120 145Z")]
    [InlineData("M200,120 h-25 a25,25 0 1125,25 z", "M200 120L175 120A25 25 0 1 1 200 145Z")]
    [InlineData("M120 20 v20 20", "M120 20L120 40 120 60")]
    [InlineData("m 0 0 l 3 -4 z l 1 1", "M0 0L3 -4ZM0 0L1 1")]
    [InlineData("M10 20c0 10 10 10 10 0s10-10 10 0", "M10 20C10 30 20 30 20 20C20 10 30 10 30 20")]
    [InlineData("M10 20q5 5 10 0t10 0L40 20T50 20", "M10 20Q15 25 20 20Q25 15 30 20L40 20Q40 20 50 20")]
    [InlineData("M5 5A0 3 0 0 1 9 9a2 2 0 0 1 0 0", "M5 5L9 9")]
    public void ShortenedDataReadsAsItsPlainForm(string shortened, string plain) => Assert.Equal(Read(plain), Read(shortened));

    [Theory]
    [InlineData("M 20 100 H 40#90", "M 20 100 L 40 100", "#90")]
    [InlineData("M 10,10 L 20,20,30", "M 10 10 L 20 20", ",30")]
    [InlineData("M 0,0 L 10,10 L 20.,30.", "M 0 0 L 10 10", "L 20.,30.")]
    [InlineData("M280,120 h25 a25,25 0 6 0 -25,25 z", "M 280 120 L 305 120", "a25,25 0 6 0 -25,25 z")]
    [InlineData("M0 0L1 1,Z", "M 0 0 L 1 1", ",Z")]
    [InlineData("M0 0L1e999 1", "M 0 0", "L1e999 1")]
    [InlineData("L1 1", "", "L1 1")]
    public void FaultyDataDrawsUpToItsFault(string data, string drawn, string unread) {
        (VectorPath path, Option<string> rest) = VectorPath.Read(data);
        Assert.Equal((drawn, Some(unread)), (path.To(), rest));
        Assert.Equal(Some(unread), Expect.FailedReason(VectorPath.From(data), GeometryReason.Malformed).SubjectAs<string>());
    }

    // --- [WRITING]

    [Theory]
    [InlineData("m 584123.25,4512345.5 0.1,0 0.2,0 c 0.1,0.2 0.3,0.4 0.6,0.7", "M 584123.25 4512345.5 L 584123.35 4512345.5 L 584123.55 4512345.5 C 584123.65 4512345.7 584123.85 4512345.9 584124.15 4512346.2")]
    [InlineData("M.1.2h.2v.1Q12.345678 9 1e-7 5a12.5 7.25 30 0 1 .3-.1z", "M 0.1 0.2 L 0.3 0.2 L 0.3 0.3 Q 12.345678 9 1E-07 5 A 12.5 7.25 30 0 1 0.3000001 4.9 Z")]
    [InlineData("M5 5zM1 1", "M 5 5 Z M 1 1")]
    [InlineData("", "")]
    public void WrittenDataKeepsEachKindAndNumber(string data, string written) {
        Assert.Equal(written, Read(data).To());
        Assert.Equal(Read(data), Read(written));
    }

    // --- [ARCS]

    [Theory]
    [InlineData(false, true, 0d, 0.5d)]
    [InlineData(false, false, 1d, -0.5d)]
    [InlineData(true, true, 1d, 1.5d)]
    [InlineData(true, false, 0d, -1.5d)]
    public void FlagsChooseTheCenterAndTheWayAnArcTurns(bool large, bool sweep, double center, double halfTurns) {
        EllipticalArc arc = new VectorSegment.Arc(1d, -1d, 0d, large, sweep, Complex.ImaginaryOne).Centered(Complex.One).ToFin().ThrowIfFail();
        Expect.Close(new Complex(center, center), arc.Center, 1e-14d);
        Expect.Close(halfTurns * double.Pi, arc.Sweep, 1e-14d);
        Expect.Close(Complex.One, arc.At(0d), 1e-14d);
        Expect.Close(Complex.ImaginaryOne, arc.At(1d), 1e-14d);
    }

    [Theory]
    [InlineData("M10 0A10 10 0 0 1 0 10", 1f, 0f, 0f, -1f, "M 10 0 A 10 10 0 0 0 0 -10")]
    [InlineData("M10 0A10 10 0 0 1 0 10", 2f, 0f, 0f, 1f, "M 20 0 A 20 10 0 0 1 0 10")]
    [InlineData("M0 0A5 3 30 1 0 8 1", 0f, 1f, -1f, 0f, "M 0 0 A 5 3 120 1 0 -1 8")]
    [InlineData("M0 0A3 5 30 1 0 8 1", 1f, 0f, 0f, 1f, "M 7 7 A 3 5 30 1 0 15 8")]
    public void MovedArcsStayArcs(string data, float m11, float m12, float m21, float m22, string moved)
        => Assert.Equal(moved, Read(data).Transformed(new Matrix3x2(m11, m12, m21, m22, m11 is 1f && m22 is 1f ? 7f : 0f, m11 is 1f && m22 is 1f ? 7f : 0f)).To());

    [Theory]
    [InlineData("M1 2A5 3 30 1 0 8 1")]
    [InlineData("M1 2A3 5 -70 0 1 4 4")]
    [InlineData("M1 2A1 2 15 0 1 9 -4")]
    public void AShearedArcFollowsItsShearedCurve(string data) {
        Matrix3x2 shear = new(1.5f, 0.25f, -2f, 0.75f, 3f, -1f);
        Assert.IsType<VectorSegment.Arc>(Assert.Single(Assert.Single(Read(data).Transformed(shear).Subpaths).Segments));
        ((Complex low, Complex high), (Complex curveLow, Complex curveHigh)) = (Boxed(Read(data).Transformed(shear)), Boxed(Read(data).Cubics(1e-9d).Transformed(shear)));
        Expect.Close(curveLow, low, 1e-7d);
        Expect.Close(curveHigh, high, 1e-7d);
    }

    // --- [CONVERSION]

    [Fact]
    public void AnArcBecomesTheCubicBrowsersGive() {
        VectorSegment.Cubic cubic = Assert.IsType<VectorSegment.Cubic>(Assert.Single(Assert.Single(Read("M 6 10 A 10 10 10 0 0 15 10").Cubics(1e-3d).Subpaths).Segments));
        Expect.Close(new Complex(8.8305d, 11.4263d), cubic.StartControl, 5e-4d);
        Expect.Close(new Complex(12.1695d, 11.4263d), cubic.EndControl, 5e-4d);
        Assert.Equal(new Complex(15d, 10d), cubic.End);
    }

    [Theory]
    [InlineData(1d)]
    [InlineData(0.01d)]
    [InlineData(1e-6d)]
    public void CubicsLeaveALargeCircleByNoMoreThanTheTolerance(double tolerance) {
        VectorSubpath circle = Assert.Single(Read("M1000 0A1000 1000 0 0 1 -1000 0A1000 1000 0 0 1 1000 0Z").Cubics(tolerance).Subpaths);
        Assert.All(circle.Spans.Bind(static span => span.Segment is VectorSegment.Cubic cubic
                ? toSeq(Enumerable.Range(0, 17)).Map(step => (Share: step / 16d, Left: 1d - step / 16d)).Map(at => at.Left * at.Left * at.Left * span.Start
                    + 3d * at.Left * at.Share * (at.Left * cubic.StartControl + at.Share * cubic.EndControl) + at.Share * at.Share * at.Share * cubic.End)
                : throw new InvalidOperationException()),
            point => Expect.Close(1000d, Complex.Abs(point), tolerance));
    }

    // --- [MEASURES]

    [Theory]
    [InlineData("M0 0C0 4 4 4 4 0", 0d, 0d, 4d, 3d)]
    [InlineData("M0 0C6 0 -2 3 4 3", 0d, 0d, 4d, 3d)]
    [InlineData("M0 0C1 0 3 0 4 0", 0d, 0d, 4d, 0d)]
    [InlineData("M0 0Q2 4 4 0", 0d, 0d, 4d, 2d)]
    [InlineData("M0 0Q0 2 0 4", 0d, 0d, 0d, 4d)]
    [InlineData("M0 0A1 1 0 0 1 4 0", 0d, -2d, 4d, 0d)]
    [InlineData("M9 9M1 1L2 3", 1d, 1d, 2d, 3d)]
    [InlineData("M5 6z", 5d, 6d, 5d, 6d)]
    public void BoundsHoldWhatIsDrawnAlone(string data, double left, double top, double right, double bottom) {
        (Complex low, Complex high) = Boxed(Read(data));
        Expect.Close(new Complex(left, top), low, 1e-12d);
        Expect.Close(new Complex(right, bottom), high, 1e-12d);
    }

    [Theory]
    [InlineData("M0 0H3V4Z", 12d)]
    [InlineData("M0 0Q1 0 2 2", 2.9578857150891948d)]
    [InlineData("M10 0A10 10 0 0 1 -10 0A10 10 0 0 1 10 0Z", 62.831853071795865d)]
    [InlineData("M0 0L1 1M5 5L6 6", 2.8284271247461903d)]
    public void LengthFollowsEachSubpathAndItsClosingLine(string data, double length) => Expect.Close(length, Read(data).Length, 1e-9d);

    [Fact]
    public void ACurveThroughAPathRunsItsWholeLengthAndReturns() {
        VectorPath path = Read("M1 2H3A2 1 30 0 0 6 3a4 4 0 1 1 1 1Q8 8 2 6C2 5 1 5 1 4Z");
        ParametricCurve.Joined curve = Assert.Single(path.Subpaths).Curve().ThrowIfFail();
        Expect.Close(path.Length, curve.Length(), 1e-7d);
        Assert.All(Seq(curve.Domain.Start, curve.Domain.End), end => Expect.Close(new Complex(1d, 2d), new Complex(curve.At(end).X, curve.At(end).Y), 1e-12d));
    }

    private static (Complex Low, Complex High) Boxed(VectorPath path) => path.Bounds.Map(static box => (box.Min.Planar, box.Max.Planar)).ToFin().ThrowIfFail();
}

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
