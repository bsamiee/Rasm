using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests;

public sealed class ProductsTests {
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
        Atom<int> releases = Atom(0);
        Atom<int> advanced = Atom(0);
        IO<Seq<Unit>> batch = Products.Each([
            Products.Released(releases.SwapIO(static count => count + 1).Map(unit)),
            IO.liftAsync(() => cancellation.CancelAsync().ToUnit()),
            advanced.SwapIO(static count => count + 1).Map(unit),
        ]);

        _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => batch.RunAsync(cancellation.Token).AsTask());

        Assert.Equal(0, advanced.Value);
        Assert.Equal(1, releases.Value);
    }
}
