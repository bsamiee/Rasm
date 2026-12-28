using Rasm.RhinoCommon.Documents.Host;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Host;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ScopesTests {
    [Fact]
    public async Task ATransferLeavesTheValueWithItsRecipientAndWhatItOpenedWithTheCaller() {
        Atom<bool> open = Atom(value: true);
        (MemoryStream made, bool during) = (await Expect.RunSafeAsync(
            from held in Scopes.Transfer(static () => new MemoryStream(), value => Scopes.Released(() => open.Swap(static _ => false)).Map(_ => value))
            select (held, open.Value))).ThrowIfFail();
        await using MemoryStream stream = made;
        Assert.Equal((true, false, true), (during, open.Value, stream.CanWrite));
    }

    [Fact]
    public async Task ATransferDisposesTheValueWhenConstructingTheContinuationThrows() {
        await using MemoryStream stream = new();
        InvalidOperationException cause = new();
        Error failure = await Scopes.Transfer<MemoryStream, Unit>(() => stream, _ => throw cause).RequireFailureAsync();
        Assert.Same(cause, failure.ToException());
        Assert.False(stream.CanWrite);
    }
}
