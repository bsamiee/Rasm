using System.Numerics;
using CsCheck;
using Rasm.Geometry.Curves;
using Rasm.Masonry.Arches;
using Rasm.Testing;
using Xunit;

namespace Rasm.Masonry.Tests.Arches;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ArchProfileTests {
    public static TheoryData<string> Types => [.. ArchType.Items.Select(static type => type.Key)];

    [Theory]
    [MemberData(nameof(Types))]
    public void EveryTypeStaysConstructibleAndFiniteAtBothLimitsOfItsRise(string type) {
        ArchType kind = ArchType.Get(type);
        Seq<double> rises = kind.Rises.Match(
            Some: static range => Seq(range.Low.Rise, double.IsPositiveInfinity(range.High.Rise) ? 20d : range.High.Rise),
            None: () => Seq(kind.Start));
        Assert.All(rises, rise => {
            ArchShape shape = ArchShape.First(kind).Taking(kind, rise);
            ArchProfile profile = shape.Profile;
            Assert.True(double.IsFinite(profile.Line.Length) && profile.Line.Length > 0d);
            Assert.Equal(0d, Complex.Abs(profile.Line.At(0d) + 0.5), 1e-8);
            Assert.Equal(0d, Complex.Abs(profile.Line.At(2d) - 0.5), 1e-8);
            if (kind.Rises.IsSome && !profile.Foiled)
                Assert.Equal(rise, profile.Line.At(1d).Imaginary, 1e-7);

            Seq<Complex> points = profile.Line.Sampled();
            Assert.NotEmpty(points);
            Assert.All(points, static point => Assert.True(Complex.IsFinite(point)));
        });
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(1e-9)]
    [InlineData(1e-7)]
    [InlineData(1e-6)]
    [InlineData(1e-4)]
    public void CamberedJackStaysValidAcrossVanishingCambers(double camber) {
        ArchProfile profile = ArchShape.Of(ArchType.CamberedJack, camber).ThrowIfFail().Profile;
        Assert.Equal(0d, Complex.Abs(profile.Line.At(0d) + 0.5), 1e-9);
        Assert.Equal(0d, Complex.Abs(profile.Line.At(2d) - 0.5), 1e-9);
        Assert.Equal(camber, profile.Line.At(1d).Imaginary, 1e-14);
    }

    [Theory]
    [InlineData(0.5 - 1e-12)]
    [InlineData(0.5 - 1e-6)]
    [InlineData(0.5)]
    public void FiveCenteredPseudoEllipseRemainsFiniteNearTheHalfCircle(double rise) {
        ArchProfile profile = ArchShape.Of(ArchType.PseudoElliptical, rise).ThrowIfFail().Profile;
        Assert.Equal(rise, profile.Line.At(1d).Imaginary, 1e-9);
        Assert.Equal(0d, Complex.Abs(profile.Line.At(0d) + 0.5), 1e-9);
    }

    [Fact]
    public void AShapeItsTypeCannotTakeIsRefusedByTheReasonOfThatLimit() {
        Expect.FailedReason(ArchShape.Of(ArchType.Segmental, 0.51), MasonryReason.HalfCirclePassed);
        Expect.FailedReason(ArchShape.Of(ArchType.Equilateral, 0.5), MasonryReason.RiseFixed);
        Expect.FailedReason(ArchShape.Of(ArchType.Catenary, double.NaN), MasonryReason.RiseMissing);
        Expect.FailedReason(ArchShape.Of(ArchType.Semicircular, 0.5, ArchCrown.Pointed), MasonryReason.CrownFixed);
        Expect.FailedReason(ArchShape.Of(ArchType.Semicircular, 0.5, lobes: 3), MasonryReason.LobesFixed);
        Expect.FailedReason(ArchShape.Of(ArchType.Multifoil, 0.5, lobes: 1), MasonryReason.LobesFew);
    }

    [Fact]
    public void ParabolicHalfLengthAndArcStationsMatchTheClosedFormIntegral()
        => Gen.Int[5, 500].Sample(static percent => {
            double rise = percent / 100d;
            double slope = 4d * rise;
            double exact = (slope * double.Hypot(1d, slope) + double.Asinh(slope)) / (16d * rise);
            ArchProfile profile = new(new ProfileLine.Parabola(rise));
            Assert.Equal(exact, profile.Line.Length, 1e-12);
            Assert.Equal(0d, Complex.Abs(profile.Line.At(0d) + 0.5), 1e-12);
            Assert.Equal(0d, Complex.Abs(profile.Line.At(1d) - new Complex(0d, rise)), 1e-12);
            Complex quarter = profile.Line.At(0.5);
            Assert.Equal(rise * (1d - 4d * quarter.Real * quarter.Real), quarter.Imaginary, 1e-12);
        }, iter: 32);

    [Fact]
    public void AnEllipseAtHalfSpanMatchesAnExactQuarterCircle() {
        ArchProfile profile = new(new ProfileLine.Ellipse(0.5));
        Assert.Equal(double.Pi / 4d, profile.Line.Length, 1e-12);
        Assert.Equal(0d, Complex.Abs(profile.Line.At(0.5) - new Complex(-double.Sqrt(0.5) / 2d, double.Sqrt(0.5) / 2d)), 1e-12);
    }

    [Fact]
    public void RoundedFoilsTouchOneEnclosingCircleAndEvenCountsPutACuspAtTheCrown()
        => Gen.Int[2, 99].Sample(static count => {
            ArchProfile profile = ArchShape.First(ArchType.Multifoil).Lobed(count).Profile;
            Seq<CircularArc> lobes = profile.Line.Arcs;
            Assert.Equal((count + 1) / 2, lobes.Count);
            Assert.All(lobes, static lobe => Assert.Equal(0.5, Complex.Abs(lobe.Center) + lobe.Circle.Radius, 1e-9));
            Assert.Equal(int.IsEvenInteger(count), profile.Rise < 0.5 - 1e-9);
            Assert.Equal(int.IsEvenInteger(count), double.Abs(profile.Line.Outward(1d).Real) > 1e-9);
            Assert.Equal(0.5, profile.Bedding.At(1d).Imaginary, 1e-9);
            Assert.All(lobes.Zip(lobes.Skip(1)), static pair => {
                Assert.Equal(0d, Complex.Abs(pair.First.End - pair.Second.Start), 1e-9);
                Assert.True(Complex.Abs(pair.First.Tangent(1d) - pair.Second.Tangent(0d)) > 1e-6);
            });
        }, iter: 128);

    [Theory]
    [InlineData(nameof(ArchType.ThreeCenteredOgee), 2)]
    [InlineData(nameof(ArchType.FourCenteredOgee), 3)]
    public void AnOgeeReversesCurvatureTangentiallyOnTheLineFromFootToCrown(string type, int shares)
        => Gen.Int[51, 120].Sample(percent => {
            double rise = percent / 100d;
            Seq<CircularArc> arcs = ArchShape.First(ArchType.Get(type)).Risen(rise).Profile.Line.Arcs;
            CircularArc haunch = arcs[0];
            CircularArc hollow = arcs[1];
            Assert.Equal(1d / shares, haunch.Circle.Radius, 1e-9);
            Assert.Equal((haunch.End.Real + 0.5) * 2d * rise, haunch.End.Imaginary, 1e-9);
            Assert.Equal(0d, Complex.Abs(haunch.Tangent(1d) - hollow.Tangent(0d)), 1e-9);
            Assert.True(haunch.Sweep * hollow.Sweep < 0d);
            Assert.Equal(rise, hollow.Center.Imaginary, 1e-9);
        }, iter: 32);

    [Theory]
    [InlineData(nameof(ArchType.BasketHandle), 2)]
    [InlineData(nameof(ArchType.Depressed), 2)]
    [InlineData(nameof(ArchType.PseudoElliptical), 3)]
    [InlineData(nameof(ArchType.PanjOHaft), 2)]
    [InlineData(nameof(ArchType.Kofteh), 3)]
    [InlineData(nameof(ArchType.HashtOPanj), 2)]
    [InlineData(nameof(ArchType.KashaniThird), 2)]
    [InlineData(nameof(ArchType.Shabdari), 2)]
    [InlineData(nameof(ArchType.Sasanian), 2)]
    [InlineData(nameof(ArchType.Tudor), 2)]
    public void ChangingCompassCentersLeavesNoCornerBetweenTheSpringingAndTheCrown(string type, int centers) {
        Seq<CircularArc> half = ArchShape.First(ArchType.Get(type)).Profile.Line.Arcs;
        Assert.Equal(centers, half.Count);
        Assert.Equal(0d, half[0].Tangent(0d).Real, 1e-9);
        Assert.All(half.Zip(half.Skip(1)), static pair => {
            Assert.Equal(0d, Complex.Abs(pair.First.End - pair.Second.Start), 1e-9);
            Assert.Equal(0d, Complex.Abs(pair.First.Tangent(1d) - pair.Second.Tangent(0d)), 1e-9);
            Assert.NotEqual(pair.First.Center, pair.Second.Center);
        });
    }

    [Theory]
    [InlineData(0.25)]
    [InlineData(0.25000000000000006)]
    [InlineData(0.250000001)]
    [InlineData(0.4)]
    public void TheTudorCrownStaysOnItsRiseAsTheCrownArcsApproachTheirCommonTangent(double rise) {
        ProfileLine line = ArchShape.First(ArchType.Tudor).Risen(rise).Profile.Line;
        double joint = Assert.Single(line.Stations);
        Assert.Equal(0d, Complex.Abs(line.At(joint) - line.Arcs[0].End), 1e-10);
        Assert.Equal(0d, Complex.Abs(line.At(1d) - new Complex(0d, rise)), 1e-10);
        Assert.Equal(rise > 0.25, line.Bed(1d).Arc.IsSome);
        Assert.Equal(0d, Complex.Abs(line.Outward(joint + 1e-8) - line.Outward(joint)), 1e-6);
        Assert.All(line.Sampled(), at => Assert.InRange(at.Imaginary, -1e-10, rise + 1e-10));
    }
}
