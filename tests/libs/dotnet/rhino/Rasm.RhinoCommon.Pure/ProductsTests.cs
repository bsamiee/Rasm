using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ProductsTests {
    [Fact]
    public async Task EachReplaysLargeBatchesInOrder() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Seq<int> expected = toSeq(Enumerable.Range(1, 100_000));
        IO<int> next = Atom(0).SwapIO(static count => count + 1);
        IO<Seq<(int Index, int Call)>> batch = Products.Each(expected.Map(index => next.Map(call => (Index: index, Call: call))));

        Assert.Equal(expected.Map(static index => (Index: index, Call: index)), await batch.RunAsync(token));
        Assert.Equal(expected.Map(index => (Index: index, Call: index + expected.Count)), await batch.RunAsync(token));
    }

    [Fact]
    public async Task EachCollectsFailuresInOrderAndRunsLaterCleanup() {
        Error first = Fault.Of(RhinoReason.Declined, 1);
        Error second = Fault.Of(RhinoReason.Missing, 3);
        Atom<int> releases = Atom(0);
        IO<Unit> cleanup = Products.Released(releases.SwapIO(static count => count + 1).Map(unit));
        Error failed = await Products.Each([IO.fail<Unit>(first), cleanup, IO.fail<Unit>(second)]).RequireFailureAsync();

        Assert.Equal(Seq(first, second), Assert.IsType<ManyErrors>(failed).Errors);
        Assert.Equal(1, releases.Value);
    }

    [Fact]
    public async Task EachStopsOnCancellationAndReleasesAcquiredResources() {
        using CancellationTokenSource cancellation = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        TaskCompletionSource released = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource advanced = new(TaskCreationOptions.RunContinuationsAsynchronously);
        IO<Seq<Unit>> batch = Products.Each([Products.Released(released.SetResult), IO.liftAsync(() => cancellation.CancelAsync().ToUnit()), IO.lift(advanced.SetResult)]);

        _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => batch.RunAsync(cancellation.Token).AsTask());

        Assert.True(released.Task.IsCompletedSuccessfully);
        Assert.False(advanced.Task.IsCompleted);
    }
}
