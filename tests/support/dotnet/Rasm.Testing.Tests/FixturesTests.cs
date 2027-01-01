using System.Globalization;
using Xunit;
using Xunit.v3;

namespace Rasm.Testing.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FixturesTests(Fixtures fixtures) {
    private static IXunitTest Current => Assert.IsType<IXunitTest>(TestContext.Current.Test, exactMatch: false);

    [Fact]
    public async Task TheRunnerSettlesAFixtureWithTheResultOfItsTest()
        => _ = await fixtures.TakeAsync(IO.pure(new Fixture<Unit>(unit, static result => IO.lift(() => Assert.Equal(TestResult.Passed, result)))));

    [Fact]
    public async Task FixturesSettleNewestFirstOnceAndEveryFailureIsReported() {
        Atom<Seq<int>> settled = Atom(Seq<int>());
        Fixtures own = await StartedAsync();
        foreach (int fixture in Enumerable.Range(0, 4))
            _ = await own.TakeAsync(IO.pure(new Fixture<int>(fixture, _ => settled.SwapIO(prior => prior.Add(fixture))
                .Bind(_ => fixture % 2 is 0 ? unitIO : throw new InvalidOperationException(fixture.ToString(CultureInfo.InvariantCulture))))));

        AggregateException refused = await Assert.ThrowsAsync<AggregateException>(() => own.OnTestFinishedAsync(Current).AsTask());
        await own.OnTestFinishedAsync(Current);

        Assert.Equal(["3", "1"], refused.InnerExceptions.Select(static failure => failure.Message), StringComparer.Ordinal);
        Assert.Equal([3, 2, 1, 0], settled.Value);
    }

    [Fact]
    public async Task AFolderAcquiredAfterItsTestFinishedIsDeletedBeforeTheCallerCanUseIt() {
        Fixtures own = await StartedAsync();
        CancellationToken runner = TestContext.Current.CancellationToken;
        (Task<DirectoryInfo> taking, Action<Fixture<DirectoryInfo>> open) = Pending<DirectoryInfo>(own, runner);

        await own.OnTestFinishedAsync(Current);
        Fixture<DirectoryInfo> folder = await Fixtures.Folder.RunTestAsync();
        open(folder);

        _ = await Assert.ThrowsAsync<InvalidOperationException>(() => taking.WaitAsync(runner));
        Assert.False(Directory.Exists(folder.Value.FullName));
    }

    [Fact]
    public async Task AFailedLateReleaseReachesItsCallerWhileEarlierFixturesAreStillSettling() {
        Fixtures own = await StartedAsync();
        IOException failure = new(nameof(AFailedLateReleaseReachesItsCallerWhileEarlierFixturesAreStillSettling));
        CancellationToken runner = TestContext.Current.CancellationToken;
        (Task<Unit> taking, Action<Fixture<Unit>> open) = Pending<Unit>(own, runner);
        _ = await own.TakeAsync(IO.pure(new Fixture<Unit>(unit, _ => IO.liftAsync(async () => {
            open(new(unit, _ => IO.lift(Unit () => throw failure)));
            Assert.Same(failure, await Assert.ThrowsAsync<IOException>(() => taking.WaitAsync(runner)));
            return unit;
        }))));

        await own.OnTestFinishedAsync(Current);
        Assert.True(taking.IsFaulted);
    }

    [Fact]
    public async Task AFixtureOpenedAfterItsTestWasCancelledAndFinishedIsStillSettled() {
        IXunitTest test = Current;
        CancellationToken runner = TestContext.Current.CancellationToken;
        TestContext.SetForTest(test, TestEngineStatus.Running, runner);
        using TestContext cancelled = Assert.IsType<TestContext>(TestContext.Current);
        Atom<Option<bool>> settlementCancelled = Atom(Option<bool>.None);
        Fixtures own = await StartedAsync();
        (Task<Unit> taking, Action<Fixture<Unit>> open) = Pending<Unit>(own, runner);

        cancelled.CancelCurrentTest();
        await own.OnTestFinishedAsync(test);
        open(new(unit, _ => IO.lift(environment => ignore(settlementCancelled.Swap(_ => Some(environment.Token.IsCancellationRequested))))));

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => taking.WaitAsync(runner));
        Assert.Equal(Some(value: false), settlementCancelled.Value);
    }

    private static async ValueTask<Fixtures> StartedAsync() {
        Fixtures own = new();
        await own.OnTestStartingAsync(Current);
        return own;
    }

    private static (Task<T> Taking, Action<Fixture<T>> Open) Pending<T>(Fixtures own, CancellationToken runner) {
        TaskCompletionSource<Fixture<T>> opening = new(TaskCreationOptions.RunContinuationsAsynchronously);
        return (own.TakeAsync<T>(_ => new(opening.Task.WaitAsync(runner))).AsTask(), opening.SetResult);
    }
}
