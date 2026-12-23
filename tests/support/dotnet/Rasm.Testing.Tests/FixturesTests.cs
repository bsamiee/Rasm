using CsCheck;
using Xunit;
using Xunit.v3;

[assembly: AssemblyFixture(typeof(Rasm.Testing.Fixtures))]

namespace Rasm.Testing.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FixturesTests(Fixtures fixtures) {
    private sealed class Disposable(Func<ValueTask> dispose) : IAsyncDisposable {
        public ValueTask DisposeAsync() => dispose();
    }

    private static IXunitTest Current => Assert.IsType<IXunitTest>(TestContext.Current.Test, exactMatch: false);

    private static async ValueTask<Fixtures> StartedAsync() {
        Fixtures own = new();
        await own.OnTestStartingAsync(Current);
        return own;
    }

    [Fact]
    public async Task TheRunnerPassesTheTestResultToItsFixtures()
        => _ = await fixtures.TakeAsync(IO.pure(new Fixture<Unit>(unit, result =>
            IO.lift(() => Assert.Equal(TestResult.Passed, result)))));

    [Fact]
    public Task FinishSettlesNewestFirstExactlyOnceAndRetainsEveryFailure()
        => Gen.Bool.Array[0, 8].SampleAsync(async refusals => {
            Atom<Seq<(int Fixture, TestResult Result)>> settled = Atom(Seq<(int Fixture, TestResult Result)>());
            Fixtures own = await StartedAsync();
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
    public async Task ACancelledTestWaitsForAsyncTeardownAndReportsItsFailure() {
        IXunitTest test = Current;
        CancellationToken runner = TestContext.Current.CancellationToken;
        TestContext.SetForTest(test, TestEngineStatus.Running, runner);
        using TestContext cancelled = Assert.IsType<TestContext>(TestContext.Current);
        TaskCompletionSource<bool> settling = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource allowTeardown = new(TaskCreationOptions.RunContinuationsAsynchronously);
        FormatException refused = new("teardown failed after cancellation");
        Fixtures own = await StartedAsync();
        await own.TakeAsync(IO.pure(new Fixture<Unit>(unit, _ => IO.liftAsync<Unit>(async environment => {
            settling.SetResult(environment.Token.IsCancellationRequested);
            await allowTeardown.Task.WaitAsync(runner);
            throw refused;
        }))));
        cancelled.CancelCurrentTest();
        Task finishing = own.OnTestFinishedAsync(test).AsTask();
        try {
            Assert.False(await settling.Task.WaitAsync(runner));
            Assert.False(finishing.IsCompleted);
        } finally {
            allowTeardown.SetResult();
            Assert.Same(refused, await Record.ExceptionAsync(() => finishing.WaitAsync(runner)));
        }
    }

    [Fact]
    public async Task CancellationWhileOpeningStillDisposesTheReturnedResource() {
        IXunitTest test = Current;
        CancellationToken runner = TestContext.Current.CancellationToken;
        TestContext.SetForTest(test, TestEngineStatus.Running, runner);
        using TestContext cancelled = Assert.IsType<TestContext>(TestContext.Current);
        Fixtures own = await StartedAsync();
        Atom<int> disposals = Atom(0);
        TaskCompletionSource opened = new(TaskCreationOptions.RunContinuationsAsynchronously);

        try {
            Task<Disposable> taking = own.OwnAsync(async token => {
                Assert.Equal(cancelled.CancellationToken, token);
                await opened.Task.WaitAsync(runner);
                return new Disposable(() => {
                    _ = disposals.Swap(static count => count + 1);
                    return ValueTask.CompletedTask;
                });
            }).AsTask();
            cancelled.CancelCurrentTest();
            opened.SetResult();
            await Assert.ThrowsAnyAsync<OperationCanceledException>(() => taking.WaitAsync(runner));
        } finally {
            await own.OnTestFinishedAsync(test);
        }

        Assert.Equal(1, disposals.Value);
    }

    [Fact]
    public async Task ConcurrentActionsCanRendezvousAndKeepTheirInputOrder() {
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        TaskCompletionSource laterCompleted = new(TaskCreationOptions.RunContinuationsAsynchronously);
        string[] order = await Fixtures.TogetherAsync(
            async () => {
                await laterCompleted.Task.WaitAsync(cancellation);
                return "first";
            },
            () => {
                laterCompleted.SetResult();
                return Task.FromResult("second");
            });

        Assert.Equal(["first", "second"], order);
    }

    [Fact]
    public async Task OpeningThatFinishesAfterTheTestReleasesItsDirectory() {
        Fixtures own = await StartedAsync();
        TaskCompletionSource<Fixture<DirectoryInfo>> opened = new(TaskCreationOptions.RunContinuationsAsynchronously);
        IXunitTest test = Current;
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        Task<DirectoryInfo> taking = own.TakeAsync(token => new ValueTask<Fixture<DirectoryInfo>>(opened.Task.WaitAsync(token))).AsTask();
        TestContext.SetForTest(test, TestEngineStatus.CleaningUp, cancellation, TestResultState.FromException(0, new FormatException()));
        using TestContext cleanup = Assert.IsType<TestContext>(TestContext.Current);
        await own.OnTestFinishedAsync(test);

        Fixture<DirectoryInfo> folder = await Fixtures.Folder.RunAsync(cancellation);
        try {
            opened.SetResult(folder with {
                Settle = result => IO.lift(() => Assert.Equal(TestResult.Failed, result)) >> folder.Settle(result),
            });
            await Assert.ThrowsAsync<InvalidOperationException>(() => taking.WaitAsync(cancellation));
            Assert.False(Directory.Exists(folder.Value.FullName));
        } finally {
            await folder.Settle(TestResult.Failed).RunAsync(CancellationToken.None);
        }
    }

    [Fact]
    public async Task ThrowingSettlementStillReleasesTheOlderFixture() {
        Fixtures own = await StartedAsync();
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

    [Fact]
    public async Task ASettlementThatCancelsItsOwnEffectStillReleasesOlderFixtures() {
        Fixtures own = await StartedAsync();
        string path = await own.PathAsync(nameof(ASettlementThatCancelsItsOwnEffectStillReleasesOlderFixtures));
        try {
            await File.WriteAllTextAsync(path, nameof(path), TestContext.Current.CancellationToken);
            await own.TakeAsync(IO.pure(new Fixture<Unit>(unit, static _ =>
                IO.lift(static environment => {
                    environment.Source.Cancel();
                    return unit;
                }) >> unitIO)));

            ErrorException cancelled = await Assert.ThrowsAnyAsync<ErrorException>(() => own.OnTestFinishedAsync(Current).AsTask());
            Assert.Equal(Errors.Cancelled.Code, cancelled.ToError().Code);
            Assert.False(File.Exists(path));
        } finally {
            await own.OnTestFinishedAsync(Current);
        }
    }

    [Fact]
    public void TemporaryFolderRejectsInvalidPrefixCharactersBeforeCreatingTheDirectory()
        => Assert.All("\0/\\:*?", static character => Assert.Throws<ArgumentException>("prefix", () => {
            using TemporaryFolder folder = new($"folder{character}prefix");
        }));

    [Fact]
    public void TemporaryFoldersWithTheSamePrefixAreIndependent() {
        const string Prefix = "模型-";
        using TemporaryFolder first = new(Prefix);
        using TemporaryFolder second = new(Prefix);
        Assert.StartsWith(Prefix, first.Root.Name, StringComparison.Ordinal);
        Assert.StartsWith(Prefix, second.Root.Name, StringComparison.Ordinal);

        string marker = Path.Join(second.FullName, nameof(second));
        File.WriteAllText(marker, nameof(second));
        first.Dispose();

        Assert.False(Path.Exists(first.FullName));
        Assert.Equal(nameof(second), File.ReadAllText(marker), StringComparer.Ordinal);
    }

    [Fact]
    public void AReplacementFileProducesADisposalFailureAndKeepsItsContents() {
        using TemporaryFolder folder = new();
        Directory.Delete(folder.FullName);
        File.WriteAllText(folder.FullName, nameof(folder));
        try {
            Assert.ThrowsAny<IOException>(folder.Dispose);
            Assert.Equal(nameof(folder), File.ReadAllText(folder.FullName), StringComparer.Ordinal);
        } finally {
            File.Delete(folder.FullName);
        }
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void DisposingAgainLeavesTheNewOwnerAtTheReleasedPath(bool removedBeforeDisposal) {
        using TemporaryFolder folder = new();
        string root = folder.FullName;
        DirectoryInfo nested = folder.Root.CreateSubdirectory("nested");
        File.WriteAllText(Path.Join(nested.FullName, "content"), "original");

        if (removedBeforeDisposal)
            Directory.Delete(root, recursive: true);

        folder.Dispose();
        Assert.False(Directory.Exists(root));

        Directory.CreateDirectory(root);
        try {
            string replacement = Path.Join(root, "content");
            File.WriteAllText(replacement, "replacement");
            folder.Dispose();
            Assert.Equal("replacement", File.ReadAllText(replacement), StringComparer.Ordinal);
        } finally {
            if (Directory.Exists(root))
                Directory.Delete(root, recursive: true);
        }
    }

    [Theory]
    [InlineData("")]
    [InlineData(".")]
    [InlineData("..")]
    [InlineData("nested/file.ext")]
    [InlineData("file\0.ext")]
    public Task InvalidFileNamesAreRejectedBeforeTakingAFolder(string fileName)
        => Assert.ThrowsAsync<ArgumentException>(nameof(fileName), () => new Fixtures().PathAsync(fileName).AsTask());

    [Fact]
    public async Task PathsWithTheSameNameAreIndependentAndReleasedAtTestEnd() {
        Fixtures own = await StartedAsync();
        string first;
        string second;
        try {
            const string FileName = "模型.3dm";
            first = await own.PathAsync(FileName);
            second = await own.PathAsync(FileName);
            Assert.Equal(FileName, Path.GetFileName(first), StringComparer.Ordinal);
            Assert.Equal(FileName, Path.GetFileName(second), StringComparer.Ordinal);
            CancellationToken cancellation = TestContext.Current.CancellationToken;
            await File.WriteAllTextAsync(first, nameof(first), cancellation);
            await File.WriteAllTextAsync(second, nameof(second), cancellation);
            Assert.Equal(nameof(first), await File.ReadAllTextAsync(first, cancellation), StringComparer.Ordinal);
            Assert.Equal(nameof(second), await File.ReadAllTextAsync(second, cancellation), StringComparer.Ordinal);
        } finally {
            await own.OnTestFinishedAsync(Current);
        }

        Assert.False(Directory.Exists(Path.GetDirectoryName(first)));
        Assert.False(Directory.Exists(Path.GetDirectoryName(second)));
    }
}
