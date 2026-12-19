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

namespace Rasm.Data.Records;

// --- [MODELS] --------------------------------------------------------------------------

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
            : toSeq((conflict.IsSome ? SqlTables.Keyed(_plan.Keys, rows) : rows).AsEnumerable().Chunk(_batch)).Map<(string Sql, DataParameter[] Cells)>(chunk => (
                Sql: chunk.Length == _batch ? statement.Value : Statement(chunk.Length),
                Cells: [.. chunk.SelectMany((held, row) => _plan.InsertColumns.Map((binding, at) => new DataParameter(
                    SqlTables.Parameter(row * width + at), binding.Column.GetProviderValue(held), binding.Type)))]));

        string Statement(int count) => $"/* {operation} */ INSERT INTO {target} ({_plan.InsertColumnList}) VALUES {string.Join(", ",
            Enumerable.Range(0, count).Select(row => $"({string.Join(", ",
                Enumerable.Range(row * width, width).Select(at => SqlDialect.Parameter(_names, SqlTables.Parameter(at))))})"))}{suffix}";
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public static class SqlTables {
    public static Fin<Func<DataConnection, IO<Seq<TRow>>>> Select<TRow>(MappingSchema mapping, Option<Filter<TRow>> where, Seq<(ColumnRef<TRow> Column, SortOrder Order)> order,
        Option<int> limit) where TRow : class
        => (Fault.Unless(limit.ForAll(static count => count >= 1) && order.ForAll(static key => Enum.IsDefined(key.Order)), DataReason.Invalid, (Row: typeof(TRow), Limit: limit, Order: order)),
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

    public static Fin<Func<DataConnection, IO<Seq<TRow>>>> Select<TRow>(MappingSchema mapping, Option<Filter<TRow>> where, Seq<RowSort<TRow>> order,
        Option<RowCursor<TRow>> after, Option<int> limit) where TRow : class {
        EntityDescriptor entity = mapping.GetEntityDescriptor(typeof(TRow));
        return from valid in Fault.Unless(
                   limit.ForAll(static count => count >= 1)
                       && order.ForAll(static key => Enum.IsDefined(key.Order) && Enum.IsDefined(key.Nulls))
                       && order.Map(static key => key.Column.MemberName).Distinct().Count == order.Count,
                   DataReason.Invalid,
                   (Row: typeof(TRow), Limit: limit, Order: order))
               from descriptors in order.Traverse(key => entity.Described(key.Column.MemberName)).As()
               from sortable in order
                   .Zip(descriptors, static (sort, descriptor) => (Sort: sort, Descriptor: descriptor))
                   .Traverse(entry => Fault.Unless(
                       !entry.Sort.Column.IsTextualExact(entry.Descriptor, mapping),
                       DataReason.Unsupported,
                       (Row: typeof(TRow), Column: entry.Sort.Column.MemberName)))
                   .As()
               from predicate in @where.Traverse(term => term.Predicate(mapping)).As()
               from seek in after.Traverse(cursor => SeekPredicate(entity, mapping, order, descriptors, cursor)).As()
               let sorts = order.Zip(descriptors, static (sort, descriptor) => (Sort: sort, Nullable: sort.Column.IsNullable(descriptor))).Strict()
               select (Func<DataConnection, IO<Seq<TRow>>>)(db => Statement(
                   typeof(TRow),
                   token => limit
                       .Fold(
                           Ordered(
                               seek.Fold(
                                   predicate.Fold<IQueryable<TRow>>(db.GetTable<TRow>().TagQuery(nameof(Select)), static (rows, held) => rows.Where(held)),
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

    public static Fin<Func<DataConnection, IO<long>>> Count<TRow>(MappingSchema mapping, Option<Filter<TRow>> where) where TRow : class
        => where
            .Traverse(term => term.Predicate(mapping))
            .As()
            .Map(static predicate => (Func<DataConnection, IO<long>>)(db => Statement(
                typeof(TRow),
                token => predicate
                    .Fold<IQueryable<TRow>>(db.GetTable<TRow>().TagQuery(nameof(Count)), static (rows, held) => rows.Where(held))
                    .LongCountAsync(token))));

    public static Fin<Func<DataConnection, IO<bool>>> Exists<TRow>(MappingSchema mapping, Option<Filter<TRow>> where) where TRow : class
        => where
            .Traverse(term => term.Predicate(mapping))
            .As()
            .Map(static predicate => (Func<DataConnection, IO<bool>>)(db => Statement(
                typeof(TRow),
                token => predicate
                    .Fold<IQueryable<TRow>>(db.GetTable<TRow>().TagQuery(nameof(Exists)), static (rows, held) => rows.Where(held))
                    .AnyAsync(token))));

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

    internal static Fin<Func<DataConnection, IO<long>>> Write<TRow>(MappingSchema mapping, WriteMode mode, Seq<TRow> rows, SqlDialect dialect) where TRow : class {
        EntityDescriptor entity = mapping.GetEntityDescriptor(typeof(TRow));
        Seq<ColumnDescriptor> keys = entity.PrimaryKey;
        bool merge = dialect.Provider.SqlProviderFlags.IsUpsertWithMergeLoweringSupported;
        bool conflict = mode is WriteMode.Upsert || (mode is WriteMode.Merge && !merge);
        BulkCopyType copy = mode is WriteMode.Insert ? BulkCopyType.MultipleRows : BulkCopyType.ProviderSpecific;
        Fin<Unit> dialectReady = (mode, merge) switch {
            (WriteMode.Update, false) => dialect.UpdateFromValues("", "", "", "", "", "")
                .Bind(_ => keys.Exists(static key => key.CanBeNull) ? dialect.NullSafeEquals("", "").Map(static _ => unit) : unit),
            (WriteMode.Delete, _) when keys.Count > 1 => dialect.RowValuesIn("", "").Map(static _ => unit),
            _ => unit,
        };
        Func<DataConnection, IO<long>> run = rows.IsEmpty
            ? static _ => IO.pure(0L)
            : (mode, merge) switch {
                (WriteMode.Insert or WriteMode.BulkCopy, _) => db => Statement(
                        typeof(TRow),
                        token => db.BulkCopyAsync(db.Options.BulkCopyOptions with { BulkCopyType = copy }, rows, token))
                    .Map(static copied => copied.RowsCopied),
                (WriteMode.Upsert, _) or (WriteMode.Merge, false) => db => Upserted(db, new Upsert<TRow>(db, keys), rows),
                (WriteMode.Merge, true) => db => Merged(db, keys, rows, skipInsert: false),
                (WriteMode.Update, true) => db => Merged(db, keys, rows, skipInsert: true),
                (WriteMode.Update, false) => db => UpdatedSet(db, dialect, keys, rows),
                (WriteMode.Delete, _) => db => DeletedSet(db, dialect, keys, rows),
            };
        return Fault
            .Unless(
                Enum.IsDefined(mode) && (mode is WriteMode.Insert or WriteMode.BulkCopy || (!keys.IsEmpty && !(conflict && keys.Exists(static key => key.SkipOnInsert)))),
                DataReason.Invalid,
                (Row: typeof(TRow), Mode: mode, Keys: keys.Map(static key => key.MemberName)))
            .Bind(_ => dialectReady)
            .Map(_ => run);
    }

    private static IO<long> Upserted<TRow>(DataConnection db, Upsert<TRow> upsert, Seq<TRow> rows) where TRow : class
        => upsert.Into(rows, Some(upsert.Overwriting.IfNone("DO NOTHING")), operation: nameof(Write))
            .FoldM(0L, (count, statement) => Statement(typeof(TRow), token => db.ExecuteAsync(statement.Sql, token, statement.Cells)).Map(changed => count + changed));

    private static IO<long> Merged<TRow>(DataConnection db, Seq<ColumnDescriptor> keys, Seq<TRow> rows, bool skipInsert) where TRow : class {
        ISqlBuilder names = db.DataProvider.CreateSqlBuilder(db.MappingSchema, db.Options);
        TablePlan plan = TablePlan.For<TRow>(db, names, keys);
        int width = skipInsert ? plan.KeyColumns.Count + plan.UpdateColumns.Count : plan.InsertColumns.Count;
        int batch = plan.BatchSize(width);
        return toSeq(Keyed(keys, rows).AsEnumerable().Chunk(batch))
            .FoldM(0L, (count, chunk) => Statement(
                typeof(TRow),
                token => skipInsert
                    ? db.GetTable<TRow>().UpsertAsync(chunk, static spec => spec.SkipInsert(), token)
                    : db.GetTable<TRow>().UpsertAsync(chunk, static spec => spec, token))
                .Map(changed => count + changed));
    }

    private static IO<long> UpdatedSet<TRow>(DataConnection db, SqlDialect dialect, Seq<ColumnDescriptor> keys, Seq<TRow> rows) where TRow : class {
        ISqlBuilder names = db.DataProvider.CreateSqlBuilder(db.MappingSchema, db.Options);
        TablePlan plan = TablePlan.For<TRow>(db, names, keys);
        Seq<(ColumnDescriptor Column, DbDataType Type, string Quoted)> bound = plan.KeyColumns + plan.UpdateColumns;
        Seq<string> assignments = (plan.UpdateColumns.IsEmpty ? Seq(plan.KeyColumns[0]) : plan.UpdateColumns)
            .Map(static column => $"{column.Quoted} = _v.{column.Quoted}");
        Fin<string> joinFin = plan.KeyColumns
            .Traverse<Fin, string>(key => key.Column.CanBeNull
                ? dialect.NullSafeEquals($"_t.{key.Quoted}", $"_v.{key.Quoted}")
                : $"_t.{key.Quoted} = _v.{key.Quoted}")
            .As()
            .Map(static parts => string.Join(" AND ", parts));
        string columnList = string.Join(", ", bound.Map(static column => column.Quoted));
        string setList = string.Join(", ", assignments);
        int width = bound.Count;
        int batch = plan.BatchSize(width);
        return IO.lift(joinFin).Bind(join => toSeq(Keyed(keys, rows).AsEnumerable().Chunk(batch)).FoldM(0L, (count, chunk) => {
            string tuples = string.Join(", ", Enumerable.Range(0, chunk.Length).Select(row => $"({string.Join(", ",
                Enumerable.Range(row * width, width).Select(at => SqlDialect.Parameter(names, Parameter(at))))})"));
            DataParameter[] cells = [.. chunk.SelectMany((held, row) => bound.Map((column, at) => new DataParameter(
                Parameter(row * width + at), column.Column.GetProviderValue(held), column.Type)))];
            return IO.lift(dialect.UpdateFromValues(nameof(Write), plan.TableName, columnList, setList, tuples, join))
                .Bind(sql => Statement(typeof(TRow), token => db.ExecuteAsync(sql, token, cells)).Map(changed => count + changed));
        }));
    }

    private static IO<long> DeletedSet<TRow>(DataConnection db, SqlDialect dialect, Seq<ColumnDescriptor> keys, Seq<TRow> rows) where TRow : class {
        ISqlBuilder names = db.DataProvider.CreateSqlBuilder(db.MappingSchema, db.Options);
        TablePlan plan = TablePlan.For<TRow>(db, names, keys);
        int width = plan.KeyColumns.Count;
        int batch = plan.BatchSize(width);
        Seq<(object?[] Values, bool HasNull)> keyed = Keyed(keys, rows)
            .Map(row => {
                object?[] values = [.. plan.KeyColumns.Map(column => column.Column.GetProviderValue(row))];
                return (Values: values, HasNull: System.Array.Exists(values, static value => value is null));
            })
            .Strict();
        Seq<object?[]> nonNull = keyed.Filter(static item => !item.HasNull).Map(static item => item.Values).Strict();
        Seq<object?[]> withNull = keyed.Filter(static item => item.HasNull).Map(static item => item.Values).Strict();
        return from dense in DeleteNonNull(nonNull)
               from sparse in DeleteWithNulls(withNull)
               select dense + sparse;

        IO<long> DeleteNonNull(Seq<object?[]> items)
            => items.IsEmpty
                ? IO.pure(0L)
                : toSeq(items.AsEnumerable().Chunk(batch)).FoldM(0L, (count, chunk) => {
                    DataParameter[] cells = [.. chunk.SelectMany((values, row) => plan.KeyColumns.Map((column, at) => new DataParameter(
                        Parameter(row * width + at), values[at], column.Type)))];
                    Fin<string> predicateFin = width is 1
                        ? $"{plan.KeyColumns[0].Quoted} IN ({string.Join(", ", Enumerable.Range(0, chunk.Length).Select(at => SqlDialect.Parameter(names, Parameter(at))))})"
                        : dialect.RowValuesIn(
                            plan.KeyColumnList,
                            string.Join(", ", Enumerable.Range(0, chunk.Length).Select(row => $"({string.Join(", ",
                                Enumerable.Range(row * width, width).Select(at => SqlDialect.Parameter(names, Parameter(at))))})")));
                    return IO.lift(predicateFin)
                        .Bind(predicate => Statement(typeof(TRow), token => db.ExecuteAsync($"/* {nameof(Write)} */ DELETE FROM {plan.TableName} WHERE {predicate}", token, cells))
                            .Map(changed => count + changed));
                });

        IO<long> DeleteWithNulls(Seq<object?[]> items)
            => items.IsEmpty
                ? IO.pure(0L)
                : toSeq(items.AsEnumerable().Chunk(batch)).FoldM(0L, (count, chunk) => {
                    (Seq<DataParameter> cells, Seq<string> disjuncts) = toSeq(chunk).Fold(
                        (Cells: Seq<DataParameter>(), Disjuncts: Seq<string>()),
                        (rowState, values) => {
                            (Seq<DataParameter> nextCells, Seq<string> parts) = plan.KeyColumns.Zip(toSeq(values)).Fold(
                                (rowState.Cells, Parts: Seq<string>()),
                                (cellState, entry) => entry.Second is { } held
                                    ? (
                                        Cells: cellState.Cells.Add(new DataParameter(Parameter(cellState.Cells.Count), held, entry.First.Type)),
                                        Parts: cellState.Parts.Add($"{entry.First.Quoted} = {SqlDialect.Parameter(names, Parameter(cellState.Cells.Count))}"))
                                    : (cellState.Cells, Parts: cellState.Parts.Add($"{entry.First.Quoted} IS NULL")));
                            return (nextCells, rowState.Disjuncts.Add($"({string.Join(" AND ", parts)})"));
                        });
                    string sql = $"/* {nameof(Write)} */ DELETE FROM {plan.TableName} WHERE {string.Join(" OR ", disjuncts)}";
                    return Statement(typeof(TRow), token => db.ExecuteAsync(sql, token, [.. cells])).Map(changed => count + changed);
                });
    }

    private static Fin<Expression<Func<TRow, bool>>> SeekPredicate<TRow>(EntityDescriptor entity, MappingSchema mapping, Seq<RowSort<TRow>> order,
        Seq<ColumnDescriptor> descriptors, RowCursor<TRow> cursor) where TRow : class {
        Seq<ColumnDescriptor> primaryKey = entity.PrimaryKey;
        bool stable = !order.IsEmpty
            && !primaryKey.IsEmpty
            && primaryKey.ForAll(pk => order.Exists(sort => string.Equals(sort.Column.MemberName, pk.MemberName, StringComparison.Ordinal)));
        ParameterExpression row = Expression.Parameter(typeof(TRow), "row");
        return Fault
            .Unless(
                stable && cursor.Values.Count == order.Count,
                DataReason.Invalid,
                (Row: typeof(TRow), Order: order.Map(static sort => sort.Column.MemberName), Cursor: cursor.Values.Map(static entry => entry.Column.MemberName)))
            .Bind(_ => order
                .Zip(descriptors, static (sort, descriptor) => (Sort: sort, Descriptor: descriptor))
                .Zip(cursor.Values, static (left, right) => (left.Sort, left.Descriptor, CursorColumn: right.Column, right.Value))
                .Traverse(entry => Term(entry.Sort, entry.Descriptor, entry.CursorColumn, entry.Value))
                .As())
            .Map(terms => {
                (Option<Expression> _, Seq<Expression> disjuncts) = terms.Fold(
                    (Prefix: Option<Expression>.None, Disjuncts: Seq<Expression>()),
                    static (state, term) => (
                        Prefix: Some(state.Prefix.Match(Some: prior => Expression.AndAlso(prior, term.Equal), None: () => term.Equal)),
                        Disjuncts: term.After.Match(
                            Some: tail => state.Disjuncts.Add(state.Prefix.Match(Some: prior => Expression.AndAlso(prior, tail), None: () => tail)),
                            None: () => state.Disjuncts)));
                Expression body = disjuncts.Head
                    .Map(first => disjuncts.Tail.Fold(first, Expression.OrElse))
                    .IfNone(static () => Expression.Constant(false));
                return Expression.Lambda<Func<TRow, bool>>(body, row);
            });

        Fin<(Expression Equal, Option<Expression> After)> Term(RowSort<TRow> sort, ColumnDescriptor descriptor, ColumnRef<TRow> column, Option<FilterValue> value) {
            if (column != sort.Column)
                return Fault.Of(DataReason.Invalid, (Row: typeof(TRow), Expected: sort.Column.MemberName, Actual: column.MemberName));
            if (sort.Column.IsTextualExact(descriptor, mapping, value))
                return Fault.Of(DataReason.Unsupported, (Row: typeof(TRow), Column: sort.Column.MemberName, Value: value));
            if (value.Match(Some: held => !sort.Column.MatchesKind(held), None: () => !sort.Column.IsNullable(descriptor)))
                return Fault.Of(DataReason.Invalid, (Row: typeof(TRow), Column: sort.Column.MemberName, Value: value));

            Fin<Expression> equal = value.Match<Fin<Expression>>(
                Some: held => sort.Column.Compared(row, CompareOp.Eq, held, mapping),
                None: () => StoreMapping.IsNull(sort.Column.Access(row)));
            Fin<Option<Expression>> strictlyAfter = value.Match<Fin<Option<Expression>>>(
                Some: held => sort.Column
                    .SeekCompared(row, sort.Order switch { SortOrder.Ascending => CompareOp.Gt, SortOrder.Descending => CompareOp.Lt }, held, mapping)
                    .Map(compared => Some<Expression>(sort.Nulls is NullOrder.Last && sort.Column.IsNullable(descriptor)
                        ? Expression.OrElse(compared, StoreMapping.IsNull(sort.Column.Access(row)))
                        : compared)),
                None: () => sort.Nulls switch {
                    NullOrder.First => Some(StoreMapping.IsNotNull(sort.Column.Access(row))),
                    NullOrder.Last => None,
                });
            return (equal, strictlyAfter).Apply(static (eq, after) => (Equal: eq, After: after)).As();
        }
    }

    private static Sql.NullsPosition Nulls(NullOrder policy, bool nullable)
        => (nullable, policy) switch {
            (false, _) => Sql.NullsPosition.None,
            (true, NullOrder.First) => Sql.NullsPosition.First,
            (true, NullOrder.Last) => Sql.NullsPosition.Last,
        };

    internal static string Parameter(int index) => string.Create(CultureInfo.InvariantCulture, $"p{index}");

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

    internal int BatchSize(int width) {
        int capacity = ParameterBudget / int.Max(1, width);
        return int.Max(1, int.Min(MaxBatchSize, capacity));
    }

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
        Seq<(ColumnDescriptor Column, DbDataType Type, string Quoted)> insertColumns = toSeq(entity.Columns)
            .Filter(static column => !column.SkipOnInsert)
            .Map(column => (column, column.GetConvertedDbDataType(), SqlDialect.Quote(names, column.ColumnName)))
            .Strict();
        Seq<(ColumnDescriptor Column, DbDataType Type, string Quoted)> keyColumns = keys
            .Map(column => (column, column.GetConvertedDbDataType(), SqlDialect.Quote(names, column.ColumnName)))
            .Strict();
        Seq<(ColumnDescriptor Column, DbDataType Type, string Quoted)> updateColumns = toSeq(entity.Columns)
            .Filter(column => !column.SkipOnUpdate && !keys.Exists(key => key.MemberInfo == column.MemberInfo))
            .Map(column => (column, column.GetConvertedDbDataType(), SqlDialect.Quote(names, column.ColumnName)))
            .Strict();
        Option<string> overwriting = insertColumns
            .Filter(column => !column.Column.SkipOnUpdate && !keys.Exists(key => key.MemberInfo == column.Column.MemberInfo))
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
    }
}
