using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests;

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

    [Fact]
    public async Task EachCollectsFailuresInOrderAndRunsLaterCleanup() {
        Error first = Fault.Of(RhinoReason.Declined, 1);
        Error second = Fault.Of(RhinoReason.Missing, 3);
        TaskCompletionSource released = new(TaskCreationOptions.RunContinuationsAsynchronously);

        Error failed = await Products.Each([IO.fail<Unit>(first), Products.Released(released.SetResult), IO.fail<Unit>(second)]).RequireFailureAsync();

        Assert.Equal([first, second], Assert.IsType<ManyErrors>(failed).Errors.AsEnumerable());
        Assert.True(released.Task.IsCompletedSuccessfully);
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
