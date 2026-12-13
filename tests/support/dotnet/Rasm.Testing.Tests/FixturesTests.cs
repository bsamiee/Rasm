using CsCheck;
using Rasm.Testing;
using Xunit;
using Xunit.v3;

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.Testing.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FixturesTests {

    [Fact]
    public Task FinishSettlesEachStoreOnceNewestFirstAndKeepsEveryFailure() {
        IXunitTest test = Assert.IsType<IXunitTest>(TestContext.Current.Test, exactMatch: false);
        return Gen.Bool.Array[0, 8].SampleAsync(async refusals => {
            Atom<Seq<(int Fixture, TestResult Result)>> settled = Atom(Seq<(int Fixture, TestResult Result)>());
            Fixtures own = new();
            await own.OnTestStartingAsync(test);
            await toSeq(refusals.Index()).TraverseM(entry => IO.liftAsync(async _ => {
                Assert.Equal(entry.Index, await own.TakeAsync(IO.pure(new Fixture<int>(entry.Index, result =>
                    IO.lift(() => settled.Swap(prior => prior.Add((entry.Index, result)))).Bind(_ => when(entry.Item, IO.fail<Unit>(Error.New(entry.Index + 1, "refused"))))))));
                return unit;
            })).As().RunAsync(TestContext.Current.CancellationToken);
            Seq<int> newest = toSeq(Enumerable.Range(0, refusals.Length).Reverse());
            Assert.Equal(
                newest.Filter(fixture => refusals[fixture]),
                Optional(await Record.ExceptionAsync(() => own.OnTestFinishedAsync(test).AsTask())).ToSeq()
                    .Bind(static thrown => toSeq(Assert.IsType<ErrorException>(thrown, exactMatch: false).ToError().AsIterable().Map(static refusal => refusal.Code - 1))));
            await own.OnTestFinishedAsync(test);
            Assert.Equal(newest.Map(static fixture => (fixture, TestResult.NotRun)), settled.Value);
        });
    }

    [Fact]
    public async Task OpeningThatFinishesAfterTheTestReleasesItsDirectory() {
        IXunitTest test = Assert.IsType<IXunitTest>(TestContext.Current.Test, exactMatch: false);
        Fixtures own = new();
        TaskCompletionSource<Fixture<DirectoryInfo>> opened = new(TaskCreationOptions.RunContinuationsAsynchronously);
        await own.OnTestStartingAsync(test);
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        Task<DirectoryInfo> taking = own.TakeAsync(IO.liftAsync(() => opened.Task.WaitAsync(cancellation))).AsTask();
        await own.OnTestFinishedAsync(test);

        Fixture<DirectoryInfo> folder = await Fixtures.Folder.RunAsync(TestContext.Current.CancellationToken);
        try
        {
            opened.SetResult(folder);
            await Assert.ThrowsAsync<InvalidOperationException>(() => taking.WaitAsync(cancellation));
            Assert.False(Directory.Exists(folder.Value.FullName));
        } finally
        {
            await when(Directory.Exists(folder.Value.FullName), folder.Settle(TestResult.Failed)).As().RunAsync(CancellationToken.None);
        }
    }

    [Fact]
    public async Task ThrowingSettlementStillReleasesTheOlderFixture() {
        IXunitTest test = Assert.IsType<IXunitTest>(TestContext.Current.Test, exactMatch: false);
        Fixtures own = new();
        await own.OnTestStartingAsync(test);
        Fixture<DirectoryInfo> folder = await Fixtures.Folder.RunAsync(TestContext.Current.CancellationToken);
        try
        {
            await own.TakeAsync(IO.pure(folder));
            await own.TakeAsync(IO.pure(new Fixture<Unit>(unit, static _ => throw new FormatException("invalid cleanup input"))));
            FormatException refused = await Assert.ThrowsAsync<FormatException>(() => own.OnTestFinishedAsync(test).AsTask());
            Assert.Equal("invalid cleanup input", refused.Message);
            Assert.False(Directory.Exists(folder.Value.FullName));
        } finally
        {
            await when(Directory.Exists(folder.Value.FullName), folder.Settle(TestResult.Failed)).As().RunAsync(CancellationToken.None);
        }
    }

    [Fact]
    public async Task FolderSettlementDeletesPopulatedDirectory() {
        Fixture<DirectoryInfo> opened = await Fixtures.Folder.RunAsync(TestContext.Current.CancellationToken);
        try
        {
            await File.WriteAllTextAsync(Path.Combine(opened.Value.FullName, "held.txt"), nameof(FolderSettlementDeletesPopulatedDirectory), TestContext.Current.CancellationToken);
        } finally
        {
            await opened.Settle(TestResult.Failed).RunAsync(TestContext.Current.CancellationToken);
        }

        Assert.False(Directory.Exists(opened.Value.FullName));
    }
}
