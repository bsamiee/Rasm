using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SessionTests {
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task TransfersCleanupAcrossCancellation(bool before) {
        using CancellationTokenSource cancellation = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        using EnvIO owned = EnvIO.New(token: cancellation.Token);
        TaskCompletionSource released = new(TaskCreationOptions.RunContinuationsAsynchronously);
        owned.Resources.Acquire(released, static ended => IO.lift(ended.SetResult));
        await (before ? cancellation.CancelAsync() : Task.CompletedTask);

        Fin<int> result = await Session.RunSafeAsync(IO.liftAsync(async environment => {
            Assert.False(before);
            await cancellation.CancelAsync().ConfigureAwait(false);
            return await Task.FromCanceled<int>(environment.Token).ConfigureAwait(false);
        }), cancellation.Token, owned);

        Assert.True(Errors.Cancelled.Is(result.RequireFailure()));
        Assert.True(released.Task.IsCompletedSuccessfully);
    }
}
