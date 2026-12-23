using System.Globalization;
using System.Linq.Expressions;
using CsCheck;
using LinqToDB.Mapping;
using NodaTime;
using Rasm.Storage.Caching;
using Rasm.Storage.Documents;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Storage.Watching;
using Rasm.Testing;
using Rasm.Traversals;
using Xunit;

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.Storage.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class OperationTests(Fixtures fixtures) {
    private sealed record Lot(int Number);

    private static readonly IO<Instant> s_now = IO.pure(Instant.FromUnixTimeSeconds(1));

    [Fact]
    public void OrdinalIgnoreCasePagingUsesOneOrderingAcrossTheCursorAndLimit()
        => Gen.Int[0, 32].Select(Gen.Int[1, 8], Gen.Bool).Sample((cursor, limit, upper) => {
            string[] rows = ["b00", .. Enumerable.Range(0, 32).Reverse()
                .Select(i => string.Create(CultureInfo.InvariantCulture, $"{(int.IsEvenInteger(i) == upper ? "A" : "a")}{i:D2}"))];
            Page page = new("A", string.Create(CultureInfo.InvariantCulture, $"a{cursor:D2}"), limit);
            Assert.Equal(Enumerable.Range(0, rows.Length - 1).Skip(cursor + 1).Take(limit), page.Over(rows, static key => key, StringComparison.OrdinalIgnoreCase)
                .Map(static key => int.Parse(key.AsSpan(1), CultureInfo.InvariantCulture)));
        });

    [Fact]
    public async Task AnUnsupportedLastOperationPreventsTheFirstFactoryFromRunning() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new MemoryAddress(8).Open(s_now).RunAsync(token);
        TaskCompletionSource invoked = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Operation<int> fill = Cache.Entry<int, int>("counts", 1).GetOrAdd(() => IO.lift(() => { invoked.SetResult(); return 1; }));
        Operation<int> plan = Operation.Apply(fill.Map<Func<Option<BlobMeta>, int>>(static value => _ => value), Blob.Head("image")).As();
        _ = Expect.FailedReason(store.Check(plan), StorageReason.Unsupported);
        _ = await Expect.FailReasonAsync(store.Run(plan), StorageReason.Unsupported);
        Assert.False(invoked.Task.IsCompleted);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task OneContendedAtomicChangeCanBeRetriedOnEitherSideOfAPureRead(bool first) {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new MemoryAddress(8).Open(s_now, new ExecutionPolicy(Retry: Some<Schedule>(Schedule.recurs(1)))).RunAsync(token);
        Atom<int> attempts = Atom(0);
        Operation<int> write = Operation.For<StoreInterpreter, int>(Replay.Atomic, (_, _) => Execution.Direct(attempts.SwapIO(static count => count + 1)
            .Bind(attempt => attempt is 1 ? IO.fail<int>(new StorageFailure(WriteDisposition.NotStarted, first, Fault.Of(StorageReason.Contended, first))) : IO.pure(attempt))));
        Operation<int> read = Operation.Pure(5).As();
        Operation<int> plan = first
            ? Operation.Apply(write.Map<Func<int, int>>(static x => y => x - y), read).As()
            : Operation.Apply(read.Map<Func<int, int>>(static x => y => y - x), write).As();
        Assert.Equal(-3, await store.Run(plan).RunAsync(token));
    }

    [Theory]
    [InlineData(Replay.Atomic)]
    [InlineData(Replay.Idempotent)]
    [InlineData(Replay.Once)]
    public async Task AFallibleSiblingCannotReplayACommittedChange(Replay replay) {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new MemoryAddress(8).Open(s_now, new ExecutionPolicy(Retry: Some<Schedule>(Schedule.recurs(2)))).RunAsync(token);
        Atom<int> applied = Atom(0);
        Operation<bool> change = Operation.For<StoreInterpreter, bool>(Replay.Atomic, (_, _) => Execution.Direct(applied.SwapIO(static count => count + 1).Map(static _ => true), static value => value));
        Operation<bool> read = Operation.For<StoreInterpreter, bool>(replay, (_, _) => Execution.Direct(IO.fail<bool>(Fault.Of(StorageReason.Contended, 2))));
        Operation<bool> plan = Operation.Apply(change.Map<Func<bool, bool>>(static a => b => a && b), read).As();
        _ = await Expect.FailReasonAsync(store.Run(plan), StorageReason.Contended);
        Assert.Equal(1, applied.Value);
    }

    [Fact(Timeout = 15000)]
    public async Task AnEditReloadsAllCommittedRowsAndAnOlderWatchReadCannotRevertThem() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FolderAddress address = new(FolderPath.From(folder.FullName).ThrowIfFail());
        await using Store store = await address.Open(s_now).RunAsync(token);
        const string Collection = "rows";
        StoreCodec<int> codec = new StoreCodec<int>.MsgPack();
        Operation<Seq<Stored<Unit>>> list = Document.List(Collection);
        _ = await store.Run(Seq("a", "b").Traverse(key => new DocumentSet<int>(Collection, codec, WriteVersion: 1).Put(key, 0)).As()).RunAsync(token);
        ChangeNotice notice = new(Collection, "a", ChangeKind.Upserted, None, Instant.FromUnixTimeSeconds(1));
        TaskCompletionSource captured = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource<Unit> resume = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource<ChangeNotice> nextNotice = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource staleSettled = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource sourceIdle = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource releasing = new(TaskCreationOptions.RunContinuationsAsynchronously);
        using SemaphoreSlim released = new(initialCount: 0, maxCount: 1);
        Atom<int> reads = Atom(0);
        IO<Unit> idle = IO.liftAsync(static env => Task.Delay(Timeout.InfiniteTimeSpan, TimeProvider.System, env.Token).ToUnit());
        IO<Seq<Stored<Unit>>> read =
            from rows in store.Run(list)
            from number in reads.SwapIO(static count => count + 1)
            from resumed in number switch {
                1 => IO.lift(captured.SetResult) >> IO.liftAsync(env => resume.Task.WaitAsync(env.Token)),
                3 => IO.lift(staleSettled.SetResult) >> idle,
                _ => unitIO,
            }
            select rows;
        await using LiveView<Stored<Unit>> view = new(store, read, static row => row.Key,
            row => new DocumentSet<int>(Collection, codec, WriteVersion: row.SchemaVersion).Put(row.Key, 1).Map(static _ => unit),
            await store.Run(list).RunAsync(token));
        IO<Unit> tail = (IO.lift(sourceIdle.SetResult) >> idle)
            .Ensuring(IO.lift(releasing.SetResult) >> IO.liftAsync(env => released.WaitAsync(env.Token).ToUnit()));
        Source<ChangeNotice> next = new(SourceT.liftIO<IO, ChangeNotice>(IO.liftAsync(env => nextNotice.Task.WaitAsync(env.Token))));
        Source<ChangeNotice> end = new(SourceT.liftIO<IO, Unit>(tail).Bind(static _ => SourceT.empty<IO, ChangeNotice>()));
        await using WatchSubscription subscription = await WatchSubscription.FromSource(Collection, None, IO.pure(Source.pure(notice).Combine(next).Combine(end)))
            .RunAsync(token);
        Task stopping;
        try {
            _ = await view.Start(subscription).RunAsync(token);
            await captured.Task.WaitAsync(token);

            _ = await store.Run(new DocumentSet<int>(Collection, codec, WriteVersion: 3).Put("b", 2)).RunAsync(token);
            await view.Apply(static row => row with { SchemaVersion = 2 }, "a").RunAsync(token);
            Seq<Stored<Unit>> refreshed = await view.Read.RunAsync(token);
            resume.SetResult(unit);
            nextNotice.SetResult(notice);
            await staleSettled.Task.WaitAsync(token);
            await sourceIdle.Task.WaitAsync(token);
            Assert.Equal(Seq(("a", Some(2)), ("b", Some(3))), refreshed.Map(static row => (row.Key, row.SchemaVersion)));
            Assert.Equal(refreshed, await view.Read.RunAsync(token));

            stopping = view.DisposeAsync().AsTask();
            await releasing.Task.WaitAsync(token);
            Assert.False(stopping.IsCompleted);
        } finally {
            _ = released.Release();
        }

        await stopping.WaitAsync(token);
    }

    [Fact]
    public async Task ACustomRetryPredicateCannotReplayAnAmbiguousWrite() {
        CancellationToken token = TestContext.Current.CancellationToken;
        ExecutionPolicy policy = new(Retry: Some<Schedule>(Schedule.recurs(1)), RetryWhen: Some<Func<Error, bool>>(static _ => true));
        await using Store store = await new MemoryAddress(8).Open(s_now, policy).RunAsync(token);
        Atom<int> attempts = Atom(0);
        Operation<int> change = Operation.For<StoreInterpreter, int>(Replay.Atomic, (_, _) => Execution.Direct(attempts.SwapIO(static value => value + 1)
            .Bind(static attempt => IO.fail<int>(new StorageFailure(WriteDisposition.Unknown, attempt, Fault.Of(StorageReason.Unavailable, attempt))))));
        _ = await Expect.FailReasonAsync(store.Run(change), StorageReason.Unavailable);
        Assert.Equal(1, attempts.Value);
    }

    [Fact]
    public async Task ACustomRetryFindsALaterCauseAndStopsOnAnUnselectedTransientFailure() {
        CancellationToken token = TestContext.Current.CancellationToken;
        ExecutionPolicy policy = new(Retry: Some<Schedule>(Schedule.recurs(2)), RetryWhen: Some(StorageReason.TimedOut.IsCauseOf));
        await using Store store = await new MemoryAddress(8).Open(s_now, policy).RunAsync(token);
        Atom<int> attempts = Atom(0);
        Operation<int> read = Operation.For<StoreInterpreter, int>(Replay.Idempotent, (_, _) => Execution.Direct(attempts.SwapIO(static value => value + 1)
            .Bind(static attempt => IO.fail<int>(attempt is 1
                ? Error.Many(Seq<Error>(Fault.Of(StorageReason.Invalid, attempt), Fault.Of(StorageReason.TimedOut, attempt)))
                : Fault.Of(StorageReason.Unavailable, attempt)))));
        _ = await Expect.FailReasonAsync(store.Run(read), StorageReason.Unavailable);
        Assert.Equal(2, attempts.Value);
    }

    [Fact]
    public void ADeepFilterPreservesTheComparisonAndTheParityOfItsNegations() {
        const int Depth = (1 << 17) + 1;
        Filter<Lot> nested = Enumerable.Range(0, Depth).Aggregate(Filter.Compare(static (Lot row) => row.Number, 7), static (filter, _) => !filter);
        Expression<Func<Lot, bool>> predicate = nested.Predicate(new MappingSchema()).ThrowIfFail();
        (bool negated, Expression leaf) = Enumerable.Range(0, Depth).Aggregate(
            (Negated: false, Leaf: predicate.Body),
            static (held, _) => held.Leaf is UnaryExpression { NodeType: ExpressionType.Not, Operand: var inner } ? (!held.Negated, inner) : held);
        Func<Lot, bool> matches = predicate.Update(negated ? Expression.Not(leaf) : leaf, predicate.Parameters).Compile();
        Assert.False(matches(new Lot(7)));
        Assert.True(matches(new Lot(8)));
    }

    [Theory]
    [InlineData(ChangeKind.Channel, true)]
    [InlineData(ChangeKind.Invalidated, true)]
    [InlineData(ChangeKind.Renamed, false)]
    [InlineData(ChangeKind.Deleted, false)]
    [InlineData(ChangeKind.Upserted, false)]
    public void OnlyChannelWideNoticesCrossAnOrdinalPrefixBoundary(ChangeKind kind, bool broadcast) {
        ChangeNotice notice = new("drafts", "ABC", kind, None, Instant.FromUnixTimeSeconds(1));
        Assert.True(notice.Matches("AB"));
        Assert.True(notice.Matches(None));
        Assert.Equal(broadcast, notice.Matches("ab"));
    }
}
