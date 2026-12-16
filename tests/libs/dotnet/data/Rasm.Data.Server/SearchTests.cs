using CsCheck;
using LinqToDB.Mapping;
using Npgsql;
using Rasm.Data.Records;
using Xunit;

namespace Rasm.Data.Server.Tests;

[Collection(typeof(PostgresCollection))]
public sealed class SearchTests(PostgresCluster cluster) {
    public sealed record PageText(int Id, string Title, string Body);
    public sealed record Point(int Id, ReadOnlyMemory<float> Embedding);

    private static StoreSchema Points(VectorIndexKind index)
        => StoreSchema.Empty.Entity<Point>(map => map.HasAttribute(new TableAttribute("points") { IsColumnAttributeRequired = false }).HasPrimaryKey(p => p.Id),
            [new SchemaSpec<Point>.Vector("directions", ColumnRef.Of((Point p) => p.Embedding), 2, VectorMetric.Cosine, index, VectorQuantization.Float32)]);

    [Fact]
    public async Task CosineSearchRanksEligibleRowsByAngleRegardlessOfQueryMagnitude() {
        CancellationToken token = TestContext.Current.CancellationToken;
        var (_, address) = await cluster.DatabaseAsync(token, Points(VectorIndexKind.Hnsw));
        await using Store store = await address.Open(PostgresCluster.Now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        Seq<Point> points = toSeq(Enumerable.Range(-8, 17).Select(i => new Point(i, new float[] { 4, i })));
        _ = await store.Run(Tables.Write(WriteMode.Insert, points)).RunAsync(token);
        Filter<Point> eligible = Filter.Compare((Point p) => p.Id, 0, CompareOp.Ge);
        await Gen.Select(Gen.Int[-16, -1], Gen.Int[1, 1000], Gen.Int[2, 6]).SampleAsync(async (slope, scale, limit) => {
            double direction = Math.Atan2(slope, 4);
            var hits = await store.Run(SearchIndex.Query<Point>(new SearchMode.Vector(new float[] { 4 * scale, slope * scale }), limit, eligible)).RunAsync(token);
            var expected = points.Where(static point => point.Id >= 0)
                .Select(point => (point.Id, Angle: Math.Abs(Math.Atan2(point.Id, 4) - direction))).OrderBy(static row => row.Angle).Take(limit).ToArray();
            Assert.Equal(expected.Select(static row => row.Id), hits.Select(static hit => hit.Value.Id));
            Assert.All(expected, (row, index) => Assert.Equal(Math.Cos(row.Angle), hits[index].Score, 1e-6));
        }, iter: 20, threads: 1);
    }

    [Fact]
    public async Task ARebuildSizesTheIndexFromTheUnanalyzedBulkLoadWithoutTriggeringAnotherRebuild() {
        CancellationToken token = TestContext.Current.CancellationToken;
        var (direct, address) = await cluster.DatabaseAsync(token, Points(VectorIndexKind.IvfFlat));
        await using Store store = await address.Open(PostgresCluster.Now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand load = db.CreateCommand("""
            ALTER TABLE points SET (autovacuum_enabled = false);
            INSERT INTO points ("Id", "Embedding")
            SELECT i, ARRAY[cos(i), sin(i)]::vector FROM generate_series(1, 8000) i;
            """);
        _ = await load.ExecuteNonQueryAsync(token);
        var findings = await store.Run(Maintenance.Run(MaintenanceMode.Inspect, new Retention())).RunAsync(token);
        Assert.Contains(findings, static step => step is MaintenanceStep.Finding finding
            && finding.Remedy.Exists(static sql => sql.StartsWith("ANALYZE", StringComparison.OrdinalIgnoreCase) && sql.Contains("points", StringComparison.Ordinal)));
        _ = await store.Run(SearchIndex.Rebuild<Point>()).RunAsync(token);
        await using NpgsqlCommand lists = db.CreateCommand("""
            SELECT option_value::int FROM pg_class, LATERAL pg_options_to_table(reloptions)
            WHERE oid = 'directions'::regclass AND option_name = 'lists'
            """);
        Assert.Equal(8, await lists.ExecuteScalarAsync(token));
        Assert.DoesNotContain(await store.Run(StoreSchema.Reconcile(SchemaMode.PlanOnly)).RunAsync(token),
            static step => step.ObjectName.Contains("directions", StringComparison.Ordinal));
    }

    [Fact]
    public async Task PhrasesUseTheIndexLanguageAndExclusionsApplyAcrossAllFields() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreSchema schema = StoreSchema.Empty.Entity<PageText>(map => map
            .HasAttribute(new TableAttribute("pages") { IsColumnAttributeRequired = false }).HasPrimaryKey(p => p.Id), [
                new SchemaSpec<PageText>.Bm25("words", [(ColumnRef.Of((PageText p) => p.Title), 2d), (ColumnRef.Of((PageText p) => p.Body), 1d)], "english"),
            ]);
        var (direct, address) = await cluster.DatabaseAsync(token, schema);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand language = db.CreateCommand($"ALTER DATABASE {db.Database} SET default_text_search_config = 'pg_catalog.simple'");
        _ = await language.ExecuteNonQueryAsync(token);
        await using Store store = await address.Open(PostgresCluster.Now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        _ = await store.Run(Tables.Write(WriteMode.Insert, Seq(
            new PageText(1, "Valley", "rivers carve rock"),
            new PageText(2, "Stones", "rivers carve rock"),
            new PageText(3, "Valley", "rivers slowly carve rock"),
            new PageText(4, "Rivers carve", "stone"),
            new PageText(5, "River", "carves rock")))).RunAsync(token);
        SearchQuery phrase = SearchQuery.Parse("\"river carves\" -stone").ThrowIfFail();
        var hits = await store.Run(SearchIndex.Query<PageText>(new SearchMode.Lexical(phrase), 5)).RunAsync(token);
        Assert.Equal(1, Assert.Single(hits).Value.Id);
    }
}
