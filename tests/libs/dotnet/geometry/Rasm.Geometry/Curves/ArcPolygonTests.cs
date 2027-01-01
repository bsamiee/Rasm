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

    [Fact]
    public void AQuarterCircleSharedWithASemicircleBoundsTheOverlapButDisappearsInsideAUnion() {
        ArcPolygon disc = Disc(Complex.Zero, 2d);
        double bulge = double.Tan(double.Pi / 8d);
        ArcPolygon sector = new([new(2d, bulge), new(new(0, 2)), new(Complex.Zero)]);
        ArcPolygon corner = new([new(new(0, 2), -bulge), new(2d), new(new(2, 2))]);

        Assert.Equal(double.Pi, Assert.Single(disc.Intersection(sector, Tolerance)).Area, 1e-12);
        Assert.Equal(3d * double.Pi, Assert.Single(disc.Difference(sector, Tolerance)).Area, 1e-12);
        Assert.Empty(disc.Intersection(corner, Tolerance));
        ArcPolygon whole = Assert.Single(disc.Union(corner, Tolerance));
        Assert.True(whole.IsSimple(Tolerance));
        Assert.Equal(4d + 3d * double.Pi, whole.Area, 1e-12);
        Assert.Equal(4d + 3d * double.Pi, Assert.Single(whole.Rings).Sum(static side => side.Length), 1e-12);
    }

    [Fact]
    public void PartlySharedStraightEdgesDistinguishOverlapFromAbutment() {
        ArcPolygon wall = ArcPolygon.Rectangle(0, 0, 4, 2);
        ArcPolygon overlap = ArcPolygon.Rectangle(2, 0, 6, 1);
        ArcPolygon step = ArcPolygon.Rectangle(2, -1, 6, 0);

        Assert.Equal(2d, Assert.Single(wall.Intersection(overlap, Tolerance)).Area, 1e-12);
        Assert.Equal(6d, Assert.Single(wall.Difference(overlap, Tolerance)).Area, 1e-12);
        Assert.Empty(wall.Intersection(step, Tolerance));
        ArcPolygon whole = Assert.Single(wall.Union(step, Tolerance));
        Assert.True(whole.IsSimple(Tolerance));
        Assert.Equal(12d, whole.Area, 1e-12);
        Assert.Equal(18d, Assert.Single(whole.Rings).Sum(static side => side.Length), 1e-12);
    }

    [Theory]
    [InlineData(2)]
    [InlineData(3)]
    [InlineData(4)]
    public void AThroughCutPreservesAStripWiderThanTheJoiningTolerance(int widths) {
        double width = widths * Tolerance;
        ArcPolygon wall = ArcPolygon.Rectangle(0, 0, 1, 1);
        ArcPolygon opening = ArcPolygon.Rectangle(width, -1, 2, 2);

        ArcPolygon strip = Assert.Single(wall.Difference(opening, Tolerance));

        Assert.True(strip.IsSimple(Tolerance));
        Assert.Equal(width, strip.Area, 1e-14);
        Assert.Equal(width, Assert.Single(strip.Shell, static vertex => vertex.IsCut).Position.Real, 1e-14);
    }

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
