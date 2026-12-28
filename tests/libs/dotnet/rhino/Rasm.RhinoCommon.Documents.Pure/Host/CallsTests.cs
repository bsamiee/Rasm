using Rasm.RhinoCommon.Documents.Host;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Host;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CallsTests {
    [Fact]
    public async Task ABatchNamesEveryEffectThatFailedAndStillRunsThoseBetweenThem() {
        Atom<int> releases = Atom(0);
        Error first = Fault.Of(RhinoReason.Declined, 0);
        Error last = Fault.Of(RhinoReason.Declined, 2);

        Error failure = await Calls.Each([
            IO.fail<Unit>(first),
            Scopes.Released(releases.SwapIO(static count => count + 1).Map(unit)),
            IO.fail<Unit>(last),
        ]).RequireFailureAsync();

        Assert.Equal(Seq(first, last), Assert.IsType<ManyErrors>(failure).Errors);
        Assert.Equal(1, releases.Value);
    }

    [Fact]
    public async Task CancellingABatchSkipsLaterEffectsAndReleasesAcquiredResources() {
        using CancellationTokenSource cancellation = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        Atom<int> releases = Atom(0);
        Atom<int> advanced = Atom(0);
        IO<Seq<Unit>> batch = Calls.Each([
            Scopes.Released(releases.SwapIO(static count => count + 1).Map(unit)),
            IO.liftAsync(() => cancellation.CancelAsync().ToUnit()),
            advanced.SwapIO(static count => count + 1).Map(unit),
        ]);

        _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => batch.RunAsync(cancellation.Token).AsTask());

        Assert.Equal((0, 1), (advanced.Value, releases.Value));
    }
}
