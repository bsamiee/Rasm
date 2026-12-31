using CsCheck;
using LinqToDB.Mapping;
using NodaTime;
using Npgsql;
using Rasm.Databases.Postgres;
using Rasm.Storage.Records;
using Rasm.Testing;
using Xunit;

namespace Rasm.Databases.Tests.Postgres;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<PostgresFixture>]
public sealed class SearchTests(PostgresCluster cluster) {
    private sealed record PageText(int Id, string Title, string Body);
    private sealed record Point(int Id, ReadOnlyMemory<float> Embedding);
    private sealed record Passage(int Id, string Body, ReadOnlyMemory<float> Embedding);

    private static readonly IO<Instant> s_now = IO.pure(Instant.FromUtc(2026, 1, 1, 0, 0));

    [Fact]
    public async Task CosineSearchRanksEligibleRowsByAngleRegardlessOfQueryMagnitude() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string _, PostgresAddress address) = await cluster.DatabaseAsync(token, Points(VectorIndexKind.Hnsw));
        await using Store store = await address.Open(s_now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        Seq<Point> points = toSeq(Enumerable.Range(-8, 17).Select(static i => new Point(i, new float[] { 4, i })));
        _ = await store.Run(Tables.Write(WriteMode.Insert, points)).RunAsync(token);
        Filter<Point> eligible = Filter.Of(static (Point p) => p.Id >= 0);
        await Gen.Int[-16, -1].Select(Gen.Int[1, 1000], Gen.Int[2, 6]).SampleAsync(async (slope, scale, limit) => {
            double direction = Math.Atan2(slope, 4);
            Seq<Hit<Point>> hits = await store.Run(SearchIndex.Query<Point>(new SearchRequest(Nearest: new ReadOnlyMemory<float>([4 * scale, slope * scale])), limit, eligible)).RunAsync(token);
            (int Id, double Angle)[] expected = [
                .. points.Where(static point => point.Id >= 0)
                    .Select(point => (point.Id, Angle: Math.Abs(Math.Atan2(point.Id, 4) - direction))).OrderBy(static row => row.Angle).Take(limit),
            ];
            Assert.Equal(expected.Select(static row => row.Id), hits.Select(static hit => hit.Value.Id));
            Assert.All(expected, (row, index) => Assert.Equal(Math.Cos(row.Angle), hits[index].Score, 1e-6));
        }, iter: 20, threads: 1);
    }

    public static TheoryData<VectorMetric, int[], double[]> Distances
        => new() {
            { VectorMetric.InnerProduct, [1, 2, 3], [3d, 1d, -1d] },
            { VectorMetric.L2, [2, 3, 1], [1d, 1d / 3, 1d / (1 + Math.Sqrt(20))] },
        };

    [Theory]
    [MemberData(nameof(Distances))]
    public async Task TheIndexMetricChangesBothRankAndScore(VectorMetric metric, int[] order, double[] scores) {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string _, PostgresAddress address) = await cluster.DatabaseAsync(token, Points(VectorIndexKind.Hnsw, metric));
        await using Store store = await address.Open(s_now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        _ = await store.Run(Tables.Write(WriteMode.Insert, Seq(
            new Point(1, new float[] { 3, 4 }), new Point(2, new float[] { 1, 0 }), new Point(3, new float[] { -1, 0 })))).RunAsync(token);
        Seq<Hit<Point>> hits = await store.Run(SearchIndex.Query<Point>(new SearchRequest(Nearest: new ReadOnlyMemory<float>([1, 0])), order.Length)).RunAsync(token);
        Assert.Equal(order, hits.Select(static hit => hit.Value.Id));
        Assert.All(hits, (hit, i) => Assert.Equal(scores[i], hit.Score, 1e-6));
    }

    [Fact]
    public async Task AQueryWithAnExtraDimensionIsRejectedBeforeSearchingAnEmptyIndex() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string _, PostgresAddress address) = await cluster.DatabaseAsync(token, Points(VectorIndexKind.Hnsw));
        await using Store store = await address.Open(s_now).RunAsync(token);
        _ = Expect.FailedReason(store.Check(SearchIndex.Query<Point>(new SearchRequest(Nearest: new ReadOnlyMemory<float>([1, 0, 0])), 1)), StorageReason.Invalid);
    }

    [Theory]
    [InlineData(HybridFusion.MinMax)]
    [InlineData(HybridFusion.MaxScore)]
    [InlineData(HybridFusion.ReciprocalRank)]
    public async Task HybridScoresKeepTheVectorContributionWhenOnlyOnePassageContainsThePhrase(HybridFusion fusion) {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreSchema schema = StoreSchema.Empty.Entity(static map => map
            .HasAttribute(new TableAttribute("passages") { IsColumnAttributeRequired = false }).HasPrimaryKey(static p => p.Id), [
                new SchemaSpec<Passage>.Bm25("body_words", [(ColumnRef.Of(static (Passage p) => p.Body), 1d)], "english"),
                new SchemaSpec<Passage>.Vector("meaning", ColumnRef.Of(static (Passage p) => p.Embedding), 2, VectorMetric.Cosine,
                    VectorIndexKind.Hnsw, VectorQuantization.Float32),
            ]);
        (string _, PostgresAddress address) = await cluster.DatabaseAsync(token, schema);
        await using Store store = await address.Open(s_now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        _ = await store.Run(Tables.Write(WriteMode.Insert, Seq(
            new Passage(1, "river rock", new float[] { 3, 4 }),
            new Passage(2, "pebble", new float[] { 1, 0 }),
            new Passage(3, "rain", new float[] { -1, 0 })))).RunAsync(token);
        SearchQuery phrase = SearchQuery.Parse("\"river rock\"").ThrowIfFail();
        await Gen.Int[1, 99].SampleAsync(async percent => {
            double weight = percent / 100d;
            SearchRequest query = new(phrase, new ReadOnlyMemory<float>([1, 0])) { VectorWeight = weight, Fusion = fusion };
            Seq<Hit<Passage>> hits = await store.Run(SearchIndex.Query<Passage>(query, 3)).RunAsync(token);
            double[] scores = fusion switch {
                HybridFusion.ReciprocalRank => [(1 - weight) / 61 + weight / 62, weight / 61, weight / 63],
                HybridFusion.MinMax => [1 - weight + weight * 4 / 5, weight, 0],
                HybridFusion.MaxScore => [1 - weight + weight * 3 / 5, weight, -weight],
            };
            Assert.Equal(Enumerable.Range(1, scores.Length).OrderByDescending(id => scores[id - 1]), hits.Select(static hit => hit.Value.Id));
            Assert.All(hits, hit => Assert.Equal(scores[hit.Value.Id - 1], hit.Score, 1e-6));
        }, iter: 20, threads: 1);
    }

    [Fact]
    public async Task ARebuildSizesTheIndexFromTheUnanalyzedBulkLoadWithoutTriggeringAnotherRebuild() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.DatabaseAsync(token, Points(VectorIndexKind.IvfFlat));
        await using Store store = await address.Open(s_now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand load = db.CreateCommand("""
            ALTER TABLE points SET (autovacuum_enabled = false);
            INSERT INTO points ("Id", "Embedding")
            SELECT i, ARRAY[cos(i), sin(i)]::vector FROM generate_series(1, 8000) i;
            """);
        _ = await load.ExecuteNonQueryAsync(token);
        Seq<MaintenanceStep> findings = await store.Run(new Maintenance().Run(inspect: true)).RunAsync(token);
        Assert.Contains(findings.OfType<MaintenanceStep.Finding>(), static finding => finding.Subject is "points" && finding.Remedy.IsSome);
        _ = await store.Run(SearchIndex.Rebuild<Point>()).RunAsync(token);
        await using NpgsqlCommand lists = db.CreateCommand("""
            SELECT option_value::int FROM pg_class, LATERAL pg_options_to_table(reloptions)
            WHERE oid = 'directions'::regclass AND option_name = 'lists'
            """);
        Assert.Equal(8, await lists.ExecuteScalarAsync(token));
        Assert.Empty(await store.Run(StoreSchema.Reconcile(SchemaMode.PlanOnly)).RunAsync(token));
    }

    [Fact]
    public async Task PhrasesUseTheIndexLanguageAndExclusionsApplyAcrossAllFields() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreSchema schema = StoreSchema.Empty.Entity(static map => map
            .HasAttribute(new TableAttribute("pages") { IsColumnAttributeRequired = false }).HasPrimaryKey(static p => p.Id), [
                new SchemaSpec<PageText>.Bm25("words", [(ColumnRef.Of(static (PageText p) => p.Title), 2d), (ColumnRef.Of(static (PageText p) => p.Body), 1d)], "english"),
            ]);
        (string direct, PostgresAddress address) = await cluster.DatabaseAsync(token, schema);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        string? database = new NpgsqlConnectionStringBuilder(direct).Database;
        await using NpgsqlCommand language = db.CreateCommand($"ALTER DATABASE {database} SET default_text_search_config = 'pg_catalog.simple'");
        _ = await language.ExecuteNonQueryAsync(token);
        await using Store store = await address.Open(s_now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        _ = await store.Run(Tables.Write(WriteMode.Insert, Seq(
            new PageText(1, "Valley", "rivers carve rock"),
            new PageText(2, "Stones", "rivers carve rock"),
            new PageText(3, "Valley", "rivers slowly carve rock"),
            new PageText(4, "Rivers carve", "stone"),
            new PageText(5, "River", "carves rock")))).RunAsync(token);
        SearchQuery phrase = SearchQuery.Parse("\"river carves\" -stone").ThrowIfFail();
        Seq<Hit<PageText>> hits = await store.Run(SearchIndex.Query<PageText>(new SearchRequest(phrase), 5)).RunAsync(token);
        Assert.Equal(1, Assert.Single(hits).Value.Id);
    }

    private static StoreSchema Points(VectorIndexKind index, VectorMetric metric = VectorMetric.Cosine)
        => StoreSchema.Empty.Entity(static map => map.HasAttribute(new TableAttribute("points") { IsColumnAttributeRequired = false }).HasPrimaryKey(static p => p.Id),
            [new SchemaSpec<Point>.Vector("directions", ColumnRef.Of(static (Point p) => p.Embedding), 2, metric, index, VectorQuantization.Float32)]);
}
