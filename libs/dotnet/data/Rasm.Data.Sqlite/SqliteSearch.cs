using System.Globalization;
using System.Linq.Expressions;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.DataProvider.SQLite;
using Rasm.Data.Records;

namespace Rasm.Data.Sqlite;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SqliteSearch {

    // --- [LEXICAL]

    internal static Fin<Func<DataConnection, IO<Seq<(long Row, double Score)>>>> Worded<TRow>(SqliteTable table, SearchQuery query, Option<Expression<Func<TRow, bool>>> predicate, int depth)
        where TRow : class
        => from index in table.Lexical.ToFin(Fault.Of(DataReason.Unsupported, (Row: table.Descriptor.ObjectType, Index: nameof(SqliteTable.Lexical))))
           let match = string.Join(' ', query.Terms.Choose(Operand).OrderBy(static term => term.Excluded).Select(static term => term.Excluded ? $"NOT {term.Text}" : term.Text))
           let weighted = $"-bm25({{0}}, {string.Join(", ", index.Columns.Map(static entry => entry.Weight.ToString("R", CultureInfo.InvariantCulture)))})"
           select new Func<DataConnection, IO<Seq<(long Row, double Score)>>>(db => IO
               .liftAsync(env => Within(db, predicate, table.RowId)
                   .Fold(
                       db.GetTable<IndexRow>().TableName(index.Name).Where(row => Sql.Ext.SQLite().Match(row, match)),
                       static (matches, rows) => matches.Where(row => rows.Contains(row.RowId)))
                   .Select(row => new { row.RowId, Score = Sql.Expr<double>(weighted, Sql.TableField<IndexRow, string>(row, index.Name)) })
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

    internal static Fin<Func<DataConnection, IO<Seq<(long Row, double Score)>>>> Embedded<TRow>(SqliteTable table, ReadOnlyMemory<float> embedding, Option<Expression<Func<TRow, bool>>> predicate,
        int depth) where TRow : class
        => from index in table.Vector.ToFin(Fault.Of(DataReason.Unsupported, (Row: table.Descriptor.ObjectType, Index: nameof(SqliteTable.Vector))))
           from sized in Fault.Unless(embedding.Length == index.Dimensions, DataReason.Invalid, (Row: table.Descriptor.ObjectType, index.Dimensions, embedding.Length))
           let query = SqliteStorage.Bytes(embedding)
           select new Func<DataConnection, IO<Seq<(long Row, double Score)>>>(db => IO
               .liftAsync(env => (index.Kind is VectorIndexKind.Hnsw && predicate.IsSome
                       ? predicate.Fold(db.GetTable<TRow>().AsQueryable(), static (rows, test) => rows.Where(test)).Measured(table.RowId, index, query, depth)
                       : Within(db, predicate, table.RowId).Fold(Probed(db, index, query, int.Min(depth, 4096)), static (matches, rows) => matches.Where(row => rows.Contains(row.RowId))))
                   .OrderBy(static row => row.Distance)
                   .Select(static row => new { row.RowId, row.Distance })
                   .ToArrayAsync(env.Token))
               .Map(found => toSeq(found).Map(hit => (hit.RowId, SearchIndex.Similarity(index.Metric, hit.Distance)))));

    private static IQueryable<VectorRow> Probed(DataConnection db, SqliteVector index, byte[] query, long depth)
        => db.GetTable<VectorRow>().TableName(index.Name).Where(row => Sql.Expr<bool>($"{row.Embedding} MATCH {query}") && row.K == depth);

    private static IQueryable<VectorRow> Measured<TRow>(this IQueryable<TRow> rows, string rowId, SqliteVector index, byte[] query, int depth) where TRow : class {
        string column = index.Column.ColumnName;
        string distance = $"vec_distance_{index.Distance}({{0}}, {{1}})";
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

    // --- [FILTERS]

    private static Option<IQueryable<long>> Within<TRow>(DataConnection db, Option<Expression<Func<TRow, bool>>> predicate, string rowId) where TRow : class
        => predicate.Map(test => db.GetTable<TRow>().Where(test).Select(row => Sql.TableField<TRow, long>(row, rowId)));
}
