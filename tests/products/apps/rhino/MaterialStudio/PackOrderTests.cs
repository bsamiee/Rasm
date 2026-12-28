using MaterialStudio.Editing;
using Rasm.Editing.Values;
using Xunit;

namespace MaterialStudio.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PackOrderTests {
    public static TheoryData<Seq<double>, int, Seq<int>, int> Orders
        => new() {
            { [62d, 18d, 14d, 6d], 4_180, [5, 2, 1, 1], 9 * 500 - (4_180 + 209) },
            { [90d, 0d, 9d, 1d], 100, [1, 0, 1, 1], 3 * 500 - (100 + 5) },
        };

    [Theory]
    [MemberData(nameof(Orders), DisableDiscoveryEnumeration = true)]
    public void WholePacksOfEveryClayInTheMixCoverTheWallAndItsBreakage(Seq<double> mix, int bricks, Seq<int> packs, int spare) {
        (Seq<int> sorted, _, int left) = new PackOrder().Sorted(Shares.Of(mix).ThrowIfFail(), bricks).ThrowIfFail();

        Assert.Equal((packs, spare), (sorted, left));
    }
}
