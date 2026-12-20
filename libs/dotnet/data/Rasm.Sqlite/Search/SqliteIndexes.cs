using System.Linq.Expressions;
using System.Reflection;
using LinqToDB;
using LinqToDB.Data;
using LinqToDB.DataProvider.SQLite;
using LinqToDB.Mapping;
using Rasm.Sqlite.Schema;
using Rasm.Storage.Records;

namespace Rasm.Sqlite.Search;

// --- [MODELS] ------------------------------------------------------------------------

internal sealed record IndexRow(long RowId);

internal sealed record VectorRow(long RowId, byte[] Embedding, double Distance, long K);

internal sealed record SqliteLexical(string Name, Seq<(ColumnDescriptor Column, double Weight)> Columns) {
    private static readonly MethodInfo s_bm25 = ((Func<ISQLiteExtensions?, IndexRow, double[], double>)SQLiteExtensions.FTS5bm25).Method;

    internal Expression<Func<IndexRow, double>> Score { get; } = Scored(Columns);

    internal string Rebuild => $"INSERT INTO {Name.Quoted()}({Name.Quoted()}) VALUES('rebuild')";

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
        => [
            $"DELETE FROM {Name.Quoted()}",
            $"INSERT INTO {Name.Quoted()}(rowid, embedding) SELECT {rowId.Quoted()}, {Column.ColumnName.Quoted()} "
            + $"FROM {table.Quoted()} WHERE {Column.ColumnName.Quoted()} IS NOT NULL",
        ];

    internal string MembershipFindings(string table, string rowId)
        => $"""
            SELECT {Name.Quoted('\'')}, 'row ' || rowid || ' of ' || {table.Quoted('\'')} || ' is not indexed'
            FROM (SELECT {rowId.Quoted()} AS rowid FROM {table.Quoted()} WHERE {Column.ColumnName.Quoted()} IS NOT NULL EXCEPT SELECT rowid FROM {Name.Quoted()})
            UNION ALL
            SELECT {Name.Quoted('\'')}, 'row ' || rowid || ' has no vector in ' || {table.Quoted('\'')}
            FROM (SELECT rowid FROM {Name.Quoted()} EXCEPT SELECT {rowId.Quoted()} FROM {table.Quoted()} WHERE {Column.ColumnName.Quoted()} IS NOT NULL)
            """;
}
