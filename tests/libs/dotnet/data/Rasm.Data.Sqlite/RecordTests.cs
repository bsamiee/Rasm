using CsCheck;
using LinqToDB.Mapping;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Data.Remote;
using Rasm.Data.Tests.Contracts;
using Rasm.Testing;
using Xunit;

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.Data.Sqlite.Tests;

public sealed class SqliteDocumentTests(Fixtures fixtures) : DocumentTests {
    protected override async ValueTask<StoreAddress> AddressAsync()
        => new SqliteAddress(FilePath.From(Path.Join((await fixtures.TakeAsync(Fixtures.Folder)).FullName, "drafts.db")).ThrowIfFail());
}

public sealed class SqliteValueTests : ValueTests {
    protected override ValueTask<StoreAddress> AddressAsync() => ValueTask.FromResult<StoreAddress>(new SqliteAddress());
}

public sealed record Position(int Book, int Lot, int Quantity, Option<int> Price);
public sealed record Movement(int Delta);

public abstract class RecordTests {
    protected static IO<Instant> Now { get; } = IO.pure(Instant.FromUnixTimeSeconds(1));
    protected static SqliteAddress Database { get; } = new(Schema: StoreSchema.Empty.Entity<Position>(static map => map
        .HasAttribute(new TableAttribute("positions") { IsColumnAttributeRequired = false })
        .HasPrimaryKey(static row => row.Book, 0).HasPrimaryKey(static row => row.Lot, 1)));

    protected abstract ValueTask<StoreAddress> AddressAsync();

    [Fact]
    public async Task UpsertKeepsOnlyTheLastChangeForEachWholeCompositeKey() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        await Gen.Select(Gen.Int[0, 2], Gen.Int[0, 3], Gen.Int).Array[4, 48].SampleAsync(async changes => {
            Seq<Position> input = toSeq(changes.Select(static item => new Position(item.Item1, item.Item2, item.Item3, None)));
            Position[] expected = input.AsEnumerable().GroupBy(static row => (row.Book, row.Lot)).Select(static group => group.Last())
                .OrderBy(static row => row.Book).ThenByDescending(static row => row.Lot).ToArray();
            Op<long> clear = Tables.Delete(Filter.Compare(static (Position row) => row.Book, 0, CompareOp.Ge));
            _ = await store.Run(clear).RunAsync(token);
            long affected = await store.Run(Tables.Write(WriteMode.Upsert, input)).RunAsync(token);
            Seq<Position> actual = await store.Run(Tables.Select<Position>(order: [
                (ColumnRef.Of(static (Position row) => row.Book), SortOrder.Ascending),
                (ColumnRef.Of(static (Position row) => row.Lot), SortOrder.Descending),
            ])).RunAsync(token);
            Assert.Equal(expected.Length, affected);
            Assert.Equal(expected, actual.ToArray());
        }, iter: 24, threads: 1);
    }

    [Fact]
    public async Task AnUpdateHonorsNestedPredicatesAndClearsOnlyTheSelectedOptionalField() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        Seq<Position> rows = [new(1, 1, 5, 10), new(1, 2, 3, 20), new(2, 1, 5, 30), new(2, 2, -1, None), new(3, 1, 7, 40)];
        _ = await store.Run(Tables.Write(WriteMode.Insert, rows)).RunAsync(token);
        Filter<Position> test = Filter.In<Position, int>(static row => row.Book, [1, 2])
            & (Filter.Compare(static (Position row) => row.Quantity, 4, CompareOp.Gt) | Filter.IsNull(ColumnRef.Of(static (Position row) => row.Price)))
            & !Filter.Compare(static (Position row) => row.Book, 1);
        long affected = await store.Run(Tables.Update(test, [
            FieldUpdate.Clear(static (Position row) => row.Price), FieldUpdate.Set(static (Position row) => row.Quantity, 0),
        ])).RunAsync(token);

        Assert.Equal(2, affected);
        Seq<Position> actual = await store.Run(Tables.Select<Position>()).RunAsync(token);
        Assert.Equal(rows.Map(static row => row.Book == 2 ? row with { Price = None, Quantity = 0 } : row).ToHashSet(), actual.ToHashSet());
    }

    [Fact]
    public async Task ARejectedLastWriteRollsBackTheWholeScopeIncludingTheEventLog() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync();
        await using Store store = await address.Open(Now).RunAsync(token);
        StreamKey stream = new(Guid.NewGuid());
        Op<StreamReceipt> append = Events.Append<Movement>(stream, [new(2)], new Precondition.Absent());
        Op<long> insert = Tables.Write<Position>(WriteMode.Insert, [new(1, 2, 3, None)]);
        Op<long> transaction = (append, insert, insert).Apply(static (_, first, second) => first + second).As().In(new Scope.WriteTransaction());

        _ = await Expect.FailReasonAsync(store.Run(transaction), DataReason.Taken);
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
        Seq<RecordedEvent<Movement>> page = await store.Run(Events.Read<Movement>(account, tags, cursor.LastSequence, 2)).RunAsync(token);
        Assert.Equal(Seq((3L, 5), (4L, 4)), page.Map(static item => (item.Version, item.Data.Delta)));
        RecordedEvent<Movement> last = Assert.Single(await store.Run(Events.Read<Movement>(account, tags, page[^1].Sequence)).RunAsync(token));
        Assert.Equal((5L, end.LastSequence, 3), (last.Version, last.Sequence, last.Data.Delta));
    }
}

public sealed class SqliteRecordTests : RecordTests {
    protected override ValueTask<StoreAddress> AddressAsync() => ValueTask.FromResult<StoreAddress>(Database);
}

public sealed class RemoteRecordTests(Fixtures fixtures) : RecordTests {
    protected override async ValueTask<StoreAddress> AddressAsync() {
        Store target = await fixtures.TakeAsync(Database.Open(Now).Map(static store => new Fixture<Store>(store, _ => IO.liftVAsync(async _ => {
            await store.DisposeAsync().ConfigureAwait(false);
            return unit;
        }))));
        RemoteCatalog catalog = RemoteCatalog.Empty.WithType(new StoreCodec<Position>.MsgPack()).WithType(new StoreCodec<Movement>.MsgPack());
        return await fixtures.TakeAsync(Wire.Serve(target, catalog));
    }

    [Fact]
    public async Task EitherMissingCatalogEntryAndAllDelegateBasedOperationsFailLocally() {
        CancellationToken token = TestContext.Current.CancellationToken;
        RemoteAddress endpoint = Assert.IsType<RemoteAddress>(await AddressAsync());
        RemoteCatalog clientOnly = RemoteCatalog.Empty.WithType(new StoreCodec<Movement>.MsgPack()).WithType(new StoreCodec<string>.MsgPack());
        TaskCompletionSource post = new(TaskCreationOptions.RunContinuationsAsynchronously);
        RemoteAddress client = endpoint with { Catalog = clientOnly };
        await using Store remote = await client.Open(Now).RunAsync(token);
        _ = Expect.FailedReason(remote.Check(Tables.Select<Position>()), DataReason.Unsupported);
        _ = Expect.FailedReason(remote.Check(Tables.Select<string>()), DataReason.Unsupported);
        _ = Expect.FailedReason(remote.Check(Op.Transaction(_ => IO.lift(() => { post.SetResult(); return unit; }))), DataReason.Unsupported);
        _ = Expect.FailedReason(remote.Check(Tables.Query(static _ => Array.Empty<int>().AsQueryable())), DataReason.Unsupported);
        Assert.False(post.Task.IsCompleted);
    }
}
