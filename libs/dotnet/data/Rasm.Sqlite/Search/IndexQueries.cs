using System.Linq.Expressions;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.DataProvider.SQLite;
using Rasm.Sqlite.Schema;
using Rasm.Storage.Records;
using Rasm.Traversals;

namespace Rasm.Sqlite.Search;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class IndexQueries {
    internal static IO<Unit> Rebuild(DataConnection db, SqliteTable table) {
        return from words in table.Lexical.Traverse(Reindex).As()
               from vectors in table.Vector.ToSeq().Bind(vector => vector.Refill(table.Descriptor.Name.Name, table.RowId)).MapM(db.Executed)
               select unit;

        IO<Unit> Reindex(SqliteLexical lexical) => IO.liftAsync(env => db.FTS5RebuildAsync(lexical.Rows(db), env.Token).ToUnit());
    }

    // --- [LEXICAL]

    internal static Fin<Func<DataConnection, IO<Seq<(long Row, double Score)>>>> Worded<TRow>(SqliteTable table, Expression<Func<TRow, long>> rowId,
        Seq<(string Text, bool IsPhrase, bool IsExcluded)> lexemes, Option<Expression<Func<TRow, bool>>> predicate, int depth) where TRow : class
        => from index in table.Lexical.ToFin(Fault.Of(StorageReason.Unsupported, (Row: table.Descriptor.ObjectType, Index: nameof(SqliteTable.Lexical))))
           let match = string.Join(' ', lexemes
               .OrderBy(static lexeme => lexeme.IsExcluded)
               .Select(static lexeme => lexeme.IsExcluded ? $"NOT {lexeme.Text.Quoted()}" : lexeme.Text.Quoted()))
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

    // --- [VECTOR]

    internal static Fin<Func<DataConnection, IO<Seq<(long Row, double Score)>>>> Embedded<TRow>(bool hasExtension, SqliteTable table, Expression<Func<TRow, long>> rowId,
        ReadOnlyMemory<float> embedding, Option<Expression<Func<TRow, bool>>> predicate, VectorSearchMode searchMode, int depth) where TRow : class
        => from index in table.Vector.ToFin(Fault.Of(StorageReason.Unsupported, (Row: table.Descriptor.ObjectType, Index: nameof(SqliteTable.Vector))))
           from loaded in Fault.Unless(hasExtension, StorageReason.Unavailable, (Row: table.Descriptor.ObjectType, Extension: "vec0"))
           from sized in Fault.Unless(embedding.Length == index.Dimensions, StorageReason.Invalid, (Row: table.Descriptor.ObjectType, index.Dimensions, embedding.Length))
           let query = SqliteStorage.Bytes(embedding)
           let vector = index.Column.Value<TRow, byte[]>()
           let present = index.Column.IsNotNull<TRow>()
           let distance = $"vec_distance_{index.Distance}({{0}}, {{1}})"
           let scan = searchMode is VectorSearchMode.Exact || predicate.IsSome || depth > 4096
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
               .Map(found => toSeq(found).Map(hit => (hit.RowId, SearchIndex.Similarity(index.Metric, hit.Distance)))));
}
