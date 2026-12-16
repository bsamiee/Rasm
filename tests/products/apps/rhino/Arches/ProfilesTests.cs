using System.Numerics;
using Arches.Profiles;
using CsCheck;
using Rasm.Geometry;
using Xunit;

namespace Arches.Tests;

public sealed class ProfilesTests {
    public static TheoryData<string, double> Proportions => new() {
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
        => Gen.Select(ModelGrid.Point, Gen.Int[2, 20], ModelGrid.Fraction).SampleAsync(async (middle, size, fraction) => {
            Vector3d half = new(0d, 4d * size, 3d * size);
            Vector3d up = new(0d, -0.6, 0.8);
            ArchShape shape = ArchShape.First(ArchType.Get(type));
            Arch arch = new(shape.Risen(-shape.Rise), ArchSpan.Validated(middle - half, middle + half, Vector3d.XAxis).ThrowIfFail());
            using GeometryBase geometry = await RhinoHost.RunAsync(Arch.Definition.Build(ModelGrid.Model, arch));
            Curve line = Assert.IsType<Curve>(geometry, exactMatch: false);
            Assert.True(line.IsValidWithLog(out string log), log);
            Assert.InRange(line.PointAtStart.DistanceTo(middle - half), 0d, ModelGrid.Model.Absolute);
            Assert.InRange(line.PointAtEnd.DistanceTo(middle + half), 0d, ModelGrid.Model.Absolute);
            Assert.InRange(line.PointAtNormalizedLength(0.5).DistanceTo(middle - up * (10d * size * proportion)), 0d, ModelGrid.Model.Absolute);
            Point3d left = line.PointAtNormalizedLength(fraction / 2d);
            Point3d right = line.PointAtNormalizedLength(1d - fraction / 2d);
            Assert.Equal(middle.X, left.X, ModelGrid.Model.Absolute);
            Assert.InRange(right.DistanceTo(Transform.Mirror(middle, half / half.Length) * left), 0d, ModelGrid.Model.Absolute);
        }, iter: 6);

    [Fact]
    public Task AUniformChainAParabolicCableAndAnEllipseFollowDifferentLawsBetweenCrownAndFoot()
        => Gen.Select(Gen.Int[3, 30], Gen.Int[1, 19]).SampleAsync(static async (radius, station) => {
            ArchSpan span = ArchSpan.Validated(new(-radius, 0d, 0d), new(radius, 0d, 0d), Vector3d.ZAxis).ThrowIfFail();
            double x = station / 20d;
            double drop = double.Cosh(1d) - 1d;
            await Assert.AllAsync(Seq<(ArchType Type, double Height)>(
                (ArchType.Catenary, double.Cosh(1d) - double.Cosh(x)),
                (ArchType.Parabolic, drop * (1d - x * x)),
                (ArchType.Elliptical, drop * double.Sqrt(1d - x * x))),
                async row => {
                    Arch arch = new(ArchShape.First(row.Type).Risen(drop / 2d), span);
                    using GeometryBase geometry = await RhinoHost.RunAsync(Arch.Definition.Build(ModelGrid.Model, arch));
                    Curve line = Assert.IsType<Curve>(geometry, exactMatch: false);
                    Point3d on = new(radius * x, radius * row.Height, 0d);
                    Assert.True(line.ClosestPoint(on, out double parameter));
                    Assert.InRange(line.PointAt(parameter).DistanceTo(on), 0d, ModelGrid.Model.Absolute);
                });
        }, iter: 12);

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
        }, iter: 128);

    [Fact]
    public void TheTwoOgeesReverseCurvatureTangentiallyOnTheLineFromFootToCrown()
        => Gen.Int[51, 120].Sample(static percent => {
            double rise = percent / 100d;
            Assert.All(Seq((Type: ArchType.ThreeCenteredOgee, Radius: 0.5), (Type: ArchType.FourCenteredOgee, Radius: 1d / 3d)), row => {
                Seq<CircularArc> arcs = ArchShape.First(row.Type).Risen(rise).Profile.Line.Arcs;
                CircularArc haunch = arcs[0];
                CircularArc hollow = arcs[1];
                Assert.Equal(row.Radius, haunch.Circle.Radius, 1e-9);
                Assert.Equal((haunch.End.Real + 0.5) * 2d * rise, haunch.End.Imaginary, 1e-9);
                Assert.Equal(haunch.Circle.Radius + hollow.Circle.Radius, Complex.Abs(hollow.Center - haunch.Center), 1e-9);
                Assert.Equal(rise, hollow.Center.Imaginary, 1e-9);
            });
        }, iter: 64);
}
