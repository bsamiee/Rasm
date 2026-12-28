using CsCheck;
using LinqToDB;
using LinqToDB.Mapping;
using NodaTime;
using Rasm.Storage.Records;
using Rasm.Testing;
using Xunit;

namespace Rasm.Storage.Tests.Contracts;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed record Position(int Book, int Lot, int Quantity, Option<int> Price);
public sealed record Movement(int Delta);

// --- [TESTS] ---------------------------------------------------------------------------

public abstract class RecordTests {
    protected static IO<Instant> Now { get; } = IO.pure(Instant.FromUnixTimeSeconds(1));
    protected static StoreSchema Schema { get; } = StoreSchema.Empty.Entity<Position>(static map => map
        .HasAttribute(new TableAttribute("positions") { IsColumnAttributeRequired = false })
        .HasPrimaryKey(static row => row.Book, 0).HasPrimaryKey(static row => row.Lot, 1));

    protected abstract ValueTask<StoreAddress> AddressAsync();

    [Fact]
    public async Task TwoWritersAtOneStreamVersionCanCommitOnlyOneWholeAppend() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        StreamKey stream = new(Guid.NewGuid());
        Operation<StreamReceipt> Append(int sign) => Events.Append<Movement>(stream, [new(sign), new(2 * sign)], new Precondition.AtVersion(0));
        int winner;
        StreamReceipt receipt;
        await using (Store left = await address.Open(Now).RunAsync(token))
        await using (Store right = await address.Open(Now).RunAsync(token)) {
            Fin<StreamReceipt>[] results = await Fixtures.TogetherAsync(
                () => Expect.RunSafeAsync(left.Run(Append(-1))),
                () => Expect.RunSafeAsync(right.Run(Append(1))));
            _ = Expect.FailedReason(Assert.Single(results, static result => result.IsFail), StorageReason.Conflict);
            receipt = Assert.Single(results, static result => result.IsSucc).ThrowIfFail();
            winner = results[0].IsSucc ? -1 : 1;
        }

        await using Store reopened = await address.Open(Now).RunAsync(token);
        Seq<RecordedEvent<Movement>> history = await reopened.Run(Events.Read<Movement>(stream)).RunAsync(token);
        Assert.Equal(Seq((1L, winner), (2L, 2 * winner)), history.Map(static item => (item.Version, item.Data.Delta)));
        Assert.Equal(new StreamReceipt(stream, 2, history[^1].Sequence), receipt);
    }

    [Fact]
    public async Task UpsertKeepsTheLastChangeForEachCompositeKeyAcrossSuccessiveBatches() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        await Gen.Int[0, 2].Select(Gen.Int[0, 3], Gen.Int).Array[4, 48].SampleAsync(async changes => {
            Seq<Position> rows = toSeq(changes.Select(static item => new Position(item.Item1, item.Item2, item.Item3, None)));
            Position replacement = rows[0] with { Quantity = ~rows[0].Quantity, Price = 19 };
            Seq<Position> batch = rows.Add(replacement);
            Position[] expected = [.. batch.AsEnumerable().GroupBy(static row => (row.Book, row.Lot)).Select(static group => group.Last())
                .OrderBy(static row => row.Book).ThenByDescending(static row => row.Lot)];
            _ = await store.Run(Tables.Delete(new Filter<Position>.All([]))).RunAsync(token);
            _ = await store.Run(Tables.Write(WriteMode.Insert, Seq(rows[0]))).RunAsync(token);
            long affected = await store.Run(Tables.Write(WriteMode.Upsert, batch)).RunAsync(token);
            Seq<Position> actual = await store.Run(Tables.Select(new RowQuery<Position>(Order: [
                RowSort.Asc(static (Position row) => row.Book, Sql.NullsPosition.None),
                RowSort.Desc(static (Position row) => row.Lot, Sql.NullsPosition.None),
            ]))).RunAsync(token);
            Assert.Equal(expected.Length, affected);
            Assert.Equal(expected, actual.ToArray());
        }, iter: 16, threads: 1);
    }

    [Fact]
    public async Task MergeInsertsMissingLotsAndReplacesOnlyTheMatchingBook() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        _ = await store.Run(Tables.Write<Position>(WriteMode.Insert, [new(1, 3, 1, 7), new(2, 3, 2, 9)])).RunAsync(token);
        _ = await store.Run(Tables.Write<Position>(WriteMode.Merge, [new(1, 3, -3, None), new(1, 4, 8, 11)])).RunAsync(token);
        Seq<Position> top = await store.Run(Tables.Select(new RowQuery<Position>(Order: [RowSort.Desc(static (Position row) => row.Quantity, Sql.NullsPosition.None)], Limit: 2))).RunAsync(token);
        Assert.Equal(Seq(new Position(1, 4, 8, 11), new Position(2, 3, 2, 9)), top);
        Assert.Equal(new Position(1, 3, -3, None), Assert.Single(await store.Run(Tables.Select(new RowQuery<Position>(Where: Filter.Compare(static (Position row) => row.Quantity, 0, CompareOp.Lt)))).RunAsync(token)));
    }

    [Fact]
    public async Task AnUpdateCannotRecreateADeletedLotOrTouchAnotherBookWithTheSameLotNumber() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        Seq<Position> original = [new(1, 1, 4, 3), new(1, 2, 5, 3), new(2, 1, 6, 3)];
        _ = await store.Run(Tables.Write(WriteMode.BulkCopy, original)).RunAsync(token);
        _ = await store.Run(Tables.Write(WriteMode.Delete, [original[0]])).RunAsync(token);
        Seq<Position> stale = original.Take(2).Map(static row => row with { Quantity = row.Quantity * 2 });

        Assert.Equal(1L, await store.Run(Tables.Write(WriteMode.Update, stale)).RunAsync(token));
        Seq<Position> live = await store.Run(Tables.Select(new RowQuery<Position>(Order: [RowSort.Asc(static (Position row) => row.Book, Sql.NullsPosition.None)]))).RunAsync(token);
        Assert.Equal(Seq(stale[1], original[2]), live);
    }

    [Fact]
    public async Task AnUpdateHonorsNestedPredicatesAndClearsOnlyTheSelectedOptionalField() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        Seq<Position> rows = [new(1, 1, 5, 10), new(1, 2, 3, 20), new(2, 1, 5, 30), new(2, 2, -1, None), new(3, 1, 7, 40), new(2, 3, 4, 50)];
        _ = await store.Run(Tables.Write(WriteMode.Insert, rows)).RunAsync(token);
        Filter<Position> test = Filter.In<Position, int>(static row => row.Book, [1, 2])
            & (Filter.Compare(static (Position row) => row.Quantity, 4, CompareOp.Gt) | Filter.IsNull(static (Position row) => row.Price))
            & !Filter.Compare(static (Position row) => row.Book, 1);
        long affected = await store.Run(Tables.Update(test, [
            FieldUpdate.Clear(static (Position row) => row.Price), FieldUpdate.Set(static (Position row) => row.Quantity, 0),
        ])).RunAsync(token);

        Assert.Equal(2, affected);
        Seq<Position> actual = await store.Run(Tables.Select<Position>()).RunAsync(token);
        Position[] expected = [rows[0], rows[1], new(2, 1, 0, None), new(2, 2, 0, None), rows[4], rows[5]];
        Assert.Equal(expected.OrderBy(static row => (row.Book, row.Lot)), actual.AsEnumerable().OrderBy(static row => (row.Book, row.Lot)));
    }

    [Fact]
    public async Task EmptyDisjunctionsAndMembershipListsCannotEraseTheTable() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        _ = await store.Run(Tables.Write<Position>(WriteMode.Insert, [new(1, 1, 5, None)])).RunAsync(token);
        Filter<Position> none = new Filter<Position>.Any([]) | Filter.In<Position, int>(static row => row.Lot, []);
        Assert.Equal(0L, await store.Run(Tables.Delete(none)).RunAsync(token));
        Assert.Equal(1L, await store.Run(Tables.Delete(new Filter<Position>.All([]))).RunAsync(token));
        Assert.Empty(await store.Run(Tables.Select<Position>()).RunAsync(token));
    }

    [Fact]
    public async Task ARejectedLastWriteRollsBackTheWholeScopeIncludingTheEventLog() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        StreamKey stream = new(Guid.NewGuid());
        Operation<StreamReceipt> append = Events.Append<Movement>(stream, [new(2)], new Precondition.Absent());
        Operation<long> insert = Tables.Write<Position>(WriteMode.Insert, [new(1, 2, 3, None)]);
        Operation<long> transaction = Operation.Apply(Operation.Apply(append.Map<Func<long, Func<long, long>>>(static _ => first => second => first + second), insert), insert)
            .As().In(new Scope.WriteTransaction());

        _ = await Expect.FailReasonAsync(store.Run(transaction), StorageReason.Taken);
        Assert.Empty(await store.Run(Tables.Select<Position>()).RunAsync(token));
        Assert.Empty(await store.Run(Events.Read<Movement>(stream)).RunAsync(token));
    }

    [Fact]
    public async Task EventPagingUsesTheGlobalCursorAndRequiresEveryTagBeforeApplyingTheLimit() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        StreamKey account = new(Guid.NewGuid());
        Seq<(string Kind, string Value)> tags = [("book", "1"), ("side", "debit")];
        _ = await store.Run(Events.Append<Movement>(account, [new(9)], tags: tags)).RunAsync(token);
        StreamReceipt cursor = await store.Run(Events.Append<Movement>(new StreamKey(Guid.NewGuid()), [new(8), new(7)], tags: tags)).RunAsync(token);
        _ = await store.Run(Events.Append<Movement>(account, [new(6)], tags: [tags[0]])).RunAsync(token);
        StreamReceipt end = await store.Run(Events.Append<Movement>(account, [new(5), new(4), new(3)], new Precondition.AtVersion(2), tags.Add(tags[0]))).RunAsync(token);
        EventPage<Movement> page = await store.Run(Events.ReadPage<Movement>(2, account, tags, cursor.LastSequence)).RunAsync(token);
        Assert.Equal(Seq((3L, 5), (4L, 4)), page.Events.Map(static item => (item.Version, item.Data.Delta)));
        EventPage<Movement> next = await store.Run(Events.ReadPage<Movement>(2, account, tags, page.NextSequence)).RunAsync(token);
        RecordedEvent<Movement> last = Assert.Single(next.Events);
        Assert.Equal((5L, end.LastSequence, 3), (last.Version, last.Sequence, last.Data.Delta));
        Assert.Equal(tags.AsEnumerable().Order(), last.Tags.AsEnumerable().Order());
    }

    public static TheoryData<Precondition, StorageReason> RejectedAppends
        => new() {
            { new Precondition.Absent(), StorageReason.Taken },
            { new Precondition.AtVersion(0), StorageReason.Conflict },
            { new Precondition.AtVersion(2), StorageReason.Conflict },
            { new Precondition.Matching(Revision.From("1").ThrowIfFail()), StorageReason.Unsupported },
        };

    [Theory]
    [MemberData(nameof(RejectedAppends), DisableDiscoveryEnumeration = true)]
    public async Task ARefusedAppendLeavesTheExpectedVersionAndItsTagIndexAvailable(Precondition when, StorageReason reason) {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        StreamKey stream = new(Guid.NewGuid());
        _ = await store.Run(Events.Append<Movement>(stream, [new(2)])).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(Events.Append<Movement>(stream, [new(3), new(5)], when, [("side", "debit")])), reason);
        _ = await store.Run(Events.Append<Movement>(stream, [new(-2)], new Precondition.AtVersion(1))).RunAsync(token);
        Seq<RecordedEvent<Movement>> log = await store.Run(Events.Read<Movement>(stream)).RunAsync(token);
        Assert.Equal(Seq((1L, 2), (2L, -2)), log.Map(static row => (row.Version, row.Data.Delta)));
        Assert.Empty(await store.Run(Events.Read<Movement>(stream, [("side", "debit")])).RunAsync(token));
    }
}
