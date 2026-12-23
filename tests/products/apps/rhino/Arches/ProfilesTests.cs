using System.Numerics;
using Arches.Modeling;
using Arches.Modeling.Masonry;
using Arches.Modeling.Placement;
using Arches.Modeling.Profiles;
using Arches.Viewport;
using Arches.Viewport.Controls;
using CsCheck;
using Rasm.Geometry.Curves;
using Xunit;

namespace Arches.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ProfilesTests {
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
        { nameof(ArchType.Persian), double.Sqrt(4.25 - 2d * double.Sqrt(2d)) - double.Sqrt(0.5) },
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
    public Task BothHalvesMeetAtTheTraditionalRiseEvenWhenTurnedOverOnASlope(string type, double proportion)
        => ModelGrid.Point.Select(Gen.Int[2, 20], Gen.Int[1, 499]).SampleAsync(async (middle, size, station) => {
            Vector3d half = new(0d, 4d * size, 3d * size);
            Vector3d up = new(0d, -0.6, 0.8);
            ArchShape shape = ArchShape.First(ArchType.Get(type));
            ArchShape turned = shape.Risen(-shape.Rise);
            Assert.Equal(ArchType.Get(type), turned.Type);
            Arch arch = new(turned, ArchSpan.Validated(middle - half, middle + half, Vector3d.XAxis).ThrowIfFail());
            using GeometryBase geometry = await RhinoHost.RunAsync(ArchObjects.Definition.Build(ModelGrid.Model, arch));
            Curve line = Assert.IsType<Curve>(geometry, exactMatch: false);
            Assert.True(line.IsValidWithLog(out string log), log);
            RhinoHost.PointsClose(middle - half, line.PointAtStart, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(middle + half, line.PointAtEnd, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(middle - up * (10d * size * proportion), line.PointAtNormalizedLength(0.5), ModelGrid.Model.Absolute);
            Point3d left = line.PointAtNormalizedLength(station / 1000d);
            Point3d right = line.PointAtNormalizedLength(1d - station / 1000d);
            Assert.Equal(middle.X, left.X, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(Transform.Mirror(middle, half / half.Length) * left, right, ModelGrid.Model.Absolute);
        }, iter: 6);

    [Theory]
    [MemberData(nameof(Proportions))]
    public void EveryTypeStaysConstructibleAndFiniteAtBothLimitsOfItsRise(string type, double proportion) {
        ArchType kind = ArchType.Get(type);
        Seq<double> rises = kind.Rises.Match(
            Some: scale => double.IsPositiveInfinity(scale.High.At)
                ? Seq(scale.Low.At, 20d)
                : Seq(scale.Low.At, scale.High.At),
            None: () => Seq(proportion));
        Assert.All(rises, rise => {
            ArchShape shape = new(kind, kind.Crowns[0], kind.Lobes.IfNone(1), rise);
            ArchProfile profile = shape.Profile;
            Assert.True(double.IsFinite(profile.Line.Length) && profile.Line.Length > 0d);
            Assert.Equal(0d, Complex.Abs(profile.Line.At(0d) + 0.5), 1e-8);
            Assert.Equal(0d, Complex.Abs(profile.Line.At(2d) - 0.5), 1e-8);
            if (!profile.Foiled)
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
        ArchProfile profile = new ArchShape(ArchType.CamberedJack, ArchCrown.Rounded, 1, camber).Profile;
        Assert.Equal(0d, Complex.Abs(profile.Line.At(0d) + 0.5), 1e-9);
        Assert.Equal(0d, Complex.Abs(profile.Line.At(2d) - 0.5), 1e-9);
        Assert.Equal(camber, profile.Line.At(1d).Imaginary, 1e-14);
    }

    [Theory]
    [InlineData(0.5 - 1e-12)]
    [InlineData(0.5 - 1e-6)]
    [InlineData(0.5)]
    public void FiveCenteredPseudoEllipseRemainsFiniteNearTheHalfCircle(double rise) {
        ArchProfile profile = new ArchShape(ArchType.PseudoElliptical, ArchCrown.Rounded, 1, rise).Profile;
        Assert.Equal(rise, profile.Line.At(1d).Imaginary, 1e-9);
        Assert.Equal(0d, Complex.Abs(profile.Line.At(0d) + 0.5), 1e-9);
    }

    [Fact]
    public void ParabolicHalfLengthAndArcStationsMatchTheClosedFormIntegral()
        => Gen.Int[5, 500].Sample(static percent => {
            double rise = percent / 100d;
            double slope = 4d * rise;
            double exact = (slope * double.Hypot(1d, slope) + double.Asinh(slope)) / (16d * rise);
            ArchProfile profile = Strokes.Parabola(rise);
            Assert.Equal(exact, profile.Line.Length, 1e-12);
            Assert.Equal(0d, Complex.Abs(profile.Line.At(0d) + 0.5), 1e-12);
            Assert.Equal(0d, Complex.Abs(profile.Line.At(1d) - new Complex(0d, rise)), 1e-12);
            Complex quarter = profile.Line.At(0.5);
            Assert.Equal(rise * (1d - 4d * quarter.Real * quarter.Real), quarter.Imaginary, 1e-12);
        }, iter: 32);

    [Fact]
    public void AnEllipseAtHalfSpanMatchesAnExactQuarterCircle() {
        ArchProfile profile = Strokes.Ellipse(0.5);
        Assert.Equal(double.Pi / 4d, profile.Line.Length, 1e-12);
        Assert.Equal(0d, Complex.Abs(profile.Line.At(0.5) - new Complex(-double.Sqrt(0.5) / 2d, double.Sqrt(0.5) / 2d)), 1e-12);
    }

    public static TheoryData<string, Func<double, double, (double Height, double Fall)>> Curves
        => new() {
        { nameof(ArchType.Catenary), static (x, _) => (double.Cosh(1d) - double.Cosh(x), double.Sinh(x)) },
        { nameof(ArchType.Parabolic), static (x, drop) => (drop * (1d - x * x), 2d * drop * x) },
        { nameof(ArchType.Elliptical), static (x, drop) => (drop * double.Sqrt(1d - x * x), drop * x / double.Sqrt(1d - x * x)) },
    };

    [Theory]
    [MemberData(nameof(Curves), DisableDiscoveryEnumeration = true)]
    public Task AtEqualSagTheCurveAndItsBedsFollowTheAnalyticProfile(string type, Func<double, double, (double Height, double Fall)> ordinate)
        => Gen.Int[3, 30].Select(Gen.Int[1, 19]).SampleAsync(async (radius, station) => {
            double x = station / 20d;
            double drop = double.Cosh(1d) - 1d;
            (double height, double falling) = ordinate(x, drop);
            ArchShape shape = ArchShape.First(ArchType.Get(type)).Risen(drop / 2d);
            Arch arch = new(shape, ArchSpan.Validated(new(-radius, 0d, 0d), new(radius, 0d, 0d), Vector3d.ZAxis).ThrowIfFail());
            using GeometryBase geometry = await RhinoHost.RunAsync(ArchObjects.Definition.Build(ModelGrid.Model, arch));
            Curve line = Assert.IsType<Curve>(geometry, exactMatch: false);
            Point3d on = new(radius * x, radius * height, 0d);
            Assert.True(line.ClosestPoint(on, out double parameter));
            RhinoHost.PointsClose(on, line.PointAt(parameter), ModelGrid.Model.Absolute);
            RingSection section = new(shape, new ArchRing(0.05, 0.1));
            double along = 2d * line.GetLength(new Interval(line.Domain.T0, parameter)) / line.GetLength();
            Complex bed = section.Outer(along) - section.Inner(along);
            Assert.Equal(0d, bed.Real - falling * bed.Imaginary, 1e-4);
        }, iter: 8);

    [Fact]
    public async Task AnEvenLobedHorseshoeKeepsTheCrownGripOnTheCuspInsteadOfItsEnclosingCircle() {
        ArchState state = new(new Arch(ArchShape.First(ArchType.LobedHorseshoe), Springings.Span), [], 1d);
        Arch even = ArchParameters.Lobes.Written(state, 6).ThrowIfFail().Arch;
        using GeometryBase geometry = await RhinoHost.RunAsync(ArchObjects.Definition.Build(ModelGrid.Model, even));
        Curve line = Assert.IsType<Curve>(geometry, exactMatch: false);
        Point3d cusp = line.PointAtNormalizedLength(0.5);
        Assert.True(cusp.Y < line.GetBoundingBox(accurate: true).Max.Y - ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(cusp, even.Top, ModelGrid.Model.Absolute);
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
    [InlineData(nameof(ArchType.Persian), 2)]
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
