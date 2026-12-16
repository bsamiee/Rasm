using CsCheck;
using Microsoft.Data.Sqlite;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Data.Remote;
using Rasm.Data.Tests.Contracts;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Sqlite.Tests;

public sealed class RemoteSearchTests(Fixtures fixtures) : SearchTests("unicode61") {
    protected override async ValueTask<StoreAddress> AddressAsync(StoreSchema schema) {
        RemoteCatalog catalog = RemoteCatalog.Empty.WithType(new StoreCodec<Sheet>.MsgPack()).WithType(new StoreCodec<Point>.MsgPack()).WithType(new StoreCodec<Passage>.MsgPack());
        return await Wire.ServeAsync(fixtures, new SqliteAddress(Schema: schema), Now, catalog);
    }
}

public sealed class SqliteSearchTests(Fixtures fixtures) : SearchTests("unicode61") {
    protected override ValueTask<StoreAddress> AddressAsync(StoreSchema schema) => ValueTask.FromResult<StoreAddress>(new SqliteAddress(Schema: schema));

    [Fact]
    public async Task InspectionFindsMissingExternalContentAndRebuildingRestoresOnlyLiveHits() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FilePath path = FilePath.From(await fixtures.PathAsync("search.db")).ThrowIfFail();
        SqliteAddress database = new(path, Sheets);
        await using (Store seed = await database.Open(Now).RunAsync(token)) {
            _ = await seed.Run(Tables.Write<Sheet>(WriteMode.Insert, [new(1, "oak", "tree"), new(2, "oak", "wood")])).RunAsync(token);
            _ = await seed.Run(Tables.Delete(Filter.Compare(static (Sheet row) => row.Id, 2))).RunAsync(token);
        }

        await using (SqliteConnection db = new(new SqliteConnectionStringBuilder { DataSource = path.To(), Pooling = false }.ConnectionString)) {
            await db.OpenAsync(token);
            await using SqliteCommand erase = new("INSERT INTO words(words) VALUES('delete-all')", db);
            _ = await erase.ExecuteNonQueryAsync(token);
        }

        await using Store store = await database.Open(Now).RunAsync(token);
        Seq<MaintenanceStep> findings = await store.Run(Maintenance.Run(MaintenanceMode.Inspect, new Retention())).RunAsync(token);
        Assert.Contains(findings, static step => step is MaintenanceStep.Finding { Subject: "words", Remedy.IsSome: true });
        SearchMode.Lexical oak = new(SearchQuery.Parse("oak").ThrowIfFail());
        Assert.Empty(await store.Run(SearchIndex.Query<Sheet>(oak, 2)).RunAsync(token));
        _ = await store.Run(SearchIndex.Rebuild<Sheet>()).RunAsync(token);
        Assert.Equal(1, Assert.Single(await store.Run(SearchIndex.Query<Sheet>(oak, 2)).RunAsync(token)).Value.Id);
    }

    [Theory]
    [InlineData(VectorIndexKind.Hnsw)]
    [InlineData(VectorIndexKind.IvfFlat)]
    public Task BinaryQuantizationRefusesEveryIncompleteByteBeforeOpeningTheIndex(VectorIndexKind kind)
        => Gen.Int[1, 16].Select(Gen.Int[1, 7]).SampleAsync(async (bytes, remainder) => {
            SqliteAddress address = new(Schema: Points(kind, VectorQuantization.Bit, 8 * bytes + remainder));
            _ = await Expect.FailReasonAsync(address.Open(Now), DataReason.Invalid);
        }, iter: 12);

    [Fact]
    public async Task ReplacingAVectorRemovesItsOldNeighborAndDeletingTheReplacementLeavesNoGhost() {
        CancellationToken token = TestContext.Current.CancellationToken;
        await using Store store = await new SqliteAddress(Schema: Points(VectorIndexKind.IvfFlat, VectorQuantization.Float32, 2)).Open(Now).RunAsync(token);
        _ = await store.Run(Tables.Write<Point>(WriteMode.Insert, [new(1, Visible: true, new float[] { 0, 0 }), new(2, Visible: true, new float[] { 1, 0 })])).RunAsync(token);
        _ = await store.Run(Tables.Write<Point>(WriteMode.Upsert, [new(1, Visible: true, new float[] { 3, 4 })])).RunAsync(token);
        _ = await store.Run(Tables.Delete(Filter.Compare(static (Point row) => row.Id, 2))).RunAsync(token);
        SearchMode.Vector origin = new(new float[2]);
        Hit<Point> hit = Assert.Single(await store.Run(SearchIndex.Query<Point>(origin, 2)).RunAsync(token));
        Assert.Equal(1, hit.Value.Id);
        Assert.Equal(1d / 6d, hit.Score, 10);
    }
}
