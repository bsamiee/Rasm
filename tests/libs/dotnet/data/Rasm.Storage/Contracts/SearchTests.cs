using LinqToDB.Mapping;
using NodaTime;
using Rasm.Storage.Records;
using Rasm.Testing;
using Xunit;

namespace Rasm.Storage.Tests.Contracts;

// --- [TESTS] ---------------------------------------------------------------------------

public abstract class SearchTests(string tokenizer, VectorIndexKind index, VectorQuantization quantization) {
    internal sealed record Sheet(int Id, string Title, string Body);
    internal sealed record Point(int Id, bool Visible, ReadOnlyMemory<float> Coordinates);
    internal sealed record Passage(int Id, string Body, ReadOnlyMemory<float> Embedding);

    protected static IO<Instant> Now { get; } = IO.pure(Instant.FromUnixTimeSeconds(1));
    protected StoreSchema Sheets { get; } = StoreSchema.Empty.Entity(static map => map
        .HasAttribute(new TableAttribute("sheets") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id),
        [new SchemaSpec<Sheet>.Bm25("words", [(ColumnRef.Of(static (Sheet row) => row.Title), 8d), (ColumnRef.Of(static (Sheet row) => row.Body), 1d)], tokenizer)]);

    private StoreSchema Passages { get; } = StoreSchema.Empty.Entity(static map => map
        .HasAttribute(new TableAttribute("passages") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id), [
            new SchemaSpec<Passage>.Bm25("text_index", [(ColumnRef.Of(static (Passage row) => row.Body), 1d)], tokenizer),
            new SchemaSpec<Passage>.Vector("meaning", ColumnRef.Of(static (Passage row) => row.Embedding), 2, VectorMetric.L2,
                index, quantization),
        ]);

    protected static StoreSchema Points(VectorIndexKind kind, VectorQuantization quantization, int dimensions)
        => StoreSchema.Empty.Entity(static map => map.HasAttribute(new TableAttribute("points") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id),
            [new SchemaSpec<Point>.Vector("neighbors", ColumnRef.Of(static (Point row) => row.Coordinates), dimensions, VectorMetric.L2, kind, quantization)]);

    protected abstract ValueTask<StoreAddress> AddressAsync(StoreSchema schema);

    [Fact]
    public async Task WeightedPhraseSearchExcludesNegatedTermsAndHighlightsTheOriginalUtf16Slice() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync(Sheets);
        await using Store store = await address.Open(Now).RunAsync(token);
        Seq<Sheet> rows = [
            new(1, "plain", "red oak"),
            new(2, "📐 Red Oak", "plain"),
            new(3, "red oak", "obsolete"),
            new(4, "red old oak", "plain"),
        ];
        _ = await store.Run(Tables.Write(WriteMode.Insert, rows)).RunAsync(token);
        SearchRequest query = new(SearchQuery.Parse("\"red oak\" -obsolete").ThrowIfFail());
        Seq<Hit<Sheet>> hits = await store.Run(SearchIndex.Query<Sheet>(query, 4)).RunAsync(token);
        Assert.Equal(Seq(2, 1), hits.Map(static hit => hit.Value.Id));
        Assert.True(hits[0].Score > hits[1].Score);
        System.Range span = Assert.Single(Assert.Single(hits[0].Highlights, static field => string.Equals(field.Field, nameof(Sheet.Title), StringComparison.Ordinal)).Spans);
        Assert.Equal("Red Oak", hits[0].Value.Title[span]);
        const string Original = "📐 cafe\u0301 \U00010428";
        SearchQuery unicode = SearchQuery.Parse("\"café \U00010400\"").ThrowIfFail();
        Assert.Equal("cafe\u0301 \U00010428", Original[Assert.Single(unicode.Highlight(Original))]);
    }

    [Fact]
    public async Task APersianRowIsFoundHoweverAKeyboardWritesItAndOnlyWhereEveryWordStands() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync(Sheets);
        await using Store store = await address.Open(Now).RunAsync(token);
        _ = await store.Run(Tables.Write<Sheet>(WriteMode.Insert, [
            new(1, "کتاب\u200Cخانه\u0654 م\u064Fدیر", "۱۴۰۵"), new(2, "کتاب مدیر", "۱۴۰۴"), new(3, "خانه", "۱۴۰۵"),
        ])).RunAsync(token);
        SearchRequest typed = new(SearchQuery.Parse("\u0643تاب خانه مد\u064Aر ١٤٠٥").ThrowIfFail());
        Hit<Sheet> hit = Assert.Single(await store.Run(SearchIndex.Query<Sheet>(typed, 3)).RunAsync(token));
        Assert.Equal(1, hit.Value.Id);
        Assert.Equal(["کتاب", "خانه\u0654", "م\u064Fدیر"], hit.Highlights.Bind(static field => field.Spans.Map(span => (field.Field, Span: span)))
            .Filter(static found => string.Equals(found.Field, nameof(Sheet.Title), StringComparison.Ordinal)).Map(found => hit.Value.Title[found.Span]));
    }

    [Fact]
    public async Task AFilteredNearestNeighborCanLieBeyondEveryUnfilteredCandidate() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync(Points(index, quantization, dimensions: 8));
        await using Store store = await address.Open(Now).RunAsync(token);
        Seq<Point> points = toSeq(Enumerable.Range(1, 64).Select(static id => new Point(id, id >= 60, new float[] { id, 0, 0, 0, 0, 0, 0, 0 })));
        _ = await store.Run(Tables.Write(WriteMode.Insert, points)).RunAsync(token);
        Filter<Point> visible = Filter.Compare(static (Point point) => point.Visible, value: true);
        SearchRequest origin = new(Nearest: new ReadOnlyMemory<float>(new float[8]));
        Seq<Hit<Point>> nearest = await store.Run(SearchIndex.Query(origin, 2, Some(visible))).RunAsync(token);
        Assert.Equal(Seq(60, 61), nearest.Map(static hit => hit.Value.Id));
        Assert.Equal(1d / 61d, nearest[0].Score, 10);
    }

    [Fact]
    public async Task AFieldAliasAndAnExplicitFilterBothRestrictHitsBeforeRanking() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync(Sheets);
        await using Store store = await address.Open(Now).RunAsync(token);
        _ = await store.Run(Tables.Write<Sheet>(WriteMode.Insert, [
            new(1, "notes", "oak oak oak"), new(2, "index", "oak oak"), new(3, "notes", "oak"),
        ])).RunAsync(token);
        SearchGrammar grammar = new(FieldAliases: HashMap(("section", nameof(Sheet.Title))));
        SearchRequest mode = new(SearchQuery.Parse("oak SECTION:notes", grammar).ThrowIfFail());
        Filter<Sheet> eligible = Filter.Compare(static (Sheet row) => row.Id, 1, CompareOp.Gt);
        Assert.Equal(3, Assert.Single(await store.Run(SearchIndex.Query<Sheet>(mode, 1, eligible)).RunAsync(token)).Value.Id);
    }

    [Theory]
    [InlineData(HybridFusion.ReciprocalRank)]
    [InlineData(HybridFusion.MaxScore)]
    public async Task ShiftingTheWeightReversesTheWinnerWithoutDroppingTheVectorOnlyHit(HybridFusion fusion) {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreAddress address = await AddressAsync(Passages);
        await using Store store = await address.Open(Now).RunAsync(token);
        _ = await store.Run(Tables.Write<Passage>(WriteMode.Insert, [
            new(1, "oak", new float[] { 3, 4 }), new(2, "ash", new float[] { 1, 0 }),
        ])).RunAsync(token);
        SearchRequest lexical = new(SearchQuery.Parse("oak").ThrowIfFail(), new ReadOnlyMemory<float>([1, 0])) { VectorWeight = 0.01d, Fusion = fusion };
        Seq<Hit<Passage>> words = await store.Run(SearchIndex.Query<Passage>(lexical, 2)).RunAsync(token);
        Seq<Hit<Passage>> vectors = await store.Run(SearchIndex.Query<Passage>(lexical with { VectorWeight = 0.99d }, 2)).RunAsync(token);
        Assert.Equal(Seq(1, 2), words.Map(static hit => hit.Value.Id));
        Assert.Equal(Seq(2, 1), vectors.Map(static hit => hit.Value.Id));
        Assert.Empty(vectors[0].Highlights.Bind(static field => field.Spans));
    }

    [Theory]
    [InlineData(float.NaN)]
    [InlineData(float.NegativeInfinity)]
    [InlineData(float.PositiveInfinity)]
    public async Task NonFiniteCoordinatesAreRefusedBeforeRanking(float coordinate) {
        StoreAddress address = await AddressAsync(Points(index, quantization, dimensions: 2));
        await using Store store = await address.Open(Now).RunAsync(TestContext.Current.CancellationToken);
        _ = Expect.FailedReason(store.Check(SearchIndex.Query<Point>(new SearchRequest(Nearest: new ReadOnlyMemory<float>([1, coordinate])), 1)), StorageReason.Invalid);
    }
}
