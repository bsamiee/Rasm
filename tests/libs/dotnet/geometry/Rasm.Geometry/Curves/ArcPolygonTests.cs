using System.Numerics;
using CsCheck;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Paths;
using Rasm.Testing;
using Xunit;

namespace Rasm.Geometry.Tests.Curves;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ArcPolygonTests {
    private const double Tolerance = 1e-6d;

    private static ArcPolygon Disc(Complex center, double radius) => new([new(center - radius, 1d), new(center + radius, 1d)]);

    private static double Lens(double apart, double first, double second) {
        double along = (apart * apart + first * first - second * second) / (2d * apart);
        return first * first * double.Acos(along / first) + second * second * double.Acos((apart - along) / second)
            - apart * double.Sqrt(first * first - along * along);
    }

    // --- [CUTS]

    [Fact]
    public void TwoDiscsShareTheLensOfTheirCirclesAndLeaveTheRest()
        => Gen.Double[1d, 3d].Select(Gen.Double[1d, 3d], Gen.Double[0.1d, 0.9d], Gen.Double[0d, double.Tau]).Sample(static (first, second, share, angle) => {
            double apart = double.Lerp(double.Abs(first - second), first + second, share);
            (ArcPolygon own, ArcPolygon other) = (Disc(new(2d, -1d), first), Disc(new Complex(2d, -1d) + Complex.FromPolarCoordinates(apart, angle), second));
            double lens = Lens(apart, first, second);

            ArcPolygon both = Assert.Single(own.Intersection(other, Tolerance));
            ArcPolygon left = Assert.Single(own.Difference(other, Tolerance));

            Assert.Equal(lens, both.Area, 1e-7);
            Assert.Equal(double.Pi * first * first - lens, left.Area, 1e-7);
            Assert.Equal(second * second * double.Pi - lens, Assert.Single(other.Difference(own, Tolerance)).Area, 1e-7);
        });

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

    [Fact]
    public void ACutThroughTheMiddleLeavesTwoPiecesThatSayWhichSidesItMade() {
        ArcPolygon wall = ArcPolygon.Rectangle(0d, 0d, 4d, 1d);
        Seq<ArcPolygon> left = wall.Difference(ArcPolygon.Rectangle(1d, -1d, 2d, 2d), Tolerance);

        Assert.Equal(2, left.Count);
        Assert.Equal(3d, left.Sum(static piece => piece.Area), 1e-12);
        Assert.All(left, static piece => Assert.Equal(1d, piece.Shell.Zip(piece.Rings[0]).Filter(static row => row.First.IsCut).Sum(static row => Complex.Abs(row.Second.To - row.Second.From)), 1e-12));
    }

    [Fact]
    public void TwoOpeningsThatOverlapLeaveOneHole() {
        ArcPolygon left = Assert.Single(ArcPolygon.Rectangle(0d, 0d, 10d, 4d).Difference(ArcPolygon.Rectangle(4d, 1d, 6d, 3d), Tolerance)
            .Bind(static wall => wall.Difference(ArcPolygon.Rectangle(5d, 2d, 7d, 3.5d), Tolerance)));

        Assert.Equal(8, Assert.Single(left.Holes).Count);
        Assert.Equal(34d, left.Area, 1e-12);
    }

    [Fact]
    public void AUnionThatClosesRoundAGapLeavesItOpenUntilAPlugFillsIt() {
        ArcPolygon jaws = new([new(new(0d, 0d)), new(new(3d, 0d)), new(new(3d, 1d)), new(new(1d, 1d)), new(new(1d, 2d)), new(new(3d, 2d)), new(new(3d, 3d)), new(new(0d, 3d))]);

        ArcPolygon closed = Assert.Single(jaws.Union(ArcPolygon.Rectangle(2d, 0d, 3d, 3d), Tolerance));

        Assert.Equal((4, 1), (closed.Shell.Count, closed.Holes.Count));
        Assert.Equal(8d, closed.Area, 1e-12);
        ArcPolygon plugged = Assert.Single(closed.Union(ArcPolygon.Rectangle(1d, 1d, 2d, 2d), Tolerance));
        Assert.Equal((4, 0, 9d), (plugged.Shell.Count, plugged.Holes.Count, plugged.Area));
    }

    [Fact]
    public void WhatIsLeftComesApartWhereACutOnlyTouchesTheOtherSide() {
        Seq<ArcPolygon> beside = ArcPolygon.Rectangle(0d, 0d, 6d, 2d).Difference(Disc(new(3d, 1d), 1d), Tolerance);
        ArcPolygon steps = new([new(new(0d, 0d)), new(new(2d, 0d)), new(new(2d, 1d)), new(new(1d, 1d)), new(new(1d, 2d)), new(new(0d, 2d))]);

        Assert.Equal(2, beside.Count);
        Assert.All(beside, static piece => Assert.Equal(6d - double.Pi / 2d, piece.Area, 1e-9));
        Assert.Equal(Seq(1d, 1d), steps.Difference(ArcPolygon.Rectangle(-1d, -1d, 1d, 1d), Tolerance).Map(static piece => piece.Area));
    }

    [Theory]
    [InlineData(1e-3d)]
    [InlineData(1d)]
    [InlineData(1e6d)]
    public void ASharedSideNeitherCutsNorKeepsAnything(double scale) {
        ArcPolygon brick = ArcPolygon.Rectangle(0d, 0d, scale, scale);

        Assert.Equal(scale * scale, Assert.Single(brick.Difference(ArcPolygon.Rectangle(scale, 0d, 2d * scale, scale), Tolerance * scale)).Area, 1e-9 * scale * scale);
        Assert.Empty(brick.Difference(brick, Tolerance * scale));
        Assert.Equal(brick, Assert.Single(brick.Intersection(brick, Tolerance * scale)));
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

    // --- [SHAPE]

    [Fact]
    public void AGrownHalfDiscKeepsItsStraightSideAndItsCenter() {
        ArcPolygon half = new([new(-2d, 0d), new(2d, 1d)]);
        ArcPolygon grown = half.Inflated(0.5d);

        Assert.Equal(2d * double.Pi, half.Area, 1e-12);
        Expect.Close(new Complex(-double.Sqrt(6d), -0.5d), grown.Shell[0].Position, 1e-12);
        Expect.Close(new Complex(-2.5d, -0.5d), grown.Bounds.Min.Planar, 1e-12);
        Expect.Close(new Complex(2.5d, 2.5d), grown.Bounds.Max.Planar, 1e-12);
        Expect.Close(half.Shell[1].Position, grown.Inflated(-0.5d).Shell[1].Position, 1e-12);
    }

    [Fact]
    public void ATracedCircleHasOneSideHoweverManyStationsItIsReadAt() {
        Seq<ArcVertex> traced = ArcPolygon.Traced(static angle => Complex.FromPolarCoordinates(3d, angle), [0d, 0.4d, 1d, double.Pi / 2d], Tolerance);

        Assert.Equal(2, traced.Count);
        Assert.Equal(double.Tan(double.Pi / 8d), traced[0].Bulge, 1e-12);
        Assert.Equal(1.5d * double.Pi, ArcPolygon.Length(traced), 1e-12);
    }

    [Fact]
    public void AFlatEllipseIsFollowedToTheToleranceWhereItTurnsHardest() {
        const double Flat = 0.1d;
        const double Fine = 1e-5d;
        ArcPolygon half = new(ArcPolygon.Traced(static angle => new(double.Cos(angle), Flat * double.Sin(angle)), [0d, double.Pi / 2d, double.Pi], Fine));

        Assert.InRange(half.Shell.Count, 5, 200);
        Assert.Equal(double.Pi * Flat / 2d, half.Area, 3d * Fine);
        Assert.All(half.Flattened(Fine)[0], static at => {
            double level = at.Real * at.Real + at.Imaginary * at.Imaginary / (Flat * Flat) - 1d;
            double slope = 2d * double.Hypot(at.Real, at.Imaginary / (Flat * Flat));
            Assert.InRange(double.Abs(level) / slope, 0d, 2d * Fine);
        });
    }

    [Fact]
    public void AsAPathItKeepsItsAreaSidesAndLength() {
        VectorPath drawn = VectorPath.Of(new([new(-2d, 0d), new(2d, 1d)], [[new(new(-0.5d, 0.5d)), new(new(-0.5d, 1d)), new(new(0.5d, 1d)), new(new(0.5d, 0.5d))]]));

        Assert.All(drawn.Subpaths, static ring => Assert.True(ring.Closed));
        Assert.Equal(4, drawn.Subpaths[1].Segments.Count);
        Assert.Collection(drawn.Subpaths[0].Segments, static line => Assert.IsType<VectorSegment.Line>(line), static arc => Assert.IsType<VectorSegment.Arc>(arc));
        Assert.Equal(7d + 2d * double.Pi, drawn.Length, 1e-9);
    }
}
