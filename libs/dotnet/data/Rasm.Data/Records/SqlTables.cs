using System.Collections.Generic;
using System.Data.Common;
using System.Globalization;
using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using System.Text;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.Internal.SqlProvider;
using LinqToDB.Mapping;
using Rasm.Traversals;

namespace Rasm.Data.Records;

// --- [MODELS] --------------------------------------------------------------------------

public sealed class Upsert<TRow> where TRow : class {
    private readonly ISqlBuilder _names;
    private readonly Seq<ColumnDescriptor> _columns;
    private readonly Seq<(ColumnDescriptor Column, DbDataType Type)> _bindings;
    private readonly Seq<ColumnDescriptor> _keys;
    private readonly string _insert;
    private readonly int _batch;

    public Upsert(DataConnection db, Seq<ColumnDescriptor> keys = default) {
        EntityDescriptor entity = db.MappingSchema.GetEntityDescriptor(typeof(TRow));
        _names = db.DataProvider.CreateSqlBuilder(db.MappingSchema, db.Options);
        _columns = toSeq(entity.Columns).Filter(static column => !column.SkipOnInsert).Strict();
        _bindings = _columns.Map(static column => (column, column.GetConvertedDbDataType())).Strict();
        _keys = keys.IsEmpty ? entity.PrimaryKey : keys;
        _insert = _names.BuildObjectName(new StringBuilder(), entity.Name).ToString();
        BulkCopyOptions options = db.Options.BulkCopyOptions;
        int capacity = (options.MaxParametersForBatch ?? short.MaxValue - 1) / int.Max(1, _columns.Count);
        _batch = int.Max(1, int.Min(options.MaxBatchSize ?? capacity, capacity));
    }

    public Option<string> Overwriting
        => _columns
            .Filter(column => !column.SkipOnUpdate && !_keys.Exists(key => key.MemberInfo == column.MemberInfo))
            .Map(column => Quoted(column.ColumnName))
            .Map(static name => $"{name} = EXCLUDED.{name}") switch {
                { IsEmpty: true } => None,
                var assignments => Some($"DO UPDATE SET {string.Join(", ", assignments)}"),
            };

    public string Quoted(string column) => _names.ConvertInline(column, ConvertType.NameToQueryField);

    public Seq<(string Sql, DataParameter[] Cells)> Into(Seq<TRow> rows, Option<string> conflict = default, Option<string> tail = default,
        [CallerMemberName] string operation = "") {
        string target = conflict.IsSome ? $"{_insert} AS stored" : _insert;
        string suffix = conflict.Map(clause => $" ON CONFLICT ({Listed(_keys)}) {clause}").IfNone("") + tail.Map(static clause => $" {clause}").IfNone("");
        int width = _bindings.Count;
        Lazy<string> statement = new(() => Statement(_batch));
        return width is 0
            ? rows.Map<(string Sql, DataParameter[] Cells)>(_ => ($"/* {operation} */ INSERT INTO {target} DEFAULT VALUES{suffix}", []))
            : toSeq((conflict.IsSome ? SqlTables.Keyed(_keys, rows) : rows).AsEnumerable().Chunk(_batch)).Map<(string Sql, DataParameter[] Cells)>(chunk => (
                Sql: chunk.Length == _batch ? statement.Value : Statement(chunk.Length),
                Cells: [.. chunk.SelectMany((held, row) => _bindings.Map((binding, at) => new DataParameter(
                    Parameter(row * width + at), binding.Column.GetProviderValue(held), binding.Type)))]));

        string Statement(int count) => $"/* {operation} */ INSERT INTO {target} ({Listed(_columns)}) VALUES {string.Join(", ",
            Enumerable.Range(0, count).Select(row => $"({string.Join(", ", Enumerable.Range(row * width, width).Select(at => $"@{Parameter(at)}"))})"))}{suffix}";
    }

    private static string Parameter(int index) => string.Create(CultureInfo.InvariantCulture, $"p{index}");

    private string Listed(Seq<ColumnDescriptor> columns) => string.Join(", ", columns.Map(column => Quoted(column.ColumnName)));
}

// --- [SERVICES] ------------------------------------------------------------------------

public static class SqlTables {
    public static Fin<Func<DataConnection, IO<Seq<TRow>>>> Select<TRow>(MappingSchema mapping, Option<Filter<TRow>> where, Seq<(ColumnRef<TRow> Column, SortOrder Order)> order,
        Option<int> limit) where TRow : class
        => (Fault.Unless(limit.ForAll(static count => count >= 1), DataReason.Invalid, (Row: typeof(TRow), Limit: limit)),
                where.Traverse(term => term.Predicate(mapping)).As(),
                order.Traverse(key => mapping.GetEntityDescriptor(typeof(TRow)).Described(key.Column.MemberName)).As())
            .Apply((_, predicate, _) => (Func<DataConnection, IO<Seq<TRow>>>)(db => Statement(
                typeof(TRow),
                token => limit
                    .Fold(
                        order.Fold(
                            predicate.Fold<IQueryable<TRow>>(db.GetTable<TRow>().TagQuery(nameof(Select)), static (rows, held) => rows.Where(held)),
                            static (rows, key) => key.Order switch {
                                SortOrder.Ascending => rows.ThenOrBy(key.Column.Selector),
                                SortOrder.Descending => rows.ThenOrByDescending(key.Column.Selector),
                            }),
                        static (rows, count) => rows.Take(count))
                    .ToArrayAsync(token))
                .Map(static rows => toSeq(rows))))
            .As();

    public static Func<DataConnection, IO<Seq<TResult>>> Query<TResult>(Func<IDataContext, IQueryable<TResult>> build)
        => db => Statement(typeof(TResult), token => build(db).ToArrayAsync(token)).Map(static rows => toSeq(rows));

    public static Func<DataConnection, IO<TResult>> Query<TRow, TResult>(Func<IDataContext, IQueryable<TRow>> build,
        Func<IAsyncEnumerable<TRow>, CancellationToken, ValueTask<TResult>> consume)
        => db => IO.liftVAsync(env => consume(build(db).AsAsyncEnumerable(), env.Token));

    public static IO<long> Copy<TRow>(DataConnection db, IAsyncEnumerable<TRow> rows) where TRow : class
        => Statement(typeof(TRow), token => db.BulkCopyAsync(db.Options.BulkCopyOptions with { BulkCopyType = BulkCopyType.ProviderSpecific }, rows, token))
            .Map(static copied => copied.RowsCopied);

    internal static IO<long> Insert<TSource, TRow>(DataConnection db, Func<IDataContext, IQueryable<TSource>> source, Expression<Func<TSource, TRow>> project) where TRow : class
        => Statement(typeof(TRow), token => source(db).TagQuery(nameof(Insert)).InsertAsync(db.GetTable<TRow>(), project, token)).Map(static count => (long)count);

    public static Fin<Func<DataConnection, IO<long>>> Update<TRow>(MappingSchema mapping, Filter<TRow> where, Seq<FieldUpdate<TRow>> updates,
        Func<IQueryable<TRow>, IO<long>, IO<long>>? count = null) where TRow : class
        => (where.Predicate(mapping), updates.Traverse(update => update.Assignment(mapping)).As())
            .Apply((predicate, assignments) => (Func<DataConnection, IO<long>>)(db => assignments.IsEmpty
                ? IO.pure(0L)
                : Run(db.GetTable<TRow>().TagQuery(nameof(Update)).Where(predicate),
                    rows => Statement(
                        typeof(TRow),
                        token => assignments.Fold(rows.AsUpdatable(), static (updatable, assign) => assign(updatable)).UpdateAsync(token))
                        .Map(static changed => (long)changed),
                    count)))
            .As();

    public static Fin<Func<DataConnection, IO<long>>> Delete<TRow>(MappingSchema mapping, Filter<TRow> where,
        Func<IQueryable<TRow>, IO<long>, IO<long>>? count = null) where TRow : class
        => where
            .Predicate(mapping)
            .Map(predicate => (Func<DataConnection, IO<long>>)(db => Delete(db.GetTable<TRow>().TagQuery(nameof(Delete)).Where(predicate), count)));

    public static IO<long> Delete<TRow>(IQueryable<TRow> rows, Func<IQueryable<TRow>, IO<long>, IO<long>>? count = null) where TRow : class
        => Run(rows, selected => Statement(typeof(TRow), token => selected.DeleteAsync(token)).Map(static changed => (long)changed), count);

    private static IO<long> Run<TRow>(IQueryable<TRow> rows, Func<IQueryable<TRow>, IO<long>> change, Func<IQueryable<TRow>, IO<long>, IO<long>>? count)
        => count is { } counted ? counted(rows, change(rows)) : change(rows);

    internal static Fin<Func<DataConnection, IO<long>>> Write<TRow>(MappingSchema mapping, WriteMode mode, Seq<TRow> rows, SqlProviderFlags provider) where TRow : class {
        Seq<ColumnDescriptor> keys = mapping.GetEntityDescriptor(typeof(TRow)).PrimaryKey;
        bool merge = provider.IsUpsertWithMergeLoweringSupported;
        bool conflict = mode is WriteMode.Upsert || (mode is WriteMode.Merge && !merge);
        BulkCopyType copy = mode is WriteMode.Insert ? BulkCopyType.MultipleRows : BulkCopyType.ProviderSpecific;
        Func<DataConnection, IO<long>> run = rows.IsEmpty
            ? static _ => IO.pure(0L)
            : (mode, merge) switch {
                (WriteMode.Insert or WriteMode.BulkCopy, _) => db => Statement(
                        typeof(TRow),
                        token => db.BulkCopyAsync(db.Options.BulkCopyOptions with { BulkCopyType = copy }, rows, token))
                    .Map(static copied => copied.RowsCopied),
                (WriteMode.Upsert, _) or (WriteMode.Merge, false) => db => Upserted(db, new Upsert<TRow>(db, keys), rows),
                (WriteMode.Merge, true) => db => Statement(typeof(TRow), token => db.GetTable<TRow>().UpsertAsync(Keyed(keys, rows), static spec => spec, token))
                    .Map(static count => (long)count),
                (WriteMode.Update, true) => db => Statement(typeof(TRow), token => db.GetTable<TRow>().UpsertAsync(Keyed(keys, rows), static spec => spec.SkipInsert(), token))
                    .Map(static count => (long)count),
                (WriteMode.Update, false) => db => Each(Keyed(keys, rows), (row, token) => db.UpdateAsync(row, token: token)),
                (WriteMode.Delete, _) => db => Each(Keyed(keys, rows), (row, token) => db.DeleteAsync(row, token: token)),
            };
        return Fault
            .Unless(
                mode is WriteMode.Insert or WriteMode.BulkCopy || (!keys.IsEmpty && !(conflict && keys.Exists(static key => key.SkipOnInsert))),
                DataReason.Invalid,
                (Row: typeof(TRow), Mode: mode, Keys: keys.Map(static key => key.MemberName)))
            .Map(_ => run);
    }

    private static IO<long> Upserted<TRow>(DataConnection db, Upsert<TRow> upsert, Seq<TRow> rows) where TRow : class
        => upsert.Into(rows, Some(upsert.Overwriting.IfNone("DO NOTHING")), operation: nameof(Write))
            .FoldM(0L, (count, statement) => Statement(typeof(TRow), token => db.ExecuteAsync(statement.Sql, token, statement.Cells)).Map(changed => count + changed));

    private static IO<long> Each<TRow>(Seq<TRow> rows, Func<TRow, CancellationToken, Task<int>> step) where TRow : class
        => rows.FoldM(0L, (count, row) => Statement(typeof(TRow), token => step(row, token)).Map(changed => count + changed));

    private static IO<TResult> Statement<TResult>(Type row, Func<CancellationToken, Task<TResult>> run)
        => IO.liftAsync(env => run(env.Token)).MapFail(error => error.Exception
            .Filter(static thrown => !HasDbException(thrown))
            .Bind(LinqFault)
            .Map<Error>(found => Fault.Of(found.Reason, row, inner: error))
            .IfNone(error));

    internal static Option<(DataReason Reason, object Subject)> LinqFault(Exception thrown)
        => thrown switch {
            LinqToDB.Common.LinqToDBConvertException => Some((Reason: DataReason.Corrupt, Subject: (object)thrown.GetType())),
            LinqToDBException => Some((Reason: DataReason.Invalid, Subject: (object)thrown.GetType())),
            _ => Optional(thrown.InnerException).Bind(LinqFault),
        };

    internal static Seq<TRow> Keyed<TRow>(Seq<ColumnDescriptor> keys, Seq<TRow> rows) where TRow : class
        => toSeq(rows
            .Rev()
            .DistinctBy(row => Key(keys, row))
            .Reverse())
            .Strict();

    public static Seq<object?> Key<TRow>(Seq<ColumnDescriptor> keys, TRow row) where TRow : class
        => keys.Map(key => key.GetProviderValue(row) switch {
            byte[] bytes => toSeq(bytes),
            ImmutableArray<byte> bytes => bytes.IsDefault ? Seq<byte>() : toSeq(bytes),
            ReadOnlyMemory<byte> memory => toSeq(memory.ToArray()),
            Memory<byte> memory => toSeq(memory.ToArray()),
            var value => value,
        }).Strict();

    private static bool HasDbException(Exception thrown) => thrown is DbException || (thrown.InnerException is { } inner && HasDbException(inner));
}
