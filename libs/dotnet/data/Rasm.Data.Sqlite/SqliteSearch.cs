using System.Linq.Expressions;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.DataProvider.SQLite;
using LinqToDB.Mapping;
using NodaTime;
using Rasm.Data.Records;
using Rasm.Traversals;

namespace Rasm.Data.Sqlite;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SqliteSearch {
    internal static Fin<Func<DataConnection, Instant, IO<Seq<Hit<TRow>>>>> Query<TRow>(SqliteTable table, MappingSchema mapping, SearchMode mode, Option<Filter<TRow>> filter, int limit)
        where TRow : class
        => filter
            .Traverse(held => held.Predicate(mapping))
            .As()
            .Bind(predicate => mode switch {
                SearchMode.Lexical { Query: var query } => Worded(table, query, predicate, limit).Map(ranked => (Ranked: ranked, Query: Some(query))),
                SearchMode.Vector { Query: var embedding } => Embedded(table, embedding, predicate, limit).Map(static ranked => (Ranked: ranked, Query: Option<SearchQuery>.None)),
                SearchMode.Hybrid { Query: var query, Embedding: var embedding, VectorWeight: var weight, Fusion: var fusion } => (
                        Worded(table, query, predicate, int.CreateSaturating(limit * 4L)),
                        Embedded(table, embedding, predicate, int.CreateSaturating(limit * 4L)))
                    .Apply((worded, embedded) => (
                        Ranked: new Func<DataConnection, IO<Seq<(long RowId, double Score)>>>(db =>
                            from lexical in worded(db)
                            from nearest in embedded(db)
                            select Fused(fusion, weight, lexical, nearest)),
                        Query: Some(query)))
                    .As(),
            })
            .Map(Func<DataConnection, Instant, IO<Seq<Hit<TRow>>>> (search) => (db, _) =>
                from ranked in search.Ranked(db)
                let kept = toSeq(ranked.OrderByDescending(static hit => hit.Score).ThenBy(static hit => hit.RowId).Take(limit))
                let keys = kept.Map(static hit => hit.RowId).AsEnumerable()
                from found in IO.liftAsync(env => db.GetTable<TRow>()
                    .Where(row => keys.Contains(Sql.TableField<TRow, long>(row, table.RowId)))
                    .Select(row => new { RowId = Sql.TableField<TRow, long>(row, table.RowId), Row = row })
                    .ToArrayAsync(env.Token))
                select toSeq(kept.Join(
                    found,
                    static hit => hit.RowId,
                    static row => row.RowId,
                    (hit, row) => new Hit<TRow>(row.Row, hit.Score, Highlighted(table.Lexical, search.Query, row.Row)))));

    internal static Fin<Func<DataConnection, Instant, IO<Unit>>> Rebuild(SqliteTable table)
        => Fault.Unless(!table.Refills.IsEmpty, DataReason.Invalid, (Table: table.Name, Row: table.Descriptor.ObjectType))
            .Map(Func<DataConnection, Instant, IO<Unit>> (_) => (db, _) => table.Refills.MapM(refill => db.Executed(refill.Sql)).Map(static _ => unit));

    private static Seq<(string Field, Seq<System.Range> Spans)> Highlighted<TRow>(Option<SqliteLexical> lexical, Option<SearchQuery> query, TRow row) where TRow : class
        => query.ToSeq().Bind(held => lexical.ToSeq().Bind(index => index.Columns.Map(entry => (
            Field: entry.Column.MemberName,
            Spans: Optional(entry.Column.GetProviderValue(row) as string).ToSeq().Bind(held.Highlight)))));

    private static Option<IQueryable<long>> Within<TRow>(DataConnection db, Option<Expression<Func<TRow, bool>>> predicate, string rowId) where TRow : class
        => predicate.Map(test => db.GetTable<TRow>().Where(test).Select(row => Sql.TableField<TRow, long>(row, rowId)));

    // --- [LEXICAL]

    private static Fin<Func<DataConnection, IO<Seq<(long RowId, double Score)>>>> Worded<TRow>(SqliteTable table, SearchQuery query, Option<Expression<Func<TRow, bool>>> predicate, int depth)
        where TRow : class
        => from index in table.Lexical.ToFin(Fault.Of(DataReason.Unsupported, (Row: table.Descriptor.ObjectType, Index: nameof(SqliteTable.Lexical))))
           let match = string.Join(' ', query.Terms.Choose(Operand).OrderBy(static term => term.Excluded).Select(static term => term.Excluded ? $"NOT {term.Text}" : term.Text))
           let weights = index.Columns.Map(static entry => entry.Weight).ToArray()
           select new Func<DataConnection, IO<Seq<(long RowId, double Score)>>>(db => IO
               .liftAsync(env => Within(db, predicate, table.RowId)
                   .Fold(
                       db.GetTable<IndexRow>().TableName(index.Name).Where(row => Sql.Ext.SQLite().Match(row, match)),
                       static (matches, rows) => matches.Where(row => rows.Contains(row.RowId)))
                   .Select(row => new { row.RowId, Score = -Sql.Ext.SQLite().FTS5bm25(row, weights) })
                   .OrderByDescending(static hit => hit.Score)
                   .Take(depth)
                   .ToArrayAsync(env.Token))
               .Map(static found => toSeq(found).Map(static hit => (hit.RowId, hit.Score))));

    private static Option<(bool Excluded, string Text)> Operand(SearchTerm term)
        => term switch {
            SearchTerm.Word { Text: var text } => Some((Excluded: false, Text: text.Quoted())),
            SearchTerm.Phrase { Text: var text } => Some((Excluded: false, Text: text.Quoted())),
            SearchTerm.Negated { Inner: var inner } => Operand(inner).Map(static held => (!held.Excluded, held.Text)),
            SearchTerm.Field or SearchTerm.Flag => None,
        };

    // --- [VECTOR]

    private static Fin<Func<DataConnection, IO<Seq<(long RowId, double Score)>>>> Embedded<TRow>(SqliteTable table, ReadOnlyMemory<float> embedding, Option<Expression<Func<TRow, bool>>> predicate,
        int depth) where TRow : class
        => from index in table.Vector.ToFin(Fault.Of(DataReason.Unsupported, (Row: table.Descriptor.ObjectType, Index: nameof(SqliteTable.Vector))))
           from sized in Fault.Unless(embedding.Length == index.Dimensions, DataReason.Invalid, (Row: table.Descriptor.ObjectType, index.Dimensions, embedding.Length))
           let query = SqliteStorage.Bytes(embedding)
           select new Func<DataConnection, IO<Seq<(long RowId, double Score)>>>(db => IO
               .liftAsync(env => (index.Kind is VectorIndexKind.Hnsw && predicate.IsSome
                       ? predicate.Fold(db.GetTable<TRow>().AsQueryable(), static (rows, test) => rows.Where(test)).Measured(table.RowId, index, query, depth)
                       : Within(db, predicate, table.RowId).Fold(Probed(db, index, query, int.Min(depth, 4096)), static (matches, rows) => matches.Where(row => rows.Contains(row.RowId))))
                   .OrderBy(static row => row.Distance)
                   .Select(static row => new { row.RowId, row.Distance })
                   .ToArrayAsync(env.Token))
               .Map(found => toSeq(found).Map(hit => (hit.RowId, Score: index.Similarity(hit.Distance)))));

    private static IQueryable<VectorRow> Probed(DataConnection db, SqliteVector index, byte[] query, long depth)
        => db.GetTable<VectorRow>().TableName(index.Name).Where(row => Sql.Expr<bool>($"{row.Embedding} MATCH {query}") && row.K == depth);

    private static IQueryable<VectorRow> Measured<TRow>(this IQueryable<TRow> rows, string rowId, SqliteVector index, byte[] query, int depth) where TRow : class {
        string column = index.Column.ColumnName;
        string distance = $"vec_distance_{index.Metric}({{0}}, {{1}})";
        return rows
            .Where(row => Sql.TableField<TRow, byte[]?>(row, column) != null)
            .Select(row => new VectorRow(
                Sql.TableField<TRow, long>(row, rowId),
                Sql.TableField<TRow, byte[]>(row, column),
                Sql.Expr<double>(distance, Sql.TableField<TRow, byte[]>(row, column), query),
                depth))
            .OrderBy(static row => row.Distance)
            .Take(depth);
    }

    // --- [SCORES]

    private static Seq<(long RowId, double Score)> Fused(HybridFusion fusion, double weight, Seq<(long RowId, double Score)> lexical, Seq<(long RowId, double Score)> nearest)
        => fusion switch {
            HybridFusion.ReciprocalRank => Summed(Ranked(lexical, 1d - weight) + Ranked(nearest, weight)),
            HybridFusion.WeightedLinear => Summed(
                Scaled(lexical, lexical.Head.Map(static best => best.Score).Filter(static best => best > 0d).Map(best => (1d - weight) / best).IfNone(0d)) + Scaled(nearest, weight)),
        };

    private static Seq<(long RowId, double Score)> Ranked(Seq<(long RowId, double Score)> hits, double share)
        => hits.Map((hit, offset) => (hit.RowId, Score: share / (60 + offset + 1)));

    private static Seq<(long RowId, double Score)> Scaled(Seq<(long RowId, double Score)> hits, double factor) => hits.Map(hit => (hit.RowId, Score: hit.Score * factor));

    private static Seq<(long RowId, double Score)> Summed(Seq<(long RowId, double Score)> hits)
        => toSeq(hits.AggregateBy(static hit => hit.RowId, 0d, static (sum, hit) => sum + hit.Score)).Map(static total => (total.Key, total.Value));
}
