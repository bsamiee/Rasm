using CsCheck;
using Rasm.Testing;
using Xunit;
using Xunit.v3;

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.Testing.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FixturesTests {

    // --- [SETTLEMENT]

    public static TheoryData<TestResult> Results { get; } = [.. Enum.GetValues<TestResult>()];

    [Fact]
    public Task FinishSettlesEachStoreOnceNewestFirstAndKeepsEveryFailure() {
        IXunitTest test = Assert.IsType<IXunitTest>(TestContext.Current.Test, exactMatch: false);
        return Gen.Bool.Array[0, 8].SampleAsync(async refusals => {
            Atom<Seq<(int Fixture, TestResult Result)>> settled = Atom(Seq<(int Fixture, TestResult Result)>());
            Fixtures own = new();
            await own.OnTestStartingAsync(test);
            foreach ((int fixture, bool refuses) in refusals.Index())
                Assert.Equal(fixture, await own.TakeAsync(IO.pure(new Fixture<int>(fixture, result =>
                    IO.lift(() => settled.Swap(prior => prior.Add((fixture, result)))).Bind(_ => when(refuses, IO.fail<Unit>(Error.New(fixture + 1, "refused"))))))));
            Seq<int> newest = toSeq(Enumerable.Range(0, refusals.Length).Reverse());
            Assert.Equal(
                newest.Filter(fixture => refusals[fixture]),
                Optional(await Record.ExceptionAsync(() => own.OnTestFinishedAsync(test).AsTask())).ToSeq()
                    .Bind(static thrown => toSeq(Assert.IsType<ErrorException>(thrown, exactMatch: false).ToError().AsIterable().Map(static refusal => refusal.Code - 1))));
            await own.OnTestFinishedAsync(test);
            Assert.Equal(newest.Map(static fixture => (fixture, TestResult.NotRun)), settled.Value);
        });
    }

    [Theory]
    [MemberData(nameof(Results))]
    public async Task FolderSettlementDeletesTheFolderWhateverTheResult(TestResult result) {
        Fixture<DirectoryInfo> opened = await Fixtures.Folder.RunAsync(TestContext.Current.CancellationToken);
        await File.WriteAllTextAsync(Path.Combine(opened.Value.FullName, "held.txt"), nameof(FolderSettlementDeletesTheFolderWhateverTheResult), TestContext.Current.CancellationToken);
        await opened.Settle(result).RunAsync(TestContext.Current.CancellationToken);
        Assert.False(Directory.Exists(opened.Value.FullName));
    }
}
