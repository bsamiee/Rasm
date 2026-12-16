using CsCheck;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Tests;

public sealed class OperationTests {
    [Fact]
    public void OrdinalIgnoreCasePagingUsesOneOrderingAcrossTheCursorAndLimit()
        => Gen.Select(Gen.Int[1, 24], Gen.Int[1, 5], Gen.Bool).Sample((cursor, limit, upper) => {
            string[] rows = Enumerable.Range(0, 32).Reverse().Select(i => $"{((i % 2 == 0) == upper ? "A" : "a")}{i:D2}").Prepend("b00").ToArray();
            Page page = new("A", $"a{cursor:D2}", limit);
            Assert.Equal(Enumerable.Range(cursor + 1, limit), page.Over(rows, static key => key, StringComparison.OrdinalIgnoreCase)
                .Map(static key => int.Parse(key.AsSpan(1), System.Globalization.CultureInfo.InvariantCulture)));
        });

    [Fact]
    public async Task AnUnsupportedLastOperationPreventsTheFirstFactoryFromRunning() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new MemoryAddress(8).Open(IO.pure(Instant.FromUnixTimeSeconds(1))).RunAsync(token);
        TaskCompletionSource invoked = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Op<int> fill = Cache.GetOrAdd("counts", 1, () => IO.lift(() => { invoked.SetResult(); return 1; }));
        Op<int> plan = (fill, Blob.Head("image")).Apply(static (value, _) => value).As();
        _ = Expect.FailedReason(store.Check(plan), DataReason.Unsupported);
        _ = await Expect.FailReasonAsync(store.Run(plan), DataReason.Unsupported);
        Assert.False(invoked.Task.IsCompleted);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task OneContendedAtomicChangeCanBeRetriedOnEitherSideOfAPureRead(bool first) {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new MemoryAddress(8).Open(IO.pure(Instant.FromUnixTimeSeconds(1)), new ExecutionPolicy(Retry: Schedule.recurs(1))).RunAsync(token);
        TaskCompletionSource firstAttempt = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Op<int> write = Op.For<StoreInterpreter, int>(false, (_, _) => IO.lift(() => firstAttempt.TrySetResult()
            ? IO.fail<int>(Fault.Of(DataReason.Contended, first))
            : IO.pure(2)));
        Op<int> read = Op.Pure(5).As();
        Op<int> plan = first ? (write, read).Apply(static (x, y) => x - y).As() : (read, write).Apply(static (x, y) => y - x).As();
        Assert.Equal(-3, await store.Run(plan).RunAsync(token));
    }

    [Fact]
    public async Task PartialSuccessOutsideATransactionPreventsReplayOfANonIdempotentChange() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new MemoryAddress(8).Open(IO.pure(Instant.FromUnixTimeSeconds(1)), new ExecutionPolicy(Retry: Schedule.recurs(2))).RunAsync(token);
        TaskCompletionSource applied = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Op<bool> first = Op.For<StoreInterpreter, bool>(false, (_, _) => IO.lift(() => {
            applied.SetResult();
            return IO.pure(true);
        }));
        Op<bool> second = Op.For<StoreInterpreter, bool>(false, (_, _) => IO.pure(IO.fail<bool>(Fault.Of(DataReason.Contended, 2))));
        Op<bool> changes = (first, second).Apply(static (a, b) => a && b).As();
        _ = await Expect.FailReasonAsync(store.Run(changes), DataReason.Contended);
        Assert.True(applied.Task.IsCompletedSuccessfully);
    }

    [Theory]
    [InlineData(ChangeKind.Channel, true)]
    [InlineData(ChangeKind.Invalidated, true)]
    [InlineData(ChangeKind.Renamed, false)]
    [InlineData(ChangeKind.Deleted, false)]
    [InlineData(ChangeKind.Upserted, false)]
    public void OnlyChannelWideNoticesCrossAnOrdinalPrefixBoundary(ChangeKind kind, bool broadcast)
        => Assert.Equal(broadcast, new ChangeNotice("drafts", "ABC", kind, None, Instant.FromUnixTimeSeconds(1)).Matches("ab"));
}
