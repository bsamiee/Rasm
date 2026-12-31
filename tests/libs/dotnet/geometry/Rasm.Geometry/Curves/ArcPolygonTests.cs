using System.Numerics;
using Rasm.Geometry.Curves;
using Xunit;

namespace Rasm.Geometry.Tests.Curves;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ArcPolygonTests {
    private const double Tolerance = 1e-6d;

    [Fact]
    public void AnOpeningWhollyInsideBecomesAHoleWhoseSidesTheCutMade() {
        ArcPolygon wall = ArcPolygon.Rectangle(0d, 0d, 4d, 3d);
        ArcPolygon window = Disc(new(2d, 1.5d), 1d);

        ArcPolygon left = Assert.Single(wall.Difference(window, Tolerance));

        Assert.All(Assert.Single(left.Holes), static corner => Assert.Equal((-1d, true), (corner.Bulge, corner.IsCut)));
        Assert.DoesNotContain(left.Shell, static corner => corner.IsCut);
        Assert.Equal(12d - double.Pi, left.Area, 1e-12);
        Assert.False(left.Contains(new(2d, 1.5d)));
        Assert.Equal(double.Pi, Assert.Single(wall.Intersection(window, Tolerance)).Area, 1e-12);
        Assert.Empty(window.Difference(wall, Tolerance));
    }

    private static ArcPolygon Disc(Complex center, double radius) => new([new(center - radius, 1d), new(center + radius, 1d)]);

    [Theory]
    [InlineData(-4e-7d)]
    [InlineData(0d)]
    [InlineData(4e-7d)]
    public void ACutThatMissesACornerByLessThanTheToleranceGoesThroughIt(double miss) {
        ArcPolygon brick = ArcPolygon.Rectangle(0d, 0d, 1d, 1d);
        ArcPolygon wedge = new([new(new(miss, 0d)), new(new(2d + miss, 0d)), new(new(2d + miss, 2d))]);

        ArcPolygon left = Assert.Single(brick.Difference(wedge, Tolerance));

        Assert.Equal(3, left.Shell.Count);
        Assert.Equal(0.5d, left.Area, 1e-6);
    }
}
