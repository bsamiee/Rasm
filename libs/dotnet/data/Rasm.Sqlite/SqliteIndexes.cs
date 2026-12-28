using System.Globalization;
using System.Linq.Expressions;
using System.Reflection;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.DataProvider.SQLite;
using LinqToDB.Mapping;
using Rasm.Sqlite.Schema;
using Rasm.Storage.Records;

namespace Rasm.Sqlite;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record IndexRow(long RowId);

internal sealed record VectorRow(long RowId, byte[] Embedding, double Distance, long K);

internal sealed record SqliteLexical(string Name, Seq<(ColumnDescriptor Column, double Weight)> Columns) {
    private static readonly MethodInfo s_bm25 = ((Func<ISQLiteExtensions?, IndexRow, double[], double>)SQLiteExtensions.FTS5bm25).Method;

    internal Expression<Func<IndexRow, double>> Score { get; } = Scored(Columns);

    internal string Command(string command, Option<int> rank = default)
        => rank.Match(
            Some: value => string.Create(CultureInfo.InvariantCulture, $"INSERT INTO {Name.Quoted()}({Name.Quoted()}, rank) VALUES({command.Quoted('\'')}, {value})"),
            None: () => $"INSERT INTO {Name.Quoted()}({Name.Quoted()}) VALUES({command.Quoted('\'')})");

    internal ITable<IndexRow> Rows(DataConnection db) => db.GetTable<IndexRow>().TableName(Name);

    private static Expression<Func<IndexRow, double>> Scored(Seq<(ColumnDescriptor Column, double Weight)> columns) {
        ParameterExpression row = Expression.Parameter(typeof(IndexRow), "row");
        Expression weights = Expression.NewArrayInit(typeof(double), columns.Map(static entry => Expression.Constant(entry.Weight)).AsEnumerable());
        return Expression.Lambda<Func<IndexRow, double>>(
            Expression.Negate(Expression.Call(s_bm25, Expression.Constant(value: null, typeof(ISQLiteExtensions)), row, weights)),
            row);
    }
}

internal sealed record SqliteVector(string Name, ColumnDescriptor Column, int Dimensions, VectorMetric Metric, string Distance) {
    internal Seq<string> Refill(string table, string rowId)
        => [$"DELETE FROM {Name.Quoted()}", $"INSERT INTO {Name.Quoted()}(rowid, embedding) {Source(table, rowId)}"];

    internal string MembershipFindings(string table, string rowId)
        => $"""
            SELECT {Name.Quoted('\'')}, 'row ' || rowid || ' of ' || {table.Quoted('\'')} || ' is not indexed'
            FROM (SELECT rowid FROM ({Source(table, rowId)}) EXCEPT SELECT rowid FROM {Name.Quoted()})
            UNION ALL
            SELECT {Name.Quoted('\'')}, 'row ' || rowid || ' has no vector in ' || {table.Quoted('\'')}
            FROM (SELECT rowid FROM {Name.Quoted()} EXCEPT SELECT rowid FROM ({Source(table, rowId)}))
            """;

    private string Source(string table, string rowId)
        => $"SELECT {rowId.Quoted()} AS rowid, {Column.ColumnName.Quoted()} FROM {table.Quoted()} WHERE {Column.ColumnName.Quoted()} IS NOT NULL";
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class IndexQueries {
    private const int MaximumNeighbors = 4096;

    internal static Fin<Func<DataConnection, IO<Seq<(long Row, double Score)>>>> Worded<TRow>(SqliteTable table, Expression<Func<TRow, long>> rowId,
        Seq<(string Text, bool IsPhrase, bool IsExcluded)> lexemes, Option<Expression<Func<TRow, bool>>> predicate, int depth) where TRow : class
        => from index in table.Lexical.ToFin(Fault.Of(StorageReason.Unsupported, (Row: table.Descriptor.ObjectType, Index: nameof(SqliteTable.Lexical))))
           let words = lexemes.Partition(static lexeme => lexeme.IsExcluded)
           from positive in Fault.Unless(!words.Second.IsEmpty, StorageReason.Unsupported, lexemes)
           let match = string.Join(' ', words.Second.Map(static term => term.Text.Quoted()))
               + (words.First.IsEmpty ? "" : $" NOT ({string.Join(" OR ", words.First.Map(static term => term.Text.Quoted()))})")
           select new Func<DataConnection, IO<Seq<(long Row, double Score)>>>(db => IO
               .liftAsync(env => predicate
                   .Map(test => db.GetTable<TRow>().Where(test).Select(rowId))
                   .Fold(
                       index.Rows(db).Where(row => Sql.Ext.SQLite().Match(row, match)),
                       static (matches, rows) => matches.Where(row => rows.Contains(row.RowId)))
                   .Select(StoreMapping.Project(index.Score, static (row, score) => new { row.RowId, Score = score }))
                   .OrderByDescending(static hit => hit.Score)
                   .ThenBy(static hit => hit.RowId)
                   .Take(depth)
                   .ToArrayAsync(env.Token))
               .Map(static found => toSeq(found).Map(static hit => (hit.RowId, hit.Score))));

    internal static Fin<Func<DataConnection, IO<Seq<(long Row, double Score)>>>> Embedded<TRow>(bool hasExtension, SqliteTable table, Expression<Func<TRow, long>> rowId,
        ReadOnlyMemory<float> embedding, Option<Expression<Func<TRow, bool>>> predicate, VectorSearchMode searchMode, int depth) where TRow : class
        => from index in table.Vector.ToFin(Fault.Of(StorageReason.Unsupported, (Row: table.Descriptor.ObjectType, Index: nameof(SqliteTable.Vector))))
           from loaded in Fault.Unless(hasExtension, StorageReason.Unavailable, (Row: table.Descriptor.ObjectType, Extension: "vec0"))
           from sized in Fault.Unless(embedding.Length == index.Dimensions, StorageReason.Invalid, (Row: table.Descriptor.ObjectType, index.Dimensions, embedding.Length))
           let query = SqliteStorage.Bytes(embedding)
           let vector = index.Column.Value<TRow, byte[]>()
           let present = index.Column.IsNotNull<TRow>()
           let distance = $"vec_distance_{index.Distance}({{0}}, {{1}})"
           let scan = searchMode is VectorSearchMode.Exact || predicate.IsSome || depth > MaximumNeighbors
           select new Func<DataConnection, IO<Seq<(long Row, double Score)>>>(db => IO
               .liftAsync(env => (scan
                       ? predicate
                           .Fold(db.GetTable<TRow>().AsQueryable(), static (rows, test) => rows.Where(test))
                           .Where(present)
                           .Select(StoreMapping.Project(rowId, vector, (id, cell) => new { RowId = id, Distance = Sql.Expr<double>(distance, cell, query) }))
                           .OrderBy(static row => row.Distance)
                           .ThenBy(static row => row.RowId)
                           .Take(depth)
                       : db.GetTable<VectorRow>().TableName(index.Name)
                           .Where(row => Sql.Expr<bool>($"{row.Embedding} MATCH {query}") && row.K == depth)
                           .OrderBy(static row => row.Distance)
                           .Select(static row => new { row.RowId, row.Distance }))
                   .ToArrayAsync(env.Token))
               .Map(found => toSeq(found.OrderBy(static hit => hit.Distance).ThenBy(static hit => hit.RowId)
                   .Select(hit => (hit.RowId, SearchIndex.Similarity(index.Metric, hit.Distance))))));
}
