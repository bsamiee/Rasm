using Rasm.RhinoCommon.Documents.Host;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Host;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SessionTests {
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ARunBoundToACancelledScopeEndsCancelledAndNeverStartsWhenCancelledFirst(bool before) {
        using CancellationTokenSource cancellation = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        using EnvIO scope = EnvIO.New(token: cancellation.Token);
        Atom<int> started = Atom(0);
        await (before ? cancellation.CancelAsync() : Task.CompletedTask);

        Fin<int> result = await Session.StartAsync(started.SwapIO(static count => count + 1).Bind(_ => IO.liftAsync(async environment => {
            await cancellation.CancelAsync().ConfigureAwait(false);
            return await Task.FromCanceled<int>(environment.Token).ConfigureAwait(false);
        })).Scoped(Some(scope)));

        Assert.True(Errors.Cancelled.Is(result.RequireFailure()));
        Assert.Equal(before ? 0 : 1, started.Value);
    }
}
