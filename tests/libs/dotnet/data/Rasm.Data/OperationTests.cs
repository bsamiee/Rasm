using System.Globalization;
using System.Threading.Channels;
using System.Linq.Expressions;
using CsCheck;
using LinqToDB.Mapping;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Tests;

public sealed class OperationTests {
    private static readonly IO<Instant> s_now = IO.pure(Instant.FromUnixTimeSeconds(1));

    private sealed record Lot(int Number);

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
        Operation<int> fill = Cache.GetOrAdd("counts", 1, () => IO.lift(() => { invoked.SetResult(); return 1; }));
        Operation<int> plan = Operation.Apply(fill.Map<Func<Option<BlobMeta>, int>>(static value => _ => value), Blob.Head("image")).As();
        _ = Expect.FailedReason(store.Check(plan), DataReason.Unsupported);
        _ = await Expect.FailReasonAsync(store.Run(plan), DataReason.Unsupported);
        Assert.False(invoked.Task.IsCompleted);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task OneContendedAtomicChangeCanBeRetriedOnEitherSideOfAPureRead(bool first) {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new MemoryAddress(8).Open(s_now, new ExecutionPolicy(Retry: Some<Schedule>(Schedule.recurs(1)))).RunAsync(token);
        Atom<int> attempts = Atom(0);
        Operation<int> write = Operation.For<StoreInterpreter, int>(Replay.Atomic, (_, _) => attempts.SwapIO(static count => count + 1)
            .Map(attempt => attempt is 1 ? IO.fail<int>(Fault.Of(DataReason.Contended, first)) : IO.pure(attempt)));
        Operation<int> read = Operation.Pure(5).As();
        Operation<int> plan = first
            ? Operation.Apply(write.Map<Func<int, int>>(static x => y => x - y), read).As()
            : Operation.Apply(read.Map<Func<int, int>>(static x => y => y - x), write).As();
        Assert.Equal(-3, await store.Run(plan).RunAsync(token));
    }

    [Fact]
    public async Task PartialSuccessOutsideATransactionPreventsReplayOfANonIdempotentChange() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new MemoryAddress(8).Open(s_now, new ExecutionPolicy(Retry: Some<Schedule>(Schedule.recurs(2)))).RunAsync(token);
        Atom<int> applied = Atom(0);
        Operation<bool> first = Operation.For<StoreInterpreter, bool>(Replay.Atomic, (_, _) => applied.SwapIO(static count => count + 1).Map(static _ => IO.pure(value: true)));
        Operation<bool> second = Operation.For<StoreInterpreter, bool>(Replay.Atomic, (_, _) => IO.pure(IO.fail<bool>(Fault.Of(DataReason.Contended, 2))));
        Operation<bool> changes = Operation.Apply(first.Map<Func<bool, bool>>(static a => b => a && b), second).As();
        _ = await Expect.FailReasonAsync(store.Run(changes), DataReason.Contended);
        Assert.Equal(1, applied.Value);
    }

    [Fact]
    public async Task AFallibleIdempotentReadAfterACommittedChangePreventsReplayOfTheChange() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new MemoryAddress(8).Open(s_now, new ExecutionPolicy(Retry: Some<Schedule>(Schedule.recurs(2)))).RunAsync(token);
        Atom<int> applied = Atom(0);
        Operation<bool> change = Operation.For<StoreInterpreter, bool>(Replay.Atomic, (_, _) => applied.SwapIO(static count => count + 1).Map(static _ => IO.pure(value: true)));
        Operation<bool> read = Operation.For<StoreInterpreter, bool>(Replay.Idempotent, (_, _) => IO.pure(IO.fail<bool>(Fault.Of(DataReason.Contended, 2))));
        Operation<bool> plan = Operation.Apply(change.Map<Func<bool, bool>>(static a => b => a && b), read).As();
        _ = await Expect.FailReasonAsync(store.Run(plan), DataReason.Contended);
        Assert.Equal(1, applied.Value);
    }

    [Fact(Timeout = 15000)]
    public async Task AReloadPublishedDuringAnEditSurvivesTheEditorsOwnPublication() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new MemoryAddress(8).Open(s_now).RunAsync(token);
        Atom<Seq<(string Key, int Value)>> backing = Atom(Seq(("a", 0), ("b", 0)));
        Atom<int> reads = Atom(0);
        Channel<ChangeNotice> notices = Channel.CreateUnbounded<ChangeNotice>();
        ChangeNotice notice = new("rows", "a", ChangeKind.Upserted, None, Instant.FromUnixTimeSeconds(1));
        TaskCompletionSource reloaded = new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource<Seq<(string Key, int Value)>> stalled = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Operation<Seq<(string Key, int Value)>> read = Operation.For<StoreInterpreter, Seq<(string Key, int Value)>>(Replay.Idempotent, (_, _) => IO.pure(
            reads.SwapIO(static count => count + 1).Bind(count => count is 2
                ? IO.lift(() => reloaded.TrySetResult()).Bind(_ => IO.liftAsync(env => stalled.Task.WaitAsync(env.Token)))
                : backing.ValueIO)));
        Operation<Unit> write = Operation.For<StoreInterpreter, Unit>(Replay.Atomic, (_, _) => IO.pure(
            from stored in backing.SwapIO(static rows => rows.Map(static held => (held.Key, held.Value + 1)))
            from first in IO.lift(() => notices.Writer.TryWrite(notice))
            from second in IO.lift(() => notices.Writer.TryWrite(notice))
            from published in IO.liftAsync(() => reloaded.Task.ToUnit())
            select published));
        await using LiveView<(string Key, int Value)> view = await new LiveView<(string Key, int Value)>(store, read, static row => row.Key, _ => write, Seq(("a", 0), ("b", 0)))
            .Watching(Source.lift(notices))
            .RunAsync(token);

        await view.Apply(static row => (row.Key, row.Value + 1), "a").RunAsync(token);
        Assert.Equal(Seq(("a", 1), ("b", 1)), await view.Read.RunAsync(token));
    }

    [Fact]
    public async Task ACustomRetryPredicateCannotReplayAnAmbiguousWrite() {
        CancellationToken token = TestContext.Current.CancellationToken;
        ExecutionPolicy policy = new(Retry: Some<Schedule>(Schedule.recurs(1)), RetryWhen: Some<Func<Error, bool>>(static _ => true));
        await using Store store = await new MemoryAddress(8).Open(s_now, policy).RunAsync(token);
        Atom<int> attempts = Atom(0);
        Operation<int> change = Operation.For<StoreInterpreter, int>(Replay.Atomic, (_, _) => attempts.SwapIO(static value => value + 1)
            .Map(static attempt => IO.fail<int>(Fault.Of(DataReason.Unavailable, attempt))));
        _ = await Expect.FailReasonAsync(store.Run(change), DataReason.Unavailable);
        Assert.Equal(1, attempts.Value);
    }

    [Fact]
    public async Task ACustomRetryFindsALaterCauseAndStopsOnAnUnselectedTransientFailure() {
        CancellationToken token = TestContext.Current.CancellationToken;
        ExecutionPolicy policy = new(Retry: Some<Schedule>(Schedule.recurs(2)), RetryWhen: Some<Func<Error, bool>>(DataReason.TimedOut.IsCauseOf));
        await using Store store = await new MemoryAddress(8).Open(s_now, policy).RunAsync(token);
        Atom<int> attempts = Atom(0);
        Operation<int> read = Operation.For<StoreInterpreter, int>(Replay.Idempotent, (_, _) => attempts.SwapIO(static value => value + 1)
            .Map(static attempt => IO.fail<int>(attempt is 1
                ? Error.Many(Seq<Error>(Fault.Of(DataReason.Invalid, attempt), Fault.Of(DataReason.TimedOut, attempt)))
                : Fault.Of(DataReason.Unavailable, attempt))));
        _ = await Expect.FailReasonAsync(store.Run(read), DataReason.Unavailable);
        Assert.Equal(2, attempts.Value);
    }

    [Fact]
    public void AFilterNestedFarDeeperThanTheCallStackLowersEveryNegationAroundItsComparison() {
        int depth = 1 << 17;
        Filter<Lot> nested = Enumerable.Range(0, depth).Aggregate(Filter.Compare(static (Lot row) => row.Number, 7), static (filter, _) => !filter);
        Expression body = nested.Predicate(new MappingSchema()).ThrowIfFail().Body;
        Expression innermost = Enumerable.Range(0, depth).Aggregate(body, static (held, _) => Assert.IsType<UnaryExpression>(held) is { NodeType: ExpressionType.Not } negation
            ? negation.Operand
            : held);
        Assert.Equal(ExpressionType.Equal, innermost.NodeType);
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
