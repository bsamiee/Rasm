using System.Numerics;
using CsCheck;
using Rasm.Geometry.Curves;
using Rasm.Testing;
using Xunit;

namespace Rasm.Masonry.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ArchProfileTests {

    // --- [RISES]

    public static TheoryData<string, double> Proportions
        => new() {
            { nameof(ArchType.Semicircular), 0.5 },
            { nameof(ArchType.Segmental), double.Sqrt(3d) / 6d },
            { nameof(ArchType.Horseshoe), double.Sqrt(0.5) },
            { nameof(ArchType.PointedHorseshoe), (double.Sqrt(2d) + double.Sqrt(17d)) / 6d },
            { nameof(ArchType.LobedHorseshoe), double.Sqrt(0.5) },
            { nameof(ArchType.Equilateral), double.SinPi(1d / 3d) },
            { nameof(ArchType.Lancet), 1d },
            { nameof(ArchType.Drop), double.Sqrt(55d) / 10d },
            { nameof(ArchType.ThreeCenteredOgee), double.SinPi(1d / 3d) },
            { nameof(ArchType.FourCenteredOgee), double.SinPi(1d / 3d) },
            { nameof(ArchType.ReverseOgee), 1d / 3d },
            { nameof(ArchType.Tented), double.SinPi(1d / 3d) },
            { nameof(ArchType.BasketHandle), (3d - double.Sqrt(3d)) / 4d },
            { nameof(ArchType.Depressed), 1d / 3d },
            { nameof(ArchType.PseudoElliptical), 1d / 3d },
            { nameof(ArchType.Tudor), double.CosPi(1d / 8d) - 0.5 },
            { nameof(ArchType.PanjOHaft), double.Sqrt(4.25 - 2d * double.Sqrt(2d)) - double.Sqrt(0.5) },
            { nameof(ArchType.Keel), (1d + double.Sqrt(3d)) / 4d },
            { nameof(ArchType.Trefoil), 0.5 },
            { nameof(ArchType.Quatrefoil), 0.5 / (1d + 2d * double.SinPi(1d / 12d)) },
            { nameof(ArchType.Cinquefoil), 0.5 },
            { nameof(ArchType.Multifoil), 0.5 },
            { nameof(ArchType.Catenary), 0.5 },
            { nameof(ArchType.Parabolic), 0.5 },
            { nameof(ArchType.Elliptical), 1d / 3d },
            { nameof(ArchType.Flat), 0d },
            { nameof(ArchType.CamberedJack), 1d / 96d },
        };

    [Theory]
    [MemberData(nameof(Proportions))]
    public void BothHalvesMeetAtTheTraditionalRise(string type, double proportion)
        => Expect.Close(new Complex(0d, proportion), ArchShape.First(ArchType.Get(type)).Profile.Line.At(1d), 1e-9);

    public static TheoryData<string> Types => [.. ArchType.Items.Select(static type => type.Key)];

    [Theory]
    [MemberData(nameof(Types))]
    public void EveryTypeStaysConstructibleAndFiniteAtBothLimitsOfItsRise(string type) {
        ArchType kind = ArchType.Get(type);
        Seq<double> rises = kind.Rises.Match(
            Some: static range => Seq(range.Low, double.Min(range.High, 20d)),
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

    public static TheoryData<string, double, double, MasonryReason> Limits
        => new() {
            { nameof(ArchType.Semicircular), 0.5, 0.4, MasonryReason.HalfCircleMissed },
            { nameof(ArchType.Segmental), 0.5, 0.5001, MasonryReason.HalfCirclePassed },
            { nameof(ArchType.Segmental), -0.5, -0.5001, MasonryReason.HalfCirclePassed },
            { nameof(ArchType.Segmental), 0.02, 0d, MasonryReason.Sunk },
            { nameof(ArchType.Segmental), -0.02, -0.0199, MasonryReason.Sunk },
            { nameof(ArchType.Horseshoe), 0.5, 0.4999, MasonryReason.HalfCircleMissed },
            { nameof(ArchType.PointedHorseshoe), double.Sqrt(5d / 12d), 0.645, MasonryReason.NothingReturns },
            { nameof(ArchType.LobedHorseshoe), 0.5, 0.4999, MasonryReason.LobeUnfooted },
            { nameof(ArchType.Drop), 0.5, 0.4999, MasonryReason.HalfCircleMissed },
            { nameof(ArchType.ThreeCenteredOgee), 0.5, 0.4999, MasonryReason.HaunchSinks },
            { nameof(ArchType.ThreeCenteredOgee), 0.5 / double.TanPi(1d / 8d), 1.2072, MasonryReason.HaunchStraightens },
            { nameof(ArchType.FourCenteredOgee), 0.5, 0.4999, MasonryReason.HaunchSinks },
            { nameof(ArchType.FourCenteredOgee), 0.5 / double.TanPi(1d / 8d), 1.2072, MasonryReason.HaunchStraightens },
            { nameof(ArchType.ReverseOgee), 0.04, 0.0399, MasonryReason.Sunk },
            { nameof(ArchType.ReverseOgee), 0.5, 0.5001, MasonryReason.HaunchFolds },
            { nameof(ArchType.Depressed), 0.04, 0.0399, MasonryReason.Sunk },
            { nameof(ArchType.Depressed), 0.5, 0.5001, MasonryReason.HalfEllipse },
            { nameof(ArchType.PseudoElliptical), 0.14, 0.1399, MasonryReason.CentersMiss },
            { nameof(ArchType.PseudoElliptical), 0.5, 0.5001, MasonryReason.HalfEllipse },
            { nameof(ArchType.Tudor), 0.25, 0.2499, MasonryReason.CrownLevel },
            { nameof(ArchType.Catenary), 0.05, 0.0499, MasonryReason.Sunk },
            { nameof(ArchType.Parabolic), 0.05, 0.0499, MasonryReason.Sunk },
            { nameof(ArchType.Elliptical), 0.05, 0.0499, MasonryReason.Sunk },
            { nameof(ArchType.CamberedJack), 1d / 12d, 0.0834, MasonryReason.CamberPassed },
        };

    [Theory]
    [MemberData(nameof(Limits), DisableDiscoveryEnumeration = true)]
    public void TheCrownStopsAtTheLastConstructibleRiseAndOnePastItIsRefusedByItsReason(string type, double limit, double past, MasonryReason reason) {
        ArchType kind = ArchType.Get(type);
        Expect.FailedReason(ArchShape.Of(kind, past), reason);
        Expect.Close(new Complex(0d, double.Abs(limit)), ArchShape.Of(kind, limit).ThrowIfFail().Profile.Line.At(1d), 1e-9);
    }

    [Fact]
    public void TooFewLobesAreNamedBeforeTheRiseThatFollowsFromThem()
        => Expect.FailedReason(ArchShape.Of(ArchType.Multifoil, 0.5, lobes: 1), MasonryReason.LobesFew);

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

    // --- [CURVES]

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
    public void AnEllipseMeasuresItsCompleteEllipticIntegralAndAQuarterCircleAtHalfTheSpan() {
        Assert.Equal(1.2110560275684595, new ProfileLine.Ellipse(1d).Length, 1e-9);
        ArchProfile profile = new(new ProfileLine.Ellipse(0.5));
        Assert.Equal(double.Pi / 4d, profile.Line.Length, 1e-12);
        Assert.Equal(0d, Complex.Abs(profile.Line.At(0.5) - new Complex(-double.Sqrt(0.5) / 2d, double.Sqrt(0.5) / 2d)), 1e-12);
    }

    // --- [ARCS]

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
        Assert.Equal(rise - 0.25 > 1e-12, line.Bed(1d).Arc.IsSome);
        Assert.Equal(0d, Complex.Abs(line.Outward(joint + 1e-8) - line.Outward(joint)), 1e-6);
        Assert.All(line.Sampled(), at => Assert.InRange(at.Imaginary, -1e-10, rise + 1e-10));
    }
}
