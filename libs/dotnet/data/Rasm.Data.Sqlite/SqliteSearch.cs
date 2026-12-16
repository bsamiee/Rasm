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
    private const int Depth = 4;
    private const int NeighborLimit = 4096;
    private const int RankConstant = 60;

    internal static Fin<Func<DataConnection, Instant, IO<Seq<Hit<TRow>>>>> Query<TRow>(SqliteTable table, MappingSchema mapping, SearchMode mode, Option<Filter<TRow>> filter, int limit)
        where TRow : class
        => (filter.Traverse(held => held.Predicate(mapping)).As(), mode switch {
            SearchMode.Lexical { Query: var query } => Worded(table, query)
                .Map(static side => (Lexical: Some(side), Vector: Option<(SqliteVector Index, byte[] Embedding)>.None)),
            SearchMode.Vector { Query: var embedding } => Embedded(table, embedding)
                .Map(static side => (Lexical: Option<(SqliteLexical Index, SearchQuery Query, string Match, double[] Weights)>.None, Vector: Some(side))),
            SearchMode.Hybrid { Query: var query, Embedding: var embedding } => (Worded(table, query), Embedded(table, embedding))
                .Apply(static (worded, embedded) => (Lexical: Some(worded), Vector: Some(embedded)))
                .As(),
        })
            .Apply(Func<DataConnection, Instant, IO<Seq<Hit<TRow>>>> (predicate, sides) => (db, _) =>
                from lexical in sides.Lexical
                    .Traverse(side => Matched(db, side.Index, side.Match, side.Weights, Within(db, predicate, table.RowId), int.CreateSaturating((long)limit * Depth)))
                    .As()
                    .Map(static hits => hits.IfNone([]))
                from nearest in sides.Vector
                    .Traverse(side => Nearest(
                        db,
                        side.Index,
                        side.Embedding,
                        Within(db, predicate.Filter(_ => side.Index.Kind is not VectorIndexKind.Hnsw), table.RowId),
                        (int)long.Min((long)limit * Depth, NeighborLimit)))
                    .As()
                    .Map(static hits => hits.IfNone([]))
                let ranked = toSeq(Fused(mode, lexical, nearest).OrderByDescending(static hit => hit.Score).ThenBy(static hit => hit.RowId))
                let kept = predicate.IsSome && sides.Vector.Exists(static side => side.Index.Kind is VectorIndexKind.Hnsw) ? ranked : ranked.Take(limit)
                let keys = kept.Map(static hit => hit.RowId).AsEnumerable()
                from found in IO.liftAsync(env => predicate
                    .Fold(db.GetTable<TRow>().AsQueryable(), static (rows, test) => rows.Where(test))
                    .Where(row => keys.Contains(Sql.TableField<TRow, long>(row, table.RowId)))
                    .Select(row => new { RowId = Sql.TableField<TRow, long>(row, table.RowId), Row = row })
                    .ToArrayAsync(env.Token))
                select toSeq(kept
                    .Join(found, static hit => hit.RowId, static row => row.RowId, (hit, row) => new Hit<TRow>(row.Row, hit.Score, Highlighted(sides.Lexical, row.Row)))
                    .Take(limit)))
            .As();

    internal static Fin<Func<DataConnection, Instant, IO<Unit>>> Rebuild(SqliteTable table)
        => Fault.Unless(!table.Refills.IsEmpty, DataReason.Invalid, (Table: table.Name, Row: table.Descriptor.ObjectType))
            .Map(Func<DataConnection, Instant, IO<Unit>> (_) => (db, at) => table.Refills.MapM(refill => IO.liftAsync(env => db.ExecuteAsync(refill.Sql, env.Token))).Map(static counts => unit));

    // --- [SIDES]

    private static Fin<(SqliteLexical Index, SearchQuery Query, string Match, double[] Weights)> Worded(SqliteTable table, SearchQuery query)
        => table.Lexical
            .Map(index => (
                Index: index,
                Query: query,
                Match: string.Join(' ', query.Terms.Choose(Operand).OrderBy(static term => term.Excluded).Select(static term => term.Excluded ? $"NOT {term.Text}" : term.Text)),
                Weights: index.Columns.Map(static entry => entry.Weight).ToArray()))
            .ToFin(Fault.Of(DataReason.Unsupported, (Row: table.Descriptor.ObjectType, Index: nameof(SqliteTable.Lexical))));

    private static Fin<(SqliteVector Index, byte[] Embedding)> Embedded(SqliteTable table, ReadOnlyMemory<float> embedding)
        => from index in table.Vector.ToFin(Fault.Of(DataReason.Unsupported, (Row: table.Descriptor.ObjectType, Index: nameof(SqliteTable.Vector))))
           from sized in Fault.Unless(embedding.Length == index.Dimensions, DataReason.Invalid, (Row: table.Descriptor.ObjectType, index.Dimensions, embedding.Length))
           select (Index: index, Embedding: SqliteStorage.Bytes(embedding));

    private static Option<(bool Excluded, string Text)> Operand(SearchTerm term)
        => term switch {
            SearchTerm.Word { Text: var text } => Some((Excluded: false, Text: text.Quoted())),
            SearchTerm.Phrase { Text: var text } => Some((Excluded: false, Text: text.Quoted())),
            SearchTerm.Negated { Inner: var inner } => Operand(inner).Map(static held => (!held.Excluded, held.Text)),
            SearchTerm.Field or SearchTerm.Flag => None,
        };

    private static Seq<(string Field, Seq<System.Range> Spans)> Highlighted<TRow>(Option<(SqliteLexical Index, SearchQuery Query, string Match, double[] Weights)> lexical, TRow row)
        where TRow : class
        => lexical.ToSeq().Bind(side => side.Index.Columns.Map(entry => (
            Field: entry.Column.MemberName,
            Spans: side.Query.Highlight(entry.Column.GetProviderValue(row) as string ?? ""))));

    // --- [CANDIDATES]

    private static Option<IQueryable<long>> Within<TRow>(DataConnection db, Option<Expression<Func<TRow, bool>>> predicate, string rowId) where TRow : class
        => predicate.Map(where => db.GetTable<TRow>().Where(where).Select(row => Sql.TableField<TRow, long>(row, rowId)));

    private static IO<Seq<(long RowId, double Score)>> Matched(DataConnection db, SqliteLexical index, string match, double[] weights, Option<IQueryable<long>> within, int depth)
        => IO
            .liftAsync(env => within
                .Fold(
                    db.GetTable<IndexRow>().TableName(index.Name).Where(row => Sql.Ext.SQLite().Match(row, match)),
                    static (matches, rows) => matches.Where(row => rows.Contains(row.RowId)))
                .Select(row => new { row.RowId, Score = -Sql.Ext.SQLite().FTS5bm25(row, weights) })
                .OrderByDescending(static hit => hit.Score)
                .Take(depth)
                .ToArrayAsync(env.Token))
            .Map(static found => toSeq(found).Map(static hit => (hit.RowId, hit.Score)));

    private static IO<Seq<(long RowId, double Score)>> Nearest(DataConnection db, SqliteVector index, byte[] embedding, Option<IQueryable<long>> within, int depth)
        => IO
            .liftAsync(env => within
                .Fold(
                    db.GetTable<VectorRow>().TableName(index.Name).Where(row => Sql.Expr<bool>($"{row.Embedding} MATCH {embedding}") && row.K == depth),
                    static (candidates, rows) => candidates.Where(row => rows.Contains(row.RowId)))
                .OrderBy(static row => row.Distance)
                .Select(static row => new { row.RowId, row.Distance })
                .ToArrayAsync(env.Token))
            .Map(found => toSeq(found).Map(hit => (hit.RowId, Score: index.Similarity(hit.Distance))));

    // --- [SCORES]

    private static Seq<(long RowId, double Score)> Fused(SearchMode mode, Seq<(long RowId, double Score)> lexical, Seq<(long RowId, double Score)> nearest)
        => mode switch {
            SearchMode.Lexical or SearchMode.Vector => lexical + nearest,
            SearchMode.Hybrid { Fusion: HybridFusion.ReciprocalRank, VectorWeight: var weight } => Summed(Ranked(lexical, 1d - weight) + Ranked(nearest, weight)),
            SearchMode.Hybrid { Fusion: HybridFusion.WeightedLinear, VectorWeight: var weight } => Summed(
                Scaled(lexical, lexical.Head.Map(static best => best.Score).Filter(static best => best > 0d).Map(best => (1d - weight) / best).IfNone(0d)) + Scaled(nearest, weight)),
        };

    private static Seq<(long RowId, double Score)> Ranked(Seq<(long RowId, double Score)> hits, double share)
        => hits.Map((hit, offset) => (hit.RowId, Score: share / (RankConstant + offset + 1)));

    private static Seq<(long RowId, double Score)> Scaled(Seq<(long RowId, double Score)> hits, double factor) => hits.Map(hit => (hit.RowId, Score: hit.Score * factor));

    private static Seq<(long RowId, double Score)> Summed(Seq<(long RowId, double Score)> hits)
        => toSeq(hits.AggregateBy(static hit => hit.RowId, 0d, static (sum, hit) => sum + hit.Score)).Map(static total => (total.Key, total.Value));
}
