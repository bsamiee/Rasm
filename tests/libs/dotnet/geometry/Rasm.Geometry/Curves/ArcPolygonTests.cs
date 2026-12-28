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

            ArcPolygon both = Assert.Single(own.Within(other, Tolerance));
            ArcPolygon left = Assert.Single(own.Less(other, Tolerance));

            Assert.Equal(lens, both.Area, 1e-7);
            Assert.Equal(double.Pi * first * first - lens, left.Area, 1e-7);
            Assert.Equal(second * second * double.Pi - lens, Assert.Single(other.Less(own, Tolerance)).Area, 1e-7);
        });

    [Fact]
    public void AnOpeningWhollyInsideComesBackAsAHoleWhoseAreaIsTakenAway() {
        ArcPolygon wall = ArcPolygon.Rectangle(0d, 0d, 4d, 3d);
        ArcPolygon window = Disc(new(2d, 1.5d), 1d);

        Seq<ArcPolygon> left = wall.Less(window, Tolerance);

        Assert.Equal(2, left.Count);
        Assert.Equal(-double.Pi, left[1].Area, 1e-12);
        Assert.Equal(12d - double.Pi, left.Sum(static piece => piece.Area), 1e-12);
        Assert.Equal(double.Pi, Assert.Single(wall.Within(window, Tolerance)).Area, 1e-12);
        Assert.Empty(window.Less(wall, Tolerance));
    }

    [Fact]
    public void ACutThroughTheMiddleLeavesTwoPiecesThatSayWhichSidesItMade() {
        ArcPolygon wall = ArcPolygon.Rectangle(0d, 0d, 4d, 1d);
        Seq<ArcPolygon> left = wall.Less(ArcPolygon.Rectangle(1d, -1d, 2d, 2d), Tolerance);

        Assert.Equal(2, left.Count);
        Assert.Equal(3d, left.Sum(static piece => piece.Area), 1e-12);
        Assert.All(left, static piece => Assert.Equal(1d, piece.Vertices.Zip(piece.Sides).Filter(static row => row.First.IsCut).Sum(static row => Complex.Abs(row.Second.To - row.Second.From)), 1e-12));
    }

    [Theory]
    [InlineData(1e-3d)]
    [InlineData(1d)]
    [InlineData(1e6d)]
    public void ASharedSideNeitherCutsNorKeepsAnything(double scale) {
        ArcPolygon brick = ArcPolygon.Rectangle(0d, 0d, scale, scale);

        Assert.Equal(scale * scale, Assert.Single(brick.Less(ArcPolygon.Rectangle(scale, 0d, 2d * scale, scale), Tolerance * scale)).Area, 1e-9 * scale * scale);
        Assert.Empty(brick.Less(brick, Tolerance * scale));
        Assert.Equal(brick, Assert.Single(brick.Within(brick, Tolerance * scale)));
    }

    [Theory]
    [InlineData(-4e-7d)]
    [InlineData(0d)]
    [InlineData(4e-7d)]
    public void ACutThatMissesACornerByLessThanTheToleranceGoesThroughIt(double miss) {
        ArcPolygon brick = ArcPolygon.Rectangle(0d, 0d, 1d, 1d);
        ArcPolygon wedge = new([new(new(miss, 0d)), new(new(2d + miss, 0d)), new(new(2d + miss, 2d))]);

        ArcPolygon left = Assert.Single(brick.Less(wedge, Tolerance));

        Assert.Equal(3, left.Vertices.Count);
        Assert.Equal(0.5d, left.Area, 1e-6);
    }

    // --- [SHAPE]

    [Fact]
    public void AGrownHalfDiscKeepsItsStraightSideAndItsCenter() {
        ArcPolygon half = new([new(-2d, 0d), new(2d, 1d)]);
        ArcPolygon grown = half.Grown(0.5d);

        Assert.Equal(2d * double.Pi, half.Area, 1e-12);
        (Complex low, Complex high) = grown.Bounds;
        Expect.Close(new Complex(-double.Sqrt(6d), -0.5d), grown.Vertices[0].Place, 1e-12);
        Expect.Close(new Complex(-2.5d, -0.5d), low, 1e-12);
        Expect.Close(new Complex(2.5d, 2.5d), high, 1e-12);
        Expect.Close(half.Vertices[1].Place, grown.Grown(-0.5d).Vertices[1].Place, 1e-12);
    }

    [Fact]
    public void ATracedCircleHasOneSideHoweverManyStationsItIsReadAt() {
        Seq<ArcVertex> traced = ArcPolygon.Traced(static angle => Complex.FromPolarCoordinates(3d, angle), [0d, 0.4d, 1d, double.Pi / 2d]);

        Assert.Equal(2, traced.Count);
        Assert.Equal(double.Tan(double.Pi / 8d), traced[0].Bulge, 1e-12);
    }

    [Fact]
    public void AsAPathItKeepsItsAreaSidesAndLength() {
        VectorSubpath drawn = VectorSubpath.Of(new ArcPolygon([new(-2d, 0d), new(2d, 1d)]));

        Assert.True(drawn.Closed);
        Assert.Collection(drawn.Segments, static line => Assert.IsType<VectorSegment.Line>(line), static arc => Assert.IsType<VectorSegment.Arc>(arc));
        Assert.Equal(4d + 2d * double.Pi, new VectorPath(drawn).Length, 1e-9);
    }
}
