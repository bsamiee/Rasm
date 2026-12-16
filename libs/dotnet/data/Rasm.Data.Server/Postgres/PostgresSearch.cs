using System.Globalization;
using System.Linq.Expressions;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.Mapping;
using Pgvector;
using Rasm.Data.Records;
using Rasm.Traversals;

namespace Rasm.Data.Server.Postgres;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record VectorTune(Option<int> EfSearch, VectorScanMode Scan, Option<int> IvfProbes) : PostgresLeaf<Unit>(true, LeafScopes.Read | LeafScopes.Write) {
    protected override Fin<IO<IO<Unit>>> Planned(PostgresInterpreter postgres)
        => postgres.Leased(PostgresRole.Read, held => Seq(
                EfSearch.Map(static depth => (Name: "hnsw.ef_search", Value: depth.ToString(CultureInfo.InvariantCulture))),
                Some((Name: "hnsw.iterative_scan", Value: Scan switch {
                    VectorScanMode.Off => "off",
                    VectorScanMode.StrictOrder => "strict_order",
                    VectorScanMode.RelaxedOrder => "relaxed_order",
                })),
                Some((Name: "ivfflat.iterative_scan", Value: Scan switch {
                    VectorScanMode.Off => "off",
                    VectorScanMode.StrictOrder or VectorScanMode.RelaxedOrder => "relaxed_order",
                })),
                IvfProbes.Map(static probes => (Name: "ivfflat.probes", Value: probes.ToString(CultureInfo.InvariantCulture))))
            .Somes()
            .MapM(setting => IO.liftAsync(env => held.Rows.ExecuteAsync(
                "SELECT set_config(@name, @value, true)",
                env.Token,
                new DataParameter("name", setting.Name),
                new DataParameter("value", setting.Value))))
            .Map(static _ => unit));
}

file sealed record Ranked(string Key, double Score, long Rank);

file sealed class SpecReader<TRow> : EntityReader<Option<Seq<SchemaSpec<TRow>>>> where TRow : class {
    public override Option<Seq<SchemaSpec<TRow>>> Read<T>(Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements) => specs is Seq<SchemaSpec<TRow>> held ? Some(held) : None;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PostgresSearch {
    private const int Depth = 4;
    private const int RankConstant = 60;

    // --- [INDEXES]

    internal static string IndexName(string spec, string column) => $"{spec}_{column}";

    internal static string MetricName(VectorMetric metric)
        => metric switch {
            VectorMetric.Cosine => "cosine",
            VectorMetric.L2 => "l2",
            VectorMetric.InnerProduct => "ip",
        };

    internal static string Masked(VectorQuantization quantization, int dimensions, string operand)
        => quantization switch {
            VectorQuantization.Float32 or VectorQuantization.Int8 => operand,
            VectorQuantization.HalfVec => string.Create(CultureInfo.InvariantCulture, $"({operand}::halfvec({dimensions}))"),
            VectorQuantization.Bit => string.Create(CultureInfo.InvariantCulture, $"(binary_quantize({operand})::bit({dimensions}))"),
        };

    internal static Fin<IO<IO<Unit>>> Rebuild<TRow>(PostgresInterpreter target) where TRow : class
        => Indexed<TRow>(target).Bind(index => target.Direct(connection => index.Specs
            .Bind(spec => spec switch {
                SchemaSpec<TRow>.Bm25 { Name: var name, Columns: var columns } => columns.Choose(column => Optional(index.Entity[column.Column.MemberName]).Map(held => IndexName(name, held.ColumnName))),
                SchemaSpec<TRow>.Vector { Name: var name } => Seq(name),
                SchemaSpec<TRow>.Index or SchemaSpec<TRow>.TemporalUnique or SchemaSpec<TRow>.Check or SchemaSpec<TRow>.Default or SchemaSpec<TRow>.Computed or SchemaSpec<TRow>.Stored
                    or SchemaSpec<TRow>.ForeignKey => [],
            })
            .MapM(name => PostgresInterpreter.Executed(connection, $"REINDEX INDEX CONCURRENTLY {PostgresSources.Quote(PostgresSources.SchemaOf(index.Entity))}.{PostgresSources.Quote(name)}"))
            .Map(static _ => unit)));

    // --- [QUERIES]

    internal static Fin<IO<IO<Seq<Hit<TRow>>>>> Query<TRow>(PostgresInterpreter target, SearchMode mode, Option<Filter<TRow>> filter, int limit) where TRow : class
        => from index in Indexed<TRow>(target)
           let key = index.Key.MemberName
           let depth = limit * Depth
           from parts in (
                   filter.Traverse(held => held.Predicate(target.Sources.Mapping)).As(),
                   mode switch {
                       SearchMode.Lexical { Query: var query } => Worded(index.Specs, mode).Map(spec => (
                           Ranked: Func<IQueryable<TRow>, IQueryable<Ranked>>(rows => Lexical(rows, spec, index.Entity, key, query, depth)),
                           Marked: Some((Spec: spec, Query: query)))),
                       SearchMode.Vector { Query: var embedding } => Embedded(index.Specs, embedding, mode).Map(spec => (
                           Ranked: Func<IQueryable<TRow>, IQueryable<Ranked>>(rows => Nearest(rows, spec, key, new Vector(embedding), depth)),
                           Marked: Option<(SchemaSpec<TRow>.Bm25 Spec, SearchQuery Query)>.None)),
                       SearchMode.Hybrid { Query: var query, Embedding: var embedding, VectorWeight: var weight, Fusion: var fusion } => (Worded(index.Specs, mode), Embedded(index.Specs, embedding, mode))
                           .Apply((worded, embedded) => (
                               Ranked: Func<IQueryable<TRow>, IQueryable<Ranked>>(rows => Fused(
                                   Lexical(rows, worded, index.Entity, key, query, depth),
                                   Nearest(rows, embedded, key, new Vector(embedding), depth),
                                   weight,
                                   fusion)),
                               Marked: Some((Spec: worded, Query: query))))
                           .As(),
                   })
               .Apply(static (predicate, sided) => (Predicate: predicate, sided.Ranked, sided.Marked))
               .As()
           from plan in target.Leased(PostgresRole.Read, held => IO
               .liftAsync(env => held.Rows.GetTable<TRow>()
                   .InnerJoin(
                       parts.Ranked(parts.Predicate.Fold(held.Rows.GetTable<TRow>().AsQueryable(), static (rows, predicate) => rows.Where(predicate))),
                       (row, hit) => SearchSql.KeyText(Sql.Property<object>(row, key)) == hit.Key,
                       static (row, hit) => new { Row = row, hit.Score })
                   .OrderByDescending(static hit => hit.Score)
                   .Take(limit)
                   .ToArrayAsync(env.Token))
               .Map(found => toSeq(found).Map(hit => new Hit<TRow>(hit.Row, hit.Score, parts.Marked.ToSeq().Bind(marked => marked.Spec.Columns.Choose(column => Optional(index.Entity[column.Column.MemberName])
                   .Map(described => (Field: described.MemberName, Spans: marked.Query.Highlight(Convert.ToString(described.MemberAccessor.GetValue(hit.Row), CultureInfo.InvariantCulture) ?? string.Empty))))))))
           select plan;

    private static Fin<(EntityDescriptor Entity, ColumnDescriptor Key, Seq<SchemaSpec<TRow>> Specs)> Indexed<TRow>(PostgresInterpreter target) where TRow : class
        => from specs in target.Sources.Address.Schema.ToSeq().Bind(static schema => schema.Entities(new SpecReader<TRow>())).Somes().Head.ToFin(Fault.Of(DataReason.Unsupported, typeof(TRow)))
           let entity = target.Sources.Mapping.GetEntityDescriptor(typeof(TRow))
           from key in toSeq(entity.Columns).Filter(static column => column.IsPrimaryKey) switch {
               [var single] => Fin.Succ(single),
               var keys => Fault.Of(DataReason.Unsupported, (Row: typeof(TRow), Keys: keys.Count)),
           }
           select (entity, key, specs);

    private static Fin<SchemaSpec<TRow>.Bm25> Worded<TRow>(Seq<SchemaSpec<TRow>> specs, SearchMode mode) where TRow : class
        => specs.Choose(static spec => spec is SchemaSpec<TRow>.Bm25 held ? Some(held) : None).Head.ToFin(Fault.Of(DataReason.Unsupported, (Row: typeof(TRow), Mode: mode)));

    private static Fin<SchemaSpec<TRow>.Vector> Embedded<TRow>(Seq<SchemaSpec<TRow>> specs, ReadOnlyMemory<float> embedding, SearchMode mode) where TRow : class
        => specs
            .Choose(static spec => spec is SchemaSpec<TRow>.Vector held ? Some(held) : None)
            .Find(static spec => spec.Quantization is not VectorQuantization.Int8)
            .ToFin(Fault.Of(DataReason.Unsupported, (Row: typeof(TRow), Mode: mode)))
            .Bind(spec => Fault.Unless(spec.Dimensions == embedding.Length, DataReason.Invalid, (Row: typeof(TRow), spec.Dimensions, embedding.Length)).Map(_ => spec));

    private static IQueryable<Ranked> Lexical<TRow>(IQueryable<TRow> rows, SchemaSpec<TRow>.Bm25 spec, EntityDescriptor entity, string key, SearchQuery query, int depth) where TRow : class {
        string text = string.Join(' ', query.Terms.Choose(static term => term switch {
            SearchTerm.Word { Text: var word } => Some(word),
            SearchTerm.Phrase { Text: var phrase } => Some(phrase),
            SearchTerm.Negated or SearchTerm.Field or SearchTerm.Flag => Option<string>.None,
        }));
        return spec.Columns
            .Choose(column => Optional(entity[column.Column.MemberName]).Map(held => (Member: held.MemberName, column.Weight, Index: IndexName(spec.Name, held.ColumnName))))
            .Map(side => query.Terms
                .Fold(rows, (held, term) => term switch {
                    SearchTerm.Phrase { Text: var phrase } => held.Where(row => SearchSql.Phrase(Sql.Property<string>(row, side.Member), spec.Config, phrase)),
                    SearchTerm.Negated { Inner: SearchTerm.Phrase { Text: var phrase } } => held.Where(row => !SearchSql.Phrase(Sql.Property<string>(row, side.Member), spec.Config, phrase)),
                    SearchTerm.Negated { Inner: SearchTerm.Word { Text: var word } } => held.Where(row => !SearchSql.Words(Sql.Property<string>(row, side.Member), spec.Config, word)),
                    SearchTerm.Word or SearchTerm.Negated or SearchTerm.Field or SearchTerm.Flag => held,
                })
                .OrderBy(row => SearchSql.Bm25(Sql.Property<string>(row, side.Member), text, side.Index))
                .Take(depth)
                .Select(row => new { Key = SearchSql.KeyText(Sql.Property<object>(row, key)), Score = -side.Weight * SearchSql.Bm25(Sql.Property<string>(row, side.Member), text, side.Index) }))
            .Reduce(static (left, right) => left.Concat(right))
            .GroupBy(static hit => hit.Key)
            .Select(static hits => new { hits.Key, Score = hits.Sum(static hit => hit.Score) })
            .Select(static hit => new Ranked(hit.Key, hit.Score, Sql.Ext.RowNumber().Over().OrderByDesc(hit.Score).ToValue()))
            .AsCte();
    }

    private static IQueryable<Ranked> Nearest<TRow>(IQueryable<TRow> rows, SchemaSpec<TRow>.Vector spec, string key, Vector embedding, int depth) where TRow : class {
        (string Operator, string Similarity) metric = spec.Metric switch {
            VectorMetric.Cosine => ("<=>", "1 - {0}"),
            VectorMetric.L2 => ("<->", "1 / (1 + {0})"),
            VectorMetric.InnerProduct => ("<#>", "-{0}"),
        };
        string exact = $"{{0}} {metric.Operator} {{1}}";
        string masked = $"{Masked(spec.Quantization, spec.Dimensions, "{0}")} {(spec.Quantization is VectorQuantization.Bit ? "<~>" : metric.Operator)} {Masked(spec.Quantization, spec.Dimensions, "{1}")}";
        return rows
            .OrderBy(row => Sql.Expr<double>(masked, Sql.Property<object>(row, spec.Column.MemberName), embedding))
            .Take(depth)
            .Select(row => new { Key = SearchSql.KeyText(Sql.Property<object>(row, key)), Distance = Sql.Expr<double>(exact, Sql.Property<object>(row, spec.Column.MemberName), embedding) })
            .Select(hit => new Ranked(hit.Key, Sql.Expr<double>(metric.Similarity, hit.Distance), Sql.Ext.RowNumber().Over().OrderBy(hit.Distance).ToValue()))
            .AsCte();
    }

    private static IQueryable<Ranked> Fused(IQueryable<Ranked> lexical, IQueryable<Ranked> vectors, double weight, HybridFusion fusion) {
        Expression<Func<Ranked, Ranked, Ranked>> fused = fusion switch {
            HybridFusion.ReciprocalRank => (left, right) => new Ranked(
                left.Key ?? right.Key,
                ((1 - weight) * (left.Key == null ? 0d : 1d / (RankConstant + left.Rank))) + (weight * (right.Key == null ? 0d : 1d / (RankConstant + right.Rank))),
                0),
            HybridFusion.WeightedLinear => (left, right) => new Ranked(
                left.Key ?? right.Key,
                ((1 - weight) * (left.Key == null ? 0d : left.Score / lexical.Max(static hit => hit.Score))) + (weight * (right.Key == null ? 0d : right.Score)),
                0),
        };
        return lexical.FullJoin(vectors, static (left, right) => left.Key == right.Key, fused);
    }
}

file static class SearchSql {
    [Sql.Expression("{0} <@> to_bm25query({1}, {2})", ServerSideOnly = true)]
    public static double Bm25(string column, string text, string index) => throw new InvalidOperationException();

    [Sql.Expression("{0} @@ phraseto_tsquery({1}::regconfig, {2})", ServerSideOnly = true, IsPredicate = true)]
    public static bool Phrase(string column, string config, string text) => throw new InvalidOperationException();

    [Sql.Expression("{0} @@ plainto_tsquery({1}::regconfig, {2})", ServerSideOnly = true, IsPredicate = true)]
    public static bool Words(string column, string config, string text) => throw new InvalidOperationException();

    [Sql.Expression("{0}::text", ServerSideOnly = true)]
    public static string KeyText(object key) => throw new InvalidOperationException();
}
