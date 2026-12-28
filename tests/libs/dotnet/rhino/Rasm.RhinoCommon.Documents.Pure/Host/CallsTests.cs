using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Host;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CallsTests {
    [Fact]
    public Task ABatchReportsFailuresInOrderAndStillReleasesLaterAcquisitions()
        => Gen.Bool.Array[0, 16].SampleAsync(static async middle => {
            Seq<bool> refusals = [true, false, .. middle, true];
            Atom<int> releases = Atom(0);
            IO<Unit> release = releases.SwapIO(static count => count + 1).Map(unit);
            Seq<IO<Unit>> effects = refusals.Map((refuses, index) => refuses
                ? IO.fail<Unit>(Fault.Of(RhinoReason.Declined, index))
                : Scopes.Released(release));

            Error failure = await Calls.Each(effects).RequireFailureAsync();

            Assert.Equal(refusals.Index().Where(static row => row.Item).Select(static row => row.Index),
                Assert.IsType<ManyErrors>(failure).Errors.Select(static error => Assert.IsType<int>(Assert.IsType<Fault<RhinoReason>>(error).Subject)));
            Assert.Equal(refusals.Count(static refuses => !refuses), releases.Value);
        });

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

        Assert.Equal(0, advanced.Value);
        Assert.Equal(1, releases.Value);
    }
}
