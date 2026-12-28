using System.Numerics;
using Rasm.Geometry.Curves;
using Xunit;

namespace Rasm.Masonry.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MasonryUnitTests {
    private const double Tolerance = 1e-7;

    [Fact]
    public void ABrickKeepsAHoleUntilACutRunsThroughItAndLeavesANotch() {
        MasonryUnit brick = MasonryUnit.Of(new UnitKind("stretcher"), new UnitAddress(3, 2), ArcPolygon.Rectangle(0d, 0d, 0.215, 0.065), Complex.One);
        ArcPolygon pipe = ArcPolygon.Rectangle(0.1, 0.02, 0.11, 0.04);
        MasonryUnit drilled = Assert.Single(brick.Less(pipe, Tolerance));
        Assert.Single(drilled.Face.Holes);
        Assert.Equal(0.215 * 0.065 - 0.01 * 0.02, drilled.Face.Area, 1e-12);
        Assert.Equal(drilled, Assert.Single(drilled.Less(ArcPolygon.Rectangle(0.102, 0.025, 0.108, 0.035), Tolerance)));

        MasonryUnit cut = Assert.Single(drilled.Within(ArcPolygon.Rectangle(0d, 0d, 0.105, 0.065), Tolerance));
        Assert.Empty(cut.Face.Holes);
        Assert.Equal(0.105 * 0.065 - 0.005 * 0.02, cut.Face.Area, 1e-12);
        Assert.Equal((brick.Element, brick.Size), (cut.Element, cut.Size));

        Seq<MasonryUnit> halves = drilled.Less(ArcPolygon.Rectangle(0.103, -0.01, 0.107, 0.1), Tolerance);
        Assert.Equal(Seq(0, 1), halves.Map(static half => half.Piece));
        Assert.Equal(0.211 * 0.065 - 0.006 * 0.02, halves.Sum(static half => half.Face.Area), 1e-12);
    }
}
