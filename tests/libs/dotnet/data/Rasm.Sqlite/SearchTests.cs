using CsCheck;
using LinqToDB.Data;
using Microsoft.Data.Sqlite;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Remote;
using Rasm.Storage.Serialization;
using Rasm.Storage.Tests.Contracts;
using Rasm.Testing;
using Xunit;

namespace Rasm.Sqlite.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RemoteSearchTests(Fixtures fixtures) : SearchTests("unicode61", VectorIndexKind.DiskAnn, VectorQuantization.Int8, async schema =>
    await Wire.ServeAsync(fixtures, new SqliteAddress(Schema: schema), StoreTests.FixedTime,
        RemoteCatalog.Empty.WithType("sheet", new StoreCodec<Sheet>.MsgPack())
            .Bind(static catalog => catalog.WithType("point", new StoreCodec<Point>.MsgPack()))
            .Bind(static catalog => catalog.WithType("passage", new StoreCodec<Passage>.MsgPack())).ThrowIfFail()));

public sealed class SqliteSearchTests(Fixtures fixtures) : SearchTests("unicode61", VectorIndexKind.DiskAnn, VectorQuantization.Int8,
    static schema => ValueTask.FromResult<StoreAddress>(new SqliteAddress(Schema: schema))) {
    private sealed record Label(string? Code, string Body);
    private sealed record Memo(int Id, string Body, string Title);

    [Fact]
    public async Task InspectionFindsMissingExternalContentAndRebuildingRestoresOnlyLiveHits() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FilePath path = await fixtures.DatabaseAsync("search.db");
        SqliteAddress database = new(path, Sheets);
        await using (Store seed = await database.Open(StoreTests.FixedTime).RunAsync(token)) {
            _ = await seed.Run(Tables.Write<Sheet>(WriteMode.Insert, [new(1, "oak", "tree"), new(2, "oak", "wood")])).RunAsync(token);
            _ = await seed.Run(Tables.Delete(Filter.Of(static (Sheet row) => row.Id == 2))).RunAsync(token);
        }

        await using (SqliteConnection db = path.Connection()) {
            await db.OpenAsync(token);
            await using SqliteCommand erase = new("INSERT INTO words(words) VALUES('delete-all')", db);
            _ = await erase.ExecuteNonQueryAsync(token);
        }

        await using Store store = await database.Open(StoreTests.FixedTime).RunAsync(token);
        Seq<MaintenanceStep> findings = await store.Run(new Maintenance().Run(inspect: true)).RunAsync(token);
        Assert.Contains(findings, static step => step is MaintenanceStep.Finding { Subject: "words", Remedy.IsSome: true });
        SearchRequest oak = new(SearchQuery.Parse("oak").ThrowIfFail());
        Assert.Empty(await store.Run(SearchIndex.Query<Sheet>(oak, 2)).RunAsync(token));
        _ = await store.Run(SearchIndex.Rebuild<Sheet>()).RunAsync(token);
        Assert.Equal(1, Assert.Single(await store.Run(SearchIndex.Query<Sheet>(oak, 2)).RunAsync(token)).Value.Id);

        await using SqliteConnection external = path.Connection();
        await external.OpenAsync(token);
        await using SqliteCommand remove = new("DROP TRIGGER words_ai; DROP TABLE words", external);
        _ = await remove.ExecuteNonQueryAsync(token);
        Seq<SchemaStep> plan = await store.Run(StoreSchema.Reconcile(SchemaMode.PlanOnly)).RunAsync(token);
        Assert.Contains(plan, static step => step is SchemaStep.Create { ObjectName: "words" });
        Assert.Contains(plan, static step => step is SchemaStep.Create { ObjectName: "words_ai" });
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        Assert.Equal(1, Assert.Single(await store.Run(SearchIndex.Query<Sheet>(oak, 2)).RunAsync(token)).Value.Id);

        _ = await store.Run(Tables.Write<Sheet>(WriteMode.Insert, [new(3, "oak", "timber")])).RunAsync(token);
        Assert.Equal([1, 3], (await store.Run(SearchIndex.Query<Sheet>(oak, 2)).RunAsync(token)).AsEnumerable().Select(static hit => hit.Value.Id).Order());
    }

    [Fact]
    public async Task IndexingExistingTextKeysPreservesRowIdsAndRequiresKeys() {
        FilePath path = await fixtures.DatabaseAsync("labels.db");
        static StoreSchema Labels(Seq<SchemaSpec<Label>> specs) => StoreSchema.Empty.Table("labels", static row => row.Code, specs);

        Operation<long[]> identities = SqliteAddress.Session(static db => IO.liftAsync(env =>
            db.QueryToArrayAsync<long>("SELECT rowid FROM labels ORDER BY rowid", env.Token)));
        long[] before;
        await using (Store seed = await new SqliteAddress(path, Labels([])).Open(StoreTests.FixedTime).RunTestAsync()) {
            _ = await seed.Run(Tables.Write<Label>(WriteMode.Insert, [new("gone", "wood"), new("kept", "oak")])).RunTestAsync();
            _ = await seed.Run(Tables.Delete(Filter.Of(static (Label row) => row.Code == "gone"))).RunTestAsync();
            before = await seed.Run(identities).RunTestAsync();
        }

        StoreSchema indexed = Labels([new SchemaSpec<Label>.Bm25("label_words", [(ColumnRef.Of(static (Label row) => row.Body), 1d)], "unicode61")]);
        await using Store store = await new SqliteAddress(path, indexed).Open(StoreTests.FixedTime).RunTestAsync();
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)).RunTestAsync();
        Assert.Equal(before, await store.Run(identities).RunTestAsync());
        _ = await Expect.FailReasonAsync(store.Run(Tables.Write<Label>(WriteMode.Insert, [new(Code: null, "oak")])), StorageReason.Invalid);
        Assert.Equal(new Label("kept", "oak"), Assert.Single(await store.Run(Tables.Select<Label>()).RunTestAsync()));
    }

    [Fact]
    public async Task ChangingTheSourceOfAGeneratedIndexedColumnReindexesTheRow() {
        StoreSchema memos = StoreSchema.Empty.Table("memos", static row => row.Id, [
            new SchemaSpec<Memo>.Stored("lowered", ColumnRef.Of(static (Memo row) => row.Title), "lower(Body)"),
            new SchemaSpec<Memo>.Bm25("memo_words", [(ColumnRef.Of(static (Memo row) => row.Title), 1d)], "unicode61"),
        ]);
        await using Store store = await OpenAsync(memos);
        _ = await store.Run(Tables.Write<Memo>(WriteMode.Insert, [new(1, "Oak", "")])).RunTestAsync();
        _ = await store.Run(Tables.Write<Memo>(WriteMode.Upsert, [new(1, "Elm", "")])).RunTestAsync();
        SearchRequest elm = new(SearchQuery.Parse("elm").ThrowIfFail());
        SearchRequest oak = new(SearchQuery.Parse("oak").ThrowIfFail());
        Assert.Equal(1, Assert.Single(await store.Run(SearchIndex.Query<Memo>(elm, 2)).RunTestAsync()).Value.Id);
        Assert.Empty(await store.Run(SearchIndex.Query<Memo>(oak, 2)).RunTestAsync());
    }

    [Theory]
    [InlineData(VectorIndexKind.DiskAnn)]
    [InlineData(VectorIndexKind.Flat)]
    public Task BinaryQuantizationRefusesEveryIncompleteByteBeforeOpeningTheIndex(VectorIndexKind kind)
        => Gen.Int[1, 16].Select(Gen.Int[1, 7]).SampleAsync(async (bytes, remainder) => {
            SqliteAddress address = new(Schema: Points(kind, VectorQuantization.Bit, 8 * bytes + remainder));
            _ = await Expect.FailReasonAsync(address.Open(StoreTests.FixedTime), StorageReason.Invalid);
        }, iter: 12);

    [Fact]
    public async Task ReplacingAVectorRemovesItsOldNeighborAndDeletingTheReplacementLeavesNoGhost() {
        await using Store store = await OpenAsync(Points(VectorIndexKind.Flat, VectorQuantization.Float32, dimensions: 2));
        _ = await store.Run(Tables.Write<Point>(WriteMode.Insert, [new(1, Visible: true, new float[] { 0, 0 }), new(2, Visible: true, new float[] { 1, 0 })])).RunTestAsync();
        _ = await store.Run(Tables.Write<Point>(WriteMode.Upsert, [new(1, Visible: true, new float[] { 3, 4 })])).RunTestAsync();
        _ = await store.Run(Tables.Delete(Filter.Of(static (Point row) => row.Id == 2))).RunTestAsync();
        SearchRequest origin = new(Nearest: new ReadOnlyMemory<float>(new float[2]));
        Hit<Point> hit = Assert.Single(await store.Run(SearchIndex.Query<Point>(origin, 2)).RunTestAsync());
        Assert.Equal(1, hit.Value.Id);
        Assert.Equal(1d / 6d, hit.Score, 10);
    }
}
