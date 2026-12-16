using System.Globalization;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.Mapping;
using NpgsqlTypes;
using Pgvector;
using Rasm.Data.Records;
using Rasm.Traversals;

namespace Rasm.Data.Server.Postgres;

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class SpecReader<TRow> : EntityReader<Option<Seq<SchemaSpec<TRow>>>> where TRow : class {
    public override Option<Seq<SchemaSpec<TRow>>> Read<T>(Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements) => specs is Seq<SchemaSpec<TRow>> held ? Some(held) : None;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PostgresSearch {
    private const double RankConstant = 60;
    private const string RowId = "ctid";

    private sealed record Ranked(NpgsqlTid Row, double Score, long Rank);

    private sealed record Side(ColumnDescriptor Column, double Weight, string Index, string Config);

    // --- [INDEXES]

    internal static string IndexName(string spec, ColumnDescriptor column) => $"{spec}_{column.ColumnName}";

    internal static string Masked<TRow>(SchemaSpec<TRow>.Vector spec, string operand) where TRow : class
        => spec.Quantization switch {
            VectorQuantization.Float32 or VectorQuantization.Int8 => operand,
            VectorQuantization.HalfVec => string.Create(CultureInfo.InvariantCulture, $"({operand}::halfvec({spec.Dimensions}))"),
            VectorQuantization.Bit => string.Create(CultureInfo.InvariantCulture, $"(binary_quantize({operand})::bit({spec.Dimensions}))"),
        };

    internal static Fin<string> Operators<TRow>(SchemaSpec<TRow>.Vector spec) where TRow : class
        => spec.Quantization switch {
            VectorQuantization.Float32 => $"vector_{Metric(spec.Metric).Class}_ops",
            VectorQuantization.HalfVec => $"halfvec_{Metric(spec.Metric).Class}_ops",
            VectorQuantization.Bit => "bit_hamming_ops",
            VectorQuantization.Int8 => Fault.Of(DataReason.Unsupported, (Index: spec.Name, spec.Quantization)),
        };

    internal static Fin<Func<PostgresLease, IO<Unit>>> Rebuild<TRow>(PostgresSources sources) where TRow : class
        => from indexed in Indexed<TRow>(sources)
           let names = indexed.Lexical.Map(static side => side.Index) + indexed.Vectors.Map(spec => Qualified(sources.Mapping.GetEntityDescriptor(typeof(TRow)), spec.Name))
           from stated in Fault.Unless(!names.IsEmpty, DataReason.Unsupported, (Row: typeof(TRow), Operation: nameof(Rebuild)))
           select new Func<PostgresLease, IO<Unit>>(held => names
               .MapM(name => PostgresInterpreter.Executed(held.Connection, $"REINDEX INDEX CONCURRENTLY {name}"))
               .Map(static _ => unit));

    private static (string Class, string Operator, string Similarity) Metric(VectorMetric metric)
        => metric switch {
            VectorMetric.Cosine => ("cosine", "<=>", "(1 - {0})"),
            VectorMetric.L2 => ("l2", "<->", "(1 / (1 + {0}))"),
            VectorMetric.InnerProduct => ("ip", "<#>", "(-{0})"),
        };

    private static string Qualified(EntityDescriptor entity, string index) => $"{PostgresSources.Quote(PostgresSources.Named(entity).Schema)}.{PostgresSources.Quote(index)}";

    private static Fin<(Seq<Side> Lexical, Seq<SchemaSpec<TRow>.Vector> Vectors)> Indexed<TRow>(PostgresSources sources) where TRow : class
        => from specs in sources.Schema.Entities(new SpecReader<TRow>()).Somes().Head.ToFin(Fault.Of(DataReason.Unsupported, typeof(TRow)))
           let entity = sources.Mapping.GetEntityDescriptor(typeof(TRow))
           select (
               Lexical: specs.Choose(static spec => spec is SchemaSpec<TRow>.Bm25 held ? Some(held) : None).Head.ToSeq().Bind(spec => spec.Columns
                   .Choose(side => Optional(entity[side.Column.MemberName])
                       .Map(column => new Side(column, side.Weight, Qualified(entity, IndexName(spec.Name, column)), spec.Config)))),
               Vectors: specs.Choose(static spec => spec is SchemaSpec<TRow>.Vector held ? Some(held) : None));

    // --- [QUERIES]

    internal static Fin<Func<PostgresLease, IO<Seq<Hit<TRow>>>>> Query<TRow>(PostgresSources sources, SearchMode mode, Option<Filter<TRow>> filter, int limit) where TRow : class
        => from indexed in Indexed<TRow>(sources)
           let depth = int.CreateSaturating(limit * 4L)
           from predicate in filter.Traverse(held => held.Predicate(sources.Mapping)).As()
           from search in mode switch {
               SearchMode.Lexical { Query: var query } => Worded<TRow>(indexed.Lexical, query, depth).Map(side => (Sides: Seq(side), Query: Some(query))),
               SearchMode.Vector { Query: var embedding } => Nearest(indexed.Vectors, embedding, depth).Map(static side => (Sides: Seq(side), Query: Option<SearchQuery>.None)),
               SearchMode.Hybrid { Query: var query, Embedding: var embedding, VectorWeight: var weight, Fusion: var fusion } => (
                       Worded<TRow>(indexed.Lexical, query, depth),
                       Nearest(indexed.Vectors, embedding, depth))
                   .Apply((worded, nearest) => (
                       Sides: Seq<Func<IQueryable<TRow>, IQueryable<Ranked>>>(rows => Shared(worded(rows), fusion, 1 - weight), rows => Shared(nearest(rows), fusion, weight)),
                       Query: Some(query)))
                   .As(),
           }
           let settings = indexed.Lexical.Head.Map(static side => (Name: "default_text_search_config", Value: side.Config)).ToSeq() + Seq(
               (Name: "hnsw.ef_search", Value: int.Clamp(depth, 40, 1000).ToString(CultureInfo.InvariantCulture)),
               (Name: "hnsw.iterative_scan", Value: "relaxed_order"),
               (Name: "ivfflat.iterative_scan", Value: "relaxed_order"),
               (Name: "plan_cache_mode", Value: "force_custom_plan"))
           select new Func<PostgresLease, IO<Seq<Hit<TRow>>>>(held =>
               from tuned in IO.liftAsync(env => held.Rows.ExecuteAsync(
                   "SELECT set_config(name, value, true) FROM unnest(@names, @settings) AS setting(name, value)",
                   new { names = settings.Map(static setting => setting.Name).ToArray(), settings = settings.Map(static setting => setting.Value).ToArray() },
                   env.Token))
               let rows = predicate.Fold(held.Table<TRow>(nameof(Query)).AsQueryable(), static (kept, test) => kept.Where(test))
               from found in IO.liftAsync(env => search.Sides
                   .Map(side => side(rows))
                   .Aggregate(static (left, right) => left.Concat(right))
                   .GroupBy(static hit => hit.Row)
                   .Select(static hits => new { Row = hits.Key, Score = hits.Sum(static hit => hit.Score) })
                   .InnerJoin(
                       held.Table<TRow>(nameof(Query)),
                       static (hit, row) => hit.Row == Sql.TableField<TRow, NpgsqlTid>(row, RowId),
                       static (hit, row) => new { Row = row, hit.Score })
                   .OrderByDescending(static hit => hit.Score)
                   .Take(limit)
                   .ToArrayAsync(env.Token))
               select toSeq(found).Map(hit => new Hit<TRow>(hit.Row, hit.Score, search.Query.ToSeq().Bind(query => indexed.Lexical.Map(side => (
                   Field: side.Column.MemberName,
                   Spans: query.Highlight(Convert.ToString(side.Column.GetProviderValue(hit.Row), CultureInfo.InvariantCulture) ?? "")))))));

    private static Fin<Func<IQueryable<TRow>, IQueryable<Ranked>>> Worded<TRow>(Seq<Side> sides, SearchQuery query, int depth) where TRow : class
        => Fault.Unless(!sides.IsEmpty, DataReason.Unsupported, (Row: typeof(TRow), Mode: nameof(SearchMode.Lexical)))
            .Map(_ => string.Join(' ', query.Terms.Choose(Operand)))
            .Map(text => new Func<IQueryable<TRow>, IQueryable<Ranked>>(rows => sides
                .Map(side => query.Terms
                    .Fold(rows, (kept, term) => term switch {
                        SearchTerm.Phrase { Text: var phrase } => kept.Where(row => SearchSql.Holds(Sql.Property<string>(row, side.Column.MemberName), side.Config, phrase)),
                        SearchTerm.Negated { Inner: var inner } => Operand(inner).Fold(kept, (left, excluded) => sides.Fold(
                            left,
                            (clean, other) => clean.Where(row => SearchSql.Lacks(Sql.Property<string>(row, other.Column.MemberName), other.Config, excluded)))),
                        SearchTerm.Word or SearchTerm.Field or SearchTerm.Flag => kept,
                    })
                    .OrderBy(row => SearchSql.Distance(Sql.Property<string>(row, side.Column.MemberName), text, side.Index))
                    .Take(depth)
                    .Select(row => new {
                        Row = Sql.TableField<TRow, NpgsqlTid>(row, RowId),
                        Score = -side.Weight * SearchSql.Distance(Sql.Property<string>(row, side.Column.MemberName), text, side.Index),
                    }))
                .Aggregate(static (left, right) => left.Concat(right))
                .GroupBy(static hit => hit.Row)
                .Select(static hits => new { Row = hits.Key, Score = hits.Sum(static hit => hit.Score) })
                .Select(static hit => new Ranked(hit.Row, hit.Score, Sql.Ext.RowNumber().Over().OrderByDesc(hit.Score).ToValue()))));

    private static Option<string> Operand(SearchTerm term)
        => term switch {
            SearchTerm.Word { Text: var word } => Some(word),
            SearchTerm.Phrase { Text: var phrase } => Some(phrase),
            SearchTerm.Negated or SearchTerm.Field or SearchTerm.Flag => None,
        };

    private static Fin<Func<IQueryable<TRow>, IQueryable<Ranked>>> Nearest<TRow>(Seq<SchemaSpec<TRow>.Vector> specs, ReadOnlyMemory<float> embedding, int depth) where TRow : class
        => from spec in specs
               .Find(static spec => spec.Quantization is not VectorQuantization.Int8)
               .ToFin(Fault.Of(DataReason.Unsupported, (Row: typeof(TRow), Mode: nameof(SearchMode.Vector))))
           from sized in Fault.Unless(spec.Dimensions == embedding.Length, DataReason.Invalid, (Row: typeof(TRow), spec.Dimensions, embedding.Length))
           let member = spec.Column.MemberName
           let metric = Metric(spec.Metric)
           let query = new Vector(embedding)
           let exact = $"({{0}} {metric.Operator} {{1}})"
           let masked = $"{Masked(spec, "{0}")} {(spec.Quantization is VectorQuantization.Bit ? "<~>" : metric.Operator)} {Masked(spec, "{1}")}"
           select new Func<IQueryable<TRow>, IQueryable<Ranked>>(rows => rows
               .Where(row => Sql.Property<Vector?>(row, member) != null)
               .OrderBy(row => Sql.Expr<double>(masked, Sql.Property<Vector>(row, member), query))
               .Take(depth)
               .Select(row => new { Row = Sql.TableField<TRow, NpgsqlTid>(row, RowId), Distance = Sql.Expr<double>(exact, Sql.Property<Vector>(row, member), query) })
               .Select(hit => new Ranked(hit.Row, Sql.Expr<double>(metric.Similarity, hit.Distance), Sql.Ext.RowNumber().Over().OrderBy(hit.Distance).ToValue())));

    private static IQueryable<Ranked> Shared(IQueryable<Ranked> hits, HybridFusion fusion, double weight)
        => fusion switch {
            HybridFusion.ReciprocalRank => hits.Select(hit => new Ranked(hit.Row, weight / (RankConstant + hit.Rank), hit.Rank)),
            HybridFusion.WeightedLinear => hits
                .Select(static hit => new {
                    hit.Row,
                    hit.Score,
                    hit.Rank,
                    Least = Sql.Ext.Min(hit.Score).Over().ToValue(),
                    Most = Sql.Ext.Max(hit.Score).Over().ToValue(),
                })
                .Select(hit => new Ranked(hit.Row, weight * (hit.Most > hit.Least ? (hit.Score - hit.Least) / (hit.Most - hit.Least) : 1), hit.Rank)),
        };
}

file static class SearchSql {
    [Sql.Expression("({0} <@> to_bm25query({1}, {2}))", ServerSideOnly = true)]
    public static double Distance(string column, string text, string index) => throw new InvalidOperationException();

    [Sql.Expression("{0} @@ phraseto_tsquery({1}::regconfig, {2})", ServerSideOnly = true, IsPredicate = true)]
    public static bool Holds(string column, string config, string phrase) => throw new InvalidOperationException();

    [Sql.Expression("({0} @@ phraseto_tsquery({1}::regconfig, {2})) IS NOT TRUE", ServerSideOnly = true, IsPredicate = true)]
    public static bool Lacks(string column, string config, string phrase) => throw new InvalidOperationException();
}
