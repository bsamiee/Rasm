using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Data.Common;
using System.Globalization;
using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using System.Text;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.Internal.Common;
using LinqToDB.Internal.SqlProvider;
using LinqToDB.Mapping;
using LinqToDB.SqlQuery;
using Rasm.Traversals;

namespace Rasm.Storage.Records;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class Upsert<TRow> where TRow : class {
    private readonly ISqlBuilder _names;
    private readonly TablePlan _plan;
    private readonly int _batch;

    public Upsert(DataConnection db, Seq<ColumnDescriptor> keys = default) {
        _names = db.DataProvider.CreateSqlBuilder(db.MappingSchema, db.Options);
        _plan = TablePlan.For<TRow>(db, _names, keys);
        _batch = _plan.BatchSize(_plan.InsertColumns.Count);
    }

    public Option<string> Overwriting => _plan.OverwritingClause;

    public string Quoted(string column) => SqlDialect.Quote(_names, column);

    public Seq<(string Sql, DataParameter[] Cells)> Into(Seq<TRow> rows, Option<string> conflict = default, Option<string> tail = default,
        [CallerMemberName] string operation = "") {
        string target = conflict.IsSome ? $"{_plan.TableName} AS stored" : _plan.TableName;
        string suffix = conflict.Map(clause => $" ON CONFLICT ({_plan.KeyColumnList}) {clause}").IfNone("") + tail.Map(static clause => $" {clause}").IfNone("");
        int width = _plan.InsertColumns.Count;
        Lazy<string> statement = new(() => Statement(_batch));
        return width is 0
            ? rows.Map<(string Sql, DataParameter[] Cells)>(_ => ($"/* {operation} */ INSERT INTO {target} DEFAULT VALUES{suffix}", []))
            : toSeq((conflict.IsSome ? SqlTables.Keyed(_plan.Keys, rows) : rows).AsEnumerable().Chunk(_batch)).Map(chunk => (
                Sql: chunk.Length == _batch ? statement.Value : Statement(chunk.Length),
                Cells: SqlTables.Parameters(chunk, _plan.InsertColumns, static (row, column, _) => column.GetProviderValue(row))));

        string Statement(int count)
            => $"/* {operation} */ INSERT INTO {target} ({_plan.InsertColumnList}) VALUES {SqlTables.ValueRows(_names, count, width)}{suffix}";
    }
}

internal sealed record TablePlan(
    string TableName,
    Seq<ColumnDescriptor> Keys,
    Seq<(ColumnDescriptor Column, DbDataType Type, string Quoted)> InsertColumns,
    Seq<(ColumnDescriptor Column, DbDataType Type, string Quoted)> KeyColumns,
    Seq<(ColumnDescriptor Column, DbDataType Type, string Quoted)> UpdateColumns,
    string InsertColumnList,
    string KeyColumnList,
    Option<string> OverwritingClause,
    int ParameterBudget,
    int MaxBatchSize) {
    private sealed record TablePlanKey(
        int MappingConfigurationId,
        Type ProviderType,
        string ProviderName,
        Type RowType,
        SqlObjectName TableName,
        Seq<string> KeyMembers,
        int? MaxParametersForBatch,
        int? MaxBatchSize);

    private static readonly ConditionalWeakTable<MappingSchema, ConcurrentDictionary<TablePlanKey, TablePlan>> s_cache = [];

    internal int BatchSize(int width)
        => int.Min(MaxBatchSize, ParameterBudget / int.Max(1, width)) is > 0 and var capacity
            ? capacity
            : Fault.Of(StorageReason.Invalid, (Table: TableName, Columns: width, ParameterBudget, MaxBatchSize)).Throw<int>();

    internal static TablePlan For<TRow>(DataConnection db, ISqlBuilder names, Seq<ColumnDescriptor> keys) where TRow : class {
        EntityDescriptor entity = db.MappingSchema.GetEntityDescriptor(typeof(TRow));
        Seq<ColumnDescriptor> resolvedKeys = keys.IsEmpty ? entity.PrimaryKey : keys;
        BulkCopyOptions options = db.Options.BulkCopyOptions;
        TablePlanKey key = new(
            ((IConfigurationID)db.MappingSchema).ConfigurationID,
            db.DataProvider.GetType(),
            db.DataProvider.Name,
            typeof(TRow),
            entity.Name,
            resolvedKeys.Map(static column => column.MemberName).Strict(),
            options.MaxParametersForBatch,
            options.MaxBatchSize);
        ConcurrentDictionary<TablePlanKey, TablePlan> plans = s_cache.GetOrCreateValue(db.MappingSchema);
        return plans.GetOrAdd(key, static (_, source) => Build(source.entity, source.names, source.resolvedKeys, source.options), (entity, names, resolvedKeys, options));
    }

    private static TablePlan Build(EntityDescriptor entity, ISqlBuilder names, Seq<ColumnDescriptor> keys, BulkCopyOptions options) {
        Seq<(ColumnDescriptor Column, DbDataType Type, string Quoted)> columns = toSeq(entity.Columns).Map(Bind).Strict();
        Seq<(ColumnDescriptor Column, DbDataType Type, string Quoted)> keyColumns = keys.Map(Bind).Strict();
        Seq<(ColumnDescriptor Column, DbDataType Type, string Quoted)> insertColumns = columns.Filter(static item => !item.Column.SkipOnInsert).Strict();
        Seq<(ColumnDescriptor Column, DbDataType Type, string Quoted)> updateColumns = columns.Filter(item => !item.Column.SkipOnUpdate && !Key(item.Column)).Strict();
        Option<string> overwriting = insertColumns
            .Filter(item => !item.Column.SkipOnUpdate && !Key(item.Column))
            .Map(static column => $"{column.Quoted} = EXCLUDED.{column.Quoted}") switch {
                { IsEmpty: true } => None,
                var assignments => Some($"DO UPDATE SET {string.Join(", ", assignments)}"),
            };
        string tableName = names.BuildObjectName(new StringBuilder(), entity.Name).ToString();
        int parameterBudget = options.MaxParametersForBatch ?? short.MaxValue - 1;
        int maxBatchSize = options.MaxBatchSize ?? int.MaxValue;
        return new TablePlan(
            tableName,
            keys,
            insertColumns,
            keyColumns,
            updateColumns,
            string.Join(", ", insertColumns.Map(static column => column.Quoted)),
            string.Join(", ", keyColumns.Map(static column => column.Quoted)),
            overwriting,
            parameterBudget,
            maxBatchSize);

        bool Key(ColumnDescriptor column) => keys.Exists(key => key.MemberInfo == column.MemberInfo);

        (ColumnDescriptor Column, DbDataType Type, string Quoted) Bind(ColumnDescriptor column)
            => (column, column.GetConvertedDbDataType(), SqlDialect.Quote(names, column.ColumnName));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SqlTables {

    // --- [QUERIES]

    public static Fin<Func<DataConnection, IO<Seq<TRow>>>> Select<TRow>(MappingSchema mapping, RowQuery<TRow> query,
        Func<DataConnection, IQueryable<TRow>>? source = null, Func<EntityDescriptor, Seq<ColumnDescriptor>>? uniqueKey = null) where TRow : class {
        EntityDescriptor entity = mapping.GetEntityDescriptor(typeof(TRow));
        return from valid in Fault.Unless(
                   query.Limit.ForAll(static count => count >= 1)
                       && query.Order.ForAll(static key => Enum.IsDefined(key.Order) && Enum.IsDefined(key.Nulls))
                       && (query.After.IsNone || query.Order.Map(static key => key.Column).Distinct().Count == query.Order.Count),
                   StorageReason.Invalid,
                   (Row: typeof(TRow), query.Limit, query.Order))
               from descriptors in query.Order.Traverse(key => entity.Described(key.Column)).As()
               from predicate in query.Where.Traverse(term => term.Predicate(mapping)).As()
               from seek in query.After.Traverse(cursor =>
                   SeekPredicate(mapping, uniqueKey?.Invoke(entity) ?? (source is null ? entity.PrimaryKey : []), query.Order, descriptors, cursor)).As()
               let sorts = query.Order.Zip(descriptors, static (sort, descriptor) => (Sort: sort, Nullable: sort.Column.IsNullable(descriptor))).Strict()
               select (Func<DataConnection, IO<Seq<TRow>>>)(db => Statement(
                   typeof(TRow),
                   token => query.Limit
                       .Fold(
                           Ordered(
                               seek.Fold(
                                   predicate.Fold(Source(db, source), static (rows, held) => rows.Where(held)),
                                   static (rows, held) => rows.Where(held)),
                               sorts),
                           static (rows, count) => rows.Take(count))
                       .ToArrayAsync(token))
                   .Map(static rows => toSeq(rows)));
    }

    public static IQueryable<TRow> Ordered<TRow>(IQueryable<TRow> source, Seq<(RowSort<TRow> Sort, bool Nullable)> keys) where TRow : class
        => keys.Head.Match(
            Some: first => {
                IOrderedQueryable<TRow> initial = first.Sort.Order switch {
                    SortOrder.Ascending => source.OrderBy(first.Sort.Column.Selector, Nulls(first.Sort.Nulls, first.Nullable)),
                    SortOrder.Descending => source.OrderByDescending(first.Sort.Column.Selector, Nulls(first.Sort.Nulls, first.Nullable)),
                };
                return keys.Tail.Fold(initial, static (ordered, next) => next.Sort.Order switch {
                    SortOrder.Ascending => ordered.ThenBy(next.Sort.Column.Selector, Nulls(next.Sort.Nulls, next.Nullable)),
                    SortOrder.Descending => ordered.ThenByDescending(next.Sort.Column.Selector, Nulls(next.Sort.Nulls, next.Nullable)),
                });
            },
            None: () => source);

    public static Fin<Func<DataConnection, IO<long>>> Count<TRow>(MappingSchema mapping, Option<Filter<TRow>> where,
        Func<DataConnection, IQueryable<TRow>>? source = null) where TRow : class
        => Filtered(mapping, where, source, static (rows, token) => rows.LongCountAsync(token));

    public static Fin<Func<DataConnection, IO<bool>>> Exists<TRow>(MappingSchema mapping, Option<Filter<TRow>> where,
        Func<DataConnection, IQueryable<TRow>>? source = null) where TRow : class
        => Filtered(mapping, where, source, static (rows, token) => rows.AnyAsync(token));

    private static Fin<Func<DataConnection, IO<TResult>>> Filtered<TRow, TResult>(MappingSchema mapping, Option<Filter<TRow>> where,
        Func<DataConnection, IQueryable<TRow>>? source, Func<IQueryable<TRow>, CancellationToken, Task<TResult>> read,
        [CallerMemberName] string operation = "") where TRow : class
        => where.Traverse(term => term.Predicate(mapping)).As().Map(predicate =>
            (Func<DataConnection, IO<TResult>>)(db => Statement(
                typeof(TRow),
                token => read(predicate.Fold(Source(db, source, operation), static (rows, filter) => rows.Where(filter)), token))));

    private static IQueryable<TRow> Source<TRow>(DataConnection db, Func<DataConnection, IQueryable<TRow>>? source,
        [CallerMemberName] string operation = "") where TRow : class
        => source is null ? db.GetTable<TRow>().TagQuery(operation) : source(db);

    public static Func<DataConnection, IO<Seq<TResult>>> Query<TResult>(Func<IDataContext, IQueryable<TResult>> build)
        => db => Statement(typeof(TResult), token => build(db).ToArrayAsync(token)).Map(static rows => toSeq(rows));

    public static Func<DataConnection, IO<TResult>> Query<TRow, TResult>(Func<IDataContext, IQueryable<TRow>> build,
        Func<IAsyncEnumerable<TRow>, CancellationToken, ValueTask<TResult>> consume) {
        return db => IO.liftVAsync(env => consume(RowsAsync(build(db), env.Token), env.Token));

        static async IAsyncEnumerable<TRow> RowsAsync(IQueryable<TRow> rows, [EnumeratorCancellation] CancellationToken token) {
            await foreach (TRow row in rows.AsAsyncEnumerable().WithCancellation(token).ConfigureAwait(false))
                yield return row;
        }
    }

    private static Fin<Expression<Func<TRow, bool>>> SeekPredicate<TRow>(MappingSchema mapping, Seq<ColumnDescriptor> uniqueKey, Seq<RowSort<TRow>> order,
        Seq<ColumnDescriptor> descriptors, RowCursor<TRow> cursor) where TRow : class {
        bool stable = !order.IsEmpty
            && !uniqueKey.IsEmpty
            && uniqueKey.ForAll(key => descriptors.Exists(column => column.MemberInfo.HasSameMetadataDefinitionAs(key.MemberInfo)));
        ParameterExpression row = Expression.Parameter(typeof(TRow), "row");
        return Fault
            .Unless(
                stable && cursor.Values.Count == order.Count,
                StorageReason.Invalid,
                (Row: typeof(TRow), Order: order.Map(static sort => sort.Column.MemberName), Cursor: cursor.Values.Map(static entry => entry.Column.MemberName)))
            .Bind(_ => order
                .Zip(descriptors, static (sort, descriptor) => (Sort: sort, Descriptor: descriptor))
                .Zip(cursor.Values, static (left, right) => (left.Sort, left.Descriptor, CursorColumn: right.Column, right.Value))
                .Traverse(entry => Term(entry.Sort, entry.Descriptor, entry.CursorColumn, entry.Value))
                .As())
            .Map(terms => Expression.Lambda<Func<TRow, bool>>(
                terms.Rev().Fold(Option<Expression>.None, static (remaining, term) => {
                    Option<Expression> tied = remaining.Map<Expression>(next => Expression.AndAlso(term.Equal, next));
                    return term.After.Fold(tied, static (same, later) => Some(same.Map<Expression>(tail => Expression.OrElse(later, tail)).IfNone(later)));
                }).IfNone(static () => Expression.Constant(false)),
                row));

        Fin<(Expression Equal, Option<Expression> After)> Term(RowSort<TRow> sort, ColumnDescriptor descriptor, ColumnRef<TRow> column, Option<FilterValue> value) {
            MemberExpression access = sort.Column.Access(row);
            bool nullable = sort.Column.IsNullable(descriptor);
            return column != sort.Column
                ? Fault.Of(StorageReason.Invalid, (Row: typeof(TRow), Expected: sort.Column.MemberName, Actual: column.MemberName))
                : sort.Column.IsTextualExact(descriptor, mapping) || (nullable && sort.Nulls is NullOrder.ProviderDefault)
                    ? Fault.Of(StorageReason.Unsupported, (Row: typeof(TRow), Column: sort.Column.MemberName, sort.Nulls))
                    : value.Match(
                        Some: held => sort.Column.Seek(row, descriptor, sort.Order, held, mapping)
                            .Map(term => (term.Equal, After: Some(sort.Nulls is NullOrder.Last && nullable
                                ? Expression.OrElse(term.After, StoreMapping.IsNull(access))
                                : term.After))),
                        None: () => nullable
                            ? (Equal: StoreMapping.IsNull(access), After: sort.Nulls is NullOrder.First ? Some(StoreMapping.IsNotNull(access)) : None)
                            : Fault.Of(StorageReason.Invalid, (Row: typeof(TRow), Column: sort.Column.MemberName, Value: value)));
        }
    }

    private static Sql.NullsPosition Nulls(NullOrder policy, bool nullable)
        => (nullable, policy) switch {
            (false, _) or (_, NullOrder.ProviderDefault) => Sql.NullsPosition.None,
            (true, NullOrder.First) => Sql.NullsPosition.First,
            (true, NullOrder.Last) => Sql.NullsPosition.Last,
        };

    // --- [WRITES]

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

    internal static Fin<Func<DataConnection, IO<long>>> Write<TRow>(MappingSchema mapping, WriteMode mode, Seq<TRow> rows, SqlDialect dialect) where TRow : class {
        EntityDescriptor entity = mapping.GetEntityDescriptor(typeof(TRow));
        Seq<ColumnDescriptor> keys = entity.PrimaryKey;
        bool merge = dialect.Provider.SqlProviderFlags.IsUpsertWithMergeLoweringSupported;
        bool conflict = mode is WriteMode.Upsert || (mode is WriteMode.Merge && !merge);
        BulkCopyType copy = mode is WriteMode.Insert ? BulkCopyType.MultipleRows : BulkCopyType.ProviderSpecific;
        Fin<Unit> dialectReady = (mode, merge) switch {
            (WriteMode.Update, false) => dialect.KeyedStatements(mode),
            (WriteMode.Delete, _) when keys.Count > 1 => dialect.KeyedStatements(mode),
            _ => unit,
        };
        return Fault.Unless(
                Enum.IsDefined(mode) && (mode is WriteMode.Insert or WriteMode.BulkCopy || (!keys.IsEmpty && !(conflict && keys.Exists(static key => key.SkipOnInsert)))),
                StorageReason.Invalid, (Row: typeof(TRow), Mode: mode, Keys: keys.Map(static key => key.MemberName)))
            .Bind(_ => dialectReady)
            .Map<Func<DataConnection, IO<long>>>(_ => rows.IsEmpty
                ? static _ => IO.pure(0L)
                : (mode, merge) switch {
                    (WriteMode.Insert or WriteMode.BulkCopy, _) => db => Statement(typeof(TRow),
                        token => db.BulkCopyAsync(db.Options.BulkCopyOptions with { BulkCopyType = copy }, rows, token)).Map(static copied => copied.RowsCopied),
                    (WriteMode.Upsert, _) or (WriteMode.Merge, false) => db => Upserted(db, new Upsert<TRow>(db, keys), rows),
                    _ => db => KeyedWrite(db, dialect, keys, rows, mode, merge),
                });
    }

    private static IO<long> Upserted<TRow>(DataConnection db, Upsert<TRow> upsert, Seq<TRow> rows) where TRow : class
        => Sum(upsert.Into(rows, Some(upsert.Overwriting.IfNone("DO NOTHING")), operation: nameof(Write)),
            statement => Statement(typeof(TRow), token => db.ExecuteAsync(statement.Sql, token, statement.Cells)));

    private static IO<long> KeyedWrite<TRow>(DataConnection db, SqlDialect dialect, Seq<ColumnDescriptor> keys, Seq<TRow> rows, WriteMode mode, bool merge)
        where TRow : class {
        ISqlBuilder names = db.DataProvider.CreateSqlBuilder(db.MappingSchema, db.Options);
        TablePlan plan = TablePlan.For<TRow>(db, names, keys);
        Seq<TRow> keyed = Keyed(keys, rows);
        return (mode, merge) switch {
            (WriteMode.Merge, true) => Merged(plan.InsertColumns.Count),
            (WriteMode.Update, true) => Merged(plan.KeyColumns.Count + plan.UpdateColumns.Count),
            (WriteMode.Update, false) => UpdatedSet(db, dialect, names, plan, keyed),
            (WriteMode.Delete, _) => DeletedSet(db, dialect, names, plan, keyed),
            _ => IO.fail<long>(Fault.Of(StorageReason.Unsupported, (Row: typeof(TRow), Mode: mode))),
        };

        IO<long> Merged(int width)
            => Sum(keyed.Chunk(plan.BatchSize(width)), chunk => Statement(
                typeof(TRow),
                token => mode is WriteMode.Update
                    ? db.GetTable<TRow>().UpsertAsync(chunk, static spec => spec.SkipInsert(), token)
                    : db.GetTable<TRow>().UpsertAsync(chunk, static spec => spec, token)));
    }

    private static IO<long> UpdatedSet<TRow>(DataConnection db, SqlDialect dialect, ISqlBuilder names, TablePlan plan, Seq<TRow> rows) where TRow : class {
        Seq<(ColumnDescriptor Column, DbDataType Type, string Quoted)> bound = plan.KeyColumns + plan.UpdateColumns;
        string set = string.Join(", ", (plan.UpdateColumns.IsEmpty ? Seq(plan.KeyColumns[0]) : plan.UpdateColumns)
            .Map(static column => $"{column.Quoted} = _v.{column.Quoted}"));
        string fields = string.Join(", ", bound.Map(static column => column.Quoted));
        int width = bound.Count;
        string join = string.Join(" AND ", plan.KeyColumns.Map(key => key.Column.CanBeNull
            ? dialect.NullSafeEquals($"_t.{key.Quoted}", $"_v.{key.Quoted}")
            : $"_t.{key.Quoted} = _v.{key.Quoted}"));
        return Sum(rows.Chunk(plan.BatchSize(width)), chunk => Statement(typeof(TRow), token => db.ExecuteAsync(
            dialect.UpdateFromValues(nameof(Write), plan.TableName, fields, set, ValueRows(names, chunk.Length, width), join), token,
            Parameters(chunk, bound, static (row, column, _) => column.GetProviderValue(row)))));
    }

    private static IO<long> DeletedSet<TRow>(DataConnection db, SqlDialect dialect, ISqlBuilder names, TablePlan plan, Seq<TRow> rows) where TRow : class {
        int width = plan.KeyColumns.Count;
        int batch = plan.BatchSize(width);
        ILookup<bool, object?[]> keyed = rows.AsEnumerable()
            .Select(row => plan.KeyColumns.Select(column => column.Column.GetProviderValue(row)).ToArray())
            .ToLookup(static values => System.Array.Exists(values, static value => value is null));
        return from dense in Sum(keyed[false].Chunk(batch), DeleteDense)
               from sparse in Sum(keyed[true].Chunk(batch), DeleteSparse)
               select dense + sparse;

        IO<int> DeleteDense(object?[][] chunk)
            => Delete(width is 1
                ? $"{plan.KeyColumns[0].Quoted} IN ({string.Join(", ", Enumerable.Range(0, chunk.Length).Select(at => SqlDialect.Parameter(names, Parameter(at))))})"
                : dialect.RowValuesIn(plan.KeyColumnList, ValueRows(names, chunk.Length, width)),
                Parameters(chunk, plan.KeyColumns, static (values, _, at) => values[at]));

        IO<int> DeleteSparse(object?[][] chunk) {
            Seq<Seq<(string Sql, Option<DataParameter> Cell)>> bound = toSeq(chunk).Map((values, row) =>
                plan.KeyColumns.Map((column, at) => BindKey(column, values[at], row * width + at)).Strict()).Strict();
            return Delete(string.Join(" OR ", bound.Map(static parts => $"({string.Join(" AND ", parts.Map(static part => part.Sql))})")),
                [.. bound.Bind(static parts => parts.Map(static part => part.Cell).Somes())]);
        }

        IO<int> Delete(string predicate, DataParameter[] cells)
            => Statement(typeof(TRow), token => db.ExecuteAsync($"/* {nameof(Write)} */ DELETE FROM {plan.TableName} WHERE {predicate}", token, cells));

        (string Sql, Option<DataParameter> Cell) BindKey((ColumnDescriptor Column, DbDataType Type, string Quoted) column, object? value, int at) {
            string name = Parameter(at);
            return value is null
                ? ($"{column.Quoted} IS NULL", None)
                : ($"{column.Quoted} = {SqlDialect.Parameter(names, name)}", Some(new DataParameter(name, value, column.Type)));
        }
    }

    private static IO<long> Sum<T>(IEnumerable<T> batches, Func<T, IO<int>> write)
        => batches.FoldM(0L, (total, batch) => write(batch).Map(affected => total + affected));

    // --- [STATEMENTS]

    internal static string ValueRows(ISqlBuilder names, int count, int width)
        => string.Join(", ", Enumerable.Range(0, count).Select(row =>
            $"({string.Join(", ", Enumerable.Range(row * width, width).Select(index => SqlDialect.Parameter(names, Parameter(index))))})"));

    internal static DataParameter[] Parameters<T>(T[] rows, Seq<(ColumnDescriptor Column, DbDataType Type, string Quoted)> columns,
        Func<T, ColumnDescriptor, int, object?> value) {
        int width = columns.Count;
        return [.. rows.SelectMany((row, ordinal) => columns.Map((column, offset) => new DataParameter(
            Parameter(ordinal * width + offset), value(row, column.Column, offset), column.Type)))];
    }

    internal static string Parameter(int index) => string.Create(CultureInfo.InvariantCulture, $"p{index}");

    private static IO<TResult> Statement<TResult>(Type row, Func<CancellationToken, Task<TResult>> run)
        => IO.liftAsync(env => run(env.Token)).MapFail(error => error.Exception
            .Filter(static thrown => !HasDbException(thrown))
            .Bind(LinqFault)
            .Map<Error>(found => Fault.Of(found.Reason, row, inner: error))
            .IfNone(error));

    internal static Option<(StorageReason Reason, object Subject)> LinqFault(Exception thrown)
        => thrown switch {
            LinqToDB.Common.LinqToDBConvertException => Some((Reason: StorageReason.Corrupt, Subject: (object)thrown.GetType())),
            LinqToDBException => Some((Reason: StorageReason.Invalid, Subject: (object)thrown.GetType())),
            _ => Optional(thrown.InnerException).Bind(LinqFault),
        };

    private static bool HasDbException(Exception thrown) => thrown is DbException || (thrown.InnerException is { } inner && HasDbException(inner));

    // --- [KEYS]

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
}
