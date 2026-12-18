using CsCheck;
using Xunit;
using Xunit.v3;

namespace Rasm.Testing.Tests;

public sealed class FixturesTests {
    private static IXunitTest Current => Assert.IsType<IXunitTest>(TestContext.Current.Test, exactMatch: false);

    [Fact]
    public Task FinishSettlesNewestFirstExactlyOnceAndRetainsEveryFailure()
        => Gen.Bool.Array[0, 8].SampleAsync(async refusals => {
            Atom<Seq<(int Fixture, TestResult Result)>> settled = Atom(Seq<(int Fixture, TestResult Result)>());
            Fixtures own = new();
            await own.OnTestStartingAsync(Current);
            await Assert.AllAsync(refusals.Index(), async entry => {
                Assert.Equal(entry.Index, await own.TakeAsync(IO.pure(new Fixture<int>(entry.Index, result =>
                    IO.lift(() => settled.Swap(prior => prior.Add((entry.Index, result)))).Bind(_ => when(entry.Item, IO.fail<Unit>(Error.New(entry.Index + 1, "refused"))))))));
            });
            Seq<int> newest = toSeq(Enumerable.Range(0, refusals.Length).Reverse());
            Assert.Equal(
                newest.Filter(fixture => refusals[fixture]),
                Optional(await Record.ExceptionAsync(() => own.OnTestFinishedAsync(Current).AsTask())).ToSeq()
                    .Bind(static thrown => toSeq(Assert.IsType<ErrorException>(thrown, exactMatch: false).ToError().AsIterable().Map(static refusal => refusal.Code - 1))));
            await own.OnTestFinishedAsync(Current);
            Assert.Equal(newest.Map(static fixture => (fixture, TestResult.NotRun)), settled.Value);
        });

    [Fact]
    public async Task ACancelledTestSettlesItsFixturesBeyondTheRunnersCancellation() {
        IXunitTest test = Current;
        TestContext.SetForTest(test, TestEngineStatus.Running, TestContext.Current.CancellationToken);
        using TestContext cancelled = Assert.IsType<TestContext>(TestContext.Current);
        TaskCompletionSource<bool> settled = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Fixtures own = new();
        await own.OnTestStartingAsync(test);
        await own.TakeAsync(IO.pure(new Fixture<Unit>(unit, _ => IO.lift(environment => ignore(settled.TrySetResult(environment.Token.IsCancellationRequested))))));
        cancelled.CancelCurrentTest();
        await own.OnTestFinishedAsync(test);
        Assert.True(settled.Task.IsCompletedSuccessfully);
        Assert.False(await settled.Task);
    }

    [Fact]
    public async Task OpeningThatFinishesAfterTheTestReleasesItsDirectory() {
        Fixtures own = new();
        TaskCompletionSource<Fixture<DirectoryInfo>> opened = new(TaskCreationOptions.RunContinuationsAsynchronously);
        await own.OnTestStartingAsync(Current);
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        Task<DirectoryInfo> taking = own.TakeAsync(IO.liftAsync(() => opened.Task.WaitAsync(cancellation))).AsTask();
        await own.OnTestFinishedAsync(Current);

        Fixture<DirectoryInfo> folder = await Fixtures.Folder.RunAsync(TestContext.Current.CancellationToken);
        try {
            opened.SetResult(folder);
            await Assert.ThrowsAsync<InvalidOperationException>(() => taking.WaitAsync(cancellation));
            Assert.False(Directory.Exists(folder.Value.FullName));
        } finally {
            await folder.Settle(TestResult.Failed).RunAsync(CancellationToken.None);
        }
    }

    [Fact]
    public async Task ThrowingSettlementStillReleasesTheOlderFixture() {
        Fixtures own = new();
        await own.OnTestStartingAsync(Current);
        string path = await own.PathAsync(nameof(ThrowingSettlementStillReleasesTheOlderFixture));
        try {
            await File.WriteAllTextAsync(path, nameof(ThrowingSettlementStillReleasesTheOlderFixture), TestContext.Current.CancellationToken);
            await own.TakeAsync(IO.pure(new Fixture<Unit>(unit, static _ => throw new FormatException("invalid cleanup input"))));
            FormatException refused = await Assert.ThrowsAsync<FormatException>(() => own.OnTestFinishedAsync(Current).AsTask());
            Assert.Equal("invalid cleanup input", refused.Message);
            Assert.False(Directory.Exists(Path.GetDirectoryName(path)));
        } finally {
            await own.OnTestFinishedAsync(Current);
        }
    }
}
