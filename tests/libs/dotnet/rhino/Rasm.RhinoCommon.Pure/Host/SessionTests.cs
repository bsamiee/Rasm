using Rasm.RhinoCommon.Documents.Host;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SessionTests {
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task CancellationReleasesOnceWhatARunAcquiredAndNothingElse(bool before) {
        using CancellationTokenSource cancellation = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        using EnvIO scope = EnvIO.New(token: cancellation.Token);
        using EnvIO owned = EnvIO.New(token: cancellation.Token);
        Atom<int> releases = Atom(0);
        owned.Resources.Acquire(releases, static counter => counter.SwapIO(static count => count + 1).Map(unit));
        await (before ? cancellation.CancelAsync() : Task.CompletedTask);

        Fin<Unit> result = await Session.StartAsync(use(() => owned).Bind(_ => IO.liftAsync(async environment => {
            Assert.False(before);
            await cancellation.CancelAsync().ConfigureAwait(false);
            return await Task.FromCanceled<Unit>(environment.Token).ConfigureAwait(false);
        })).Bracket().Scoped(Some(scope)));

        Assert.True(Errors.Cancelled.Is(result.RequireFailure()));
        Assert.Equal(before ? 0 : 1, releases.Value);
    }
}
