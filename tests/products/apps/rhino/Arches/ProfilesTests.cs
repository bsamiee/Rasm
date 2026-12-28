using System.Numerics;
using Arches.Placement;
using Arches.Viewport;
using Arches.Viewport.Controls;
using CsCheck;
using Rasm.Masonry.Arches;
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
        { nameof(ArchType.PanjOHaft), double.Sqrt(4.25 - 2d * double.Sqrt(2d)) - double.Sqrt(0.5) },
        { nameof(ArchType.PanjOHaftOnTenths), double.Sqrt(0.82 + 0.42 * double.Sqrt(2d)) - 0.7 },
        { nameof(ArchType.ShakhBozi), double.Sqrt(91d) / 6d - 2d / double.Sqrt(3d) },
        { nameof(ArchType.SeBakhshi), double.Sqrt(2d) - 1d },
        { nameof(ArchType.HashtOPanj), (double.Sqrt(1891d) - 32d) / 30d },
        { nameof(ArchType.PaToPa), (double.Sqrt(2d + 2d * double.Sqrt(2d)) - 1d) / 2d },
        { nameof(ArchType.Shabdari), (double.Sqrt(7d) - 1d) / (2d * double.Sqrt(2d)) },
        { nameof(ArchType.Chamaneh), 2d / 3d },
        { nameof(ArchType.Kalil), (double.Sqrt(10d) - 2d) / 4d },
        { nameof(ArchType.Sasanian), 0.75 },
        { nameof(ArchType.SegmentalPointed), (double.Sqrt(7d) - 2d) / 2d },
        { nameof(ArchType.Triangular), 0.5 },
        { nameof(ArchType.Shouldered), 1d / 3d },
        { nameof(ArchType.Inflexed), 1d / 3d },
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
}
