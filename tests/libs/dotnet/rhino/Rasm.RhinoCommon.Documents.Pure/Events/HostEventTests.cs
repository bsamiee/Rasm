using Rasm.RhinoCommon.Documents.Events;
using Rasm.Testing;
using Rasm.Traversals;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Events;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class HostEventTests {
    [Fact]
    public async Task EachKeyReportsItsFirstMarkAndEveryChangeOfItInArrivalOrder() {
        Atom<(int Key, int Mark)> input = Atom((0, 0));
        Atom<Seq<(int Key, int Mark)>> delivered = Atom(Seq<(int Key, int Mark)>());
        _ = (await Expect.RunSafeAsync(HostEvent.Of(input)
            .Distinct(static row => row.Key, static row => row.Mark)
            .Subscribe(row => delivered.Swap(prior => prior.Add(row)))
            .Bind(_ => Seq((1, 1), (2, 1), (1, 1), (1, 2), (2, 1), (1, 1)).MapM(row => input.SwapIO(_ => row))))).ThrowIfFail();
        Assert.Equal([(1, 1), (2, 1), (1, 2), (1, 1)], delivered.Value);
    }
}
