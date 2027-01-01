using System.Numerics;
using Rasm.Geometry.Curves;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests.Curves;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class VectorPathTests {

    // --- [READING]

    [Theory]
    [InlineData("M 1.2.3.4.5", "M1.2 .3L.4 .5")]
    [InlineData("M 10-20+30-40", "M10 -20L30 -40")]
    [InlineData("M 1e2-1E2", "M100 -100")]
    [InlineData("M\t100\n100\fL\r200 , 200", "M100 100L200 200")]
    [InlineData("M200,120 h-25 a25,25 0 1125,25 z", "M200 120L175 120A25 25 0 1 1 200 145Z")]
    [InlineData("M120 20 v20 20", "M120 20L120 40 120 60")]
    [InlineData("m 0 0 l 3 -4 z l 1 1", "M0 0L3 -4ZM0 0L1 1")]
    [InlineData("M10 20c0 10 10 10 10 0s10-10 10 0", "M10 20C10 30 20 30 20 20C20 10 30 10 30 20")]
    [InlineData("M10 20q5 5 10 0t10 0L40 20T50 20", "M10 20Q15 25 20 20Q25 15 30 20L40 20Q40 20 50 20")]
    [InlineData("M5 5A0 3 0 0 1 9 9a2 2 0 0 1 0 0", "M5 5L9 9")]
    public void ShortenedDataReadsAsItsPlainForm(string shortened, string plain) => Assert.Equal(Read(plain), Read(shortened));

    private static VectorPath Read(string data) => VectorPath.From(data).ThrowIfFail();

    [Fact]
    public void RelativeMovesAndTheirImplicitLinesAccumulateSubnormalCoordinates() {
        VectorPath path = Read("M5e-324 -5e-324m5e-324 -5e-324 5e-324 5e-324");

        Assert.Equal(new Complex(2 * double.Epsilon, -2 * double.Epsilon), path.Subpaths[1].Start);
        Assert.Equal(new Complex(3 * double.Epsilon, -double.Epsilon), Assert.Single(path.Subpaths[1].Segments).End);
    }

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
}
