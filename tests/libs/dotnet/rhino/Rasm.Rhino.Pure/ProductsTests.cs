using Xunit;

namespace Rasm.Rhino.Pure.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ProductsTests {
    [Fact]
    public async Task EachReplaysLargeBatchesInOrder() {
        int[] expected = [.. Enumerable.Range(1, 100_000)];
        IO<Seq<int>> batch = Products.Each(toSeq(expected).Map(static index => IO.lift(() => index)));
        CancellationToken token = TestContext.Current.CancellationToken;

        Assert.Equal(expected, (await batch.RunAsync(token)).AsEnumerable());
        Assert.Equal(expected, (await batch.RunAsync(token)).AsEnumerable());
    }
}
