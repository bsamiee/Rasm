using MaterialStudio.Editing;
using Rasm.Editing.Values;
using Xunit;

namespace MaterialStudio.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PackOrderTests {
    [Fact]
    public void WholePacksCoverTheWallWithBreakageAndRestateTheMixTheyMake() {
        Shares mix = Shares.Of(Seq(62d, 18d, 14d, 6d)).ThrowIfFail();
        (Seq<int> packs, Shares bought, int spare) = new PackOrder().Sorted(mix, 4_180).ThrowIfFail();

        Assert.Equal(Seq(5, 2, 1, 1), packs);
        Assert.Equal(9 * 500 - (4_180 + 209), spare);
        Assert.Equal([5d / 9d, 2d / 9d, 1d / 9d, 1d / 9d], bought.Rows.Select(static row => row.Part));
    }

    [Fact]
    public void ASmallPanelStillBuysOnePackOfEveryClayInTheMix() {
        Shares mix = Shares.Of(Seq(90d, 0d, 9d, 1d)).ThrowIfFail();
        (Seq<int> packs, _, int spare) = new PackOrder().Sorted(mix, 100).ThrowIfFail();

        Assert.Equal(Seq(1, 0, 1, 1), packs);
        Assert.Equal(3 * 500 - 105, spare);
    }

    [Fact]
    public void PacksTheMakerBlendedNeedNoneOfEachClay() => Assert.Equal((1, 500 - 105), new PackOrder().Blended(100));

    [Theory]
    [InlineData(500, 3, 60d, 50d / 3d, 1.5)]
    [InlineData(60, 1, 60d, 1d, 1d)]
    public void PacksOpenTogetherReachNoHigherThanOneDaysLift(int size, int open, double perSquareMeter, double along, double up) {
        (UnitsNet.Length Along, UnitsNet.Length Up) reach = new PackOrder { Size = size, Open = open }.Reach(perSquareMeter);

        Assert.Equal(along, reach.Along.Meters.ToDouble(), 9);
        Assert.Equal(up, reach.Up.Meters.ToDouble(), 9);
    }
}
