using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Data.Common;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Linq.Expressions;
using System.Numerics;
using System.Reflection;
using System.Runtime.InteropServices;
using ClickHouse.Driver;
using ClickHouse.Driver.ADO;
using ClickHouse.Driver.ADO.Parameters;
using ClickHouse.Driver.Copy;
using ClickHouse.Driver.Tcp;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.DataProvider.ClickHouse;
using LinqToDB.Interceptors;
using LinqToDB.Mapping;
using NodaTime;
using Rasm.Data.Records;
using Rasm.Traversals;

namespace Rasm.Data.Server.ClickHouse;

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class CommandOptionsInterceptor(Option<string> queryId, Option<int> mutationsSync) : CommandInterceptor {
    public override DbCommand CommandInitialized(CommandEventData eventData, DbCommand command) {
        if (command is ClickHouseCommand ch) {
            _ = queryId.Iter(id => ch.QueryId = id);
            _ = mutationsSync.Iter(sync => ch.CustomSettings["mutations_sync"] = sync);
        }

        return command;
    }
}

internal sealed class ClickHouseDatabase : IAsyncDisposable {
    private static readonly ConcurrentDictionary<(int MappingId, Type Row), bool> s_typedInsertEligible = new();

    private readonly DataOptions _rows;
    private readonly bool _ownsSource;
    private int _disposed;

    internal ClickHouseDatabase(ClickHouseDataSource source, bool ownsSource, MappingSchema mapping, StoreSchema schema, HashMap<Type, TableLayout> layouts,
        int keyBatchSize, int insertBatchSize, bool writable)
        => (Source, _ownsSource, Mapping, Schema, Layouts, KeyBatchSize, InsertBatchSize, Writable, _rows) = (
            source,
            ownsSource,
            mapping,
            schema,
            layouts,
            keyBatchSize,
            insertBatchSize,
            writable,
            new DataOptions().UseMappingSchema(mapping).UseConnectionFactory(ClickHouseTypes.Provider, _ => source.CreateConnection()));

    internal ClickHouseDataSource Source { get; }

    internal MappingSchema Mapping { get; }

    internal StoreSchema Schema { get; }

    internal HashMap<Type, TableLayout> Layouts { get; }

    internal int KeyBatchSize { get; }

    internal int InsertBatchSize { get; }

    internal bool Writable { get; }

    internal IO<DataConnection> Rows => IO.lift(() => new DataConnection(_rows));

    internal IO<DataConnection> RowsWith(Option<string> queryId = default, Option<int> mutationsSync = default)
        => queryId.IsNone && mutationsSync.IsNone
            ? Rows
            : IO.lift(() => {
                DataConnection connection = new(_rows);
                connection.AddInterceptor(new CommandOptionsInterceptor(queryId, mutationsSync));
                return connection;
            });

    internal IO<DataConnection> Reconciliation
        => IO.lift(() => new DataConnection(_rows.UseConnectionFactory(ClickHouseTypes.Provider,
            _ => new ClickHouseConnection(new ClickHouseClientSettings(Source.Settings) { UseSession = true, SessionId = null }))));

    public ValueTask DisposeAsync()
        => Interlocked.Exchange(ref _disposed, 1) is 0 && _ownsSource
            ? Source.DisposeAsync()
            : ValueTask.CompletedTask;

    internal IO<long> CopyRows<TRow>(IEnumerable<TRow> rows) where TRow : class {
        EntityDescriptor entity = Mapping.GetEntityDescriptor(typeof(TRow));
        Seq<ColumnDescriptor> writable = toSeq(entity.Columns).Filter(static column => !column.SkipOnInsert).Strict();
        return from table in IO.lift(ClickHouseTypes.TableName(entity))
               from validColumns in IO.lift(writable.Traverse(static column => ClickHouseTypes.ValidateIdentifier(column.ColumnName)).As())
               from nonEmpty in IO.lift(Fault.Unless(!writable.IsEmpty, DataReason.Invalid, (Row: typeof(TRow), Columns: validColumns)))
               from copied in IO.liftAsync(env => InsertBatchAsync(table, writable, rows, env.Token))
               select copied;
    }

    internal IO<long> CopyStream<TRow>(IAsyncEnumerable<TRow> rows) where TRow : class {
        EntityDescriptor entity = Mapping.GetEntityDescriptor(typeof(TRow));
        Seq<ColumnDescriptor> writable = toSeq(entity.Columns).Filter(static column => !column.SkipOnInsert).Strict();
        return from table in IO.lift(ClickHouseTypes.TableName(entity))
               from validColumns in IO.lift(writable.Traverse(static column => ClickHouseTypes.ValidateIdentifier(column.ColumnName)).As())
               from nonEmpty in IO.lift(Fault.Unless(!writable.IsEmpty, DataReason.Invalid, (Row: typeof(TRow), Columns: validColumns)))
               from copied in IO.liftAsync(async env => {
                   List<TRow> buffer = new(InsertBatchSize);
                   long total = 0L;
                   await foreach (TRow row in rows.WithCancellation(env.Token).ConfigureAwait(false)) {
                       buffer.Add(row);
                       if (buffer.Count >= InsertBatchSize) {
                           total += await InsertBatchAsync(table, writable, buffer, env.Token).ConfigureAwait(false);
                           buffer.Clear();
                       }
                   }

                   if (buffer.Count > 0)
                       total += await InsertBatchAsync(table, writable, buffer, env.Token).ConfigureAwait(false);
                   return total;
               })
               select copied;
    }

    private Task<long> InsertBatchAsync<TRow>(string table, Seq<ColumnDescriptor> writable, IEnumerable<TRow> rows, CancellationToken token)
        where TRow : class {
        IClickHouseClient client = Source.GetClient();
        InsertOptions options = new() { BatchSize = InsertBatchSize };
        bool typed = s_typedInsertEligible.GetOrAdd(
            (((LinqToDB.Internal.Common.IConfigurationID)Mapping).ConfigurationID, typeof(TRow)),
            _ => IsTypedInsertEligible<TRow>(writable));
        if (typed) {
            client.RegisterBinaryInsertType<TRow>();
            return client.InsertBinaryAsync(table, rows, options, token);
        }

        string[] columns = [.. writable.Map(static column => ClickHouseTypes.Quoted(column.ColumnName))];
        ColumnDescriptor[] descriptors = [.. writable];
        IEnumerable<object?[]> projected = rows.Select(row => {
            object?[] cells = new object?[descriptors.Length];
            for (int index = 0; index < descriptors.Length; index++)
                cells[index] = descriptors[index].GetProviderValue(row);
            return cells;
        });
        return client.InsertBinaryAsync(table, columns, projected, options, token);
    }

    private static bool IsTypedInsertEligible<TRow>(Seq<ColumnDescriptor> writable) where TRow : class {
        if (writable.IsEmpty)
            return false;
        PropertyInfo[] properties = [
            .. typeof(TRow)
                .GetProperties(BindingFlags.Public | BindingFlags.Instance)
                .Where(static property => property is { CanRead: true, GetMethod.IsPublic: true }
                    && property.GetIndexParameters().Length is 0
                    && property.GetCustomAttribute<ClickHouseNotMappedAttribute>() is null),
        ];
        if (properties.Length != writable.Count)
            return false;
        Dictionary<MemberInfo, ColumnDescriptor> byMember = writable.ToDictionary(static column => column.MemberInfo);
        foreach (PropertyInfo property in properties) {
            if (!byMember.TryGetValue(property, out ColumnDescriptor? column))
                return false;
            if (column.ValueConverter is not null || column.IsDiscriminator)
                return false;
            string expectedName = property.GetCustomAttribute<ClickHouseColumnAttribute>()?.Name ?? property.Name;
            if (!string.Equals(column.ColumnName, expectedName, StringComparison.Ordinal))
                return false;
            if (column.ColumnName.Contains('\\', StringComparison.Ordinal)
                || (column.ColumnName.StartsWith('`') && column.ColumnName.EndsWith('`')))
                return false;
            if (!IsDriverNativeType(property.PropertyType))
                return false;
        }

        return true;
    }

    private static bool IsDriverNativeType(Type type) {
        Type unwrapped = Nullable.GetUnderlyingType(type) ?? type;
        return unwrapped == typeof(bool) || unwrapped == typeof(sbyte) || unwrapped == typeof(byte)
            || unwrapped == typeof(short) || unwrapped == typeof(ushort) || unwrapped == typeof(int)
            || unwrapped == typeof(uint) || unwrapped == typeof(long) || unwrapped == typeof(ulong)
            || unwrapped == typeof(float) || unwrapped == typeof(double) || unwrapped == typeof(decimal)
            || unwrapped == typeof(string) || unwrapped == typeof(Guid) || unwrapped == typeof(DateTime)
            || unwrapped == typeof(DateTimeOffset) || unwrapped == typeof(DateOnly) || unwrapped == typeof(BigInteger)
            || unwrapped == typeof(Int128) || unwrapped == typeof(UInt128) || unwrapped == typeof(byte[])
            || unwrapped == typeof(float[]) || unwrapped == typeof(double[]) || unwrapped == typeof(int[])
            || unwrapped == typeof(long[]) || unwrapped == typeof(string[]);
    }
}

internal sealed class ClickHouseBatch(ClickHouseDatabase database, DataConnection connection) {
    private readonly Atom<Seq<(Type Row, IEnumerable<object> Items, Func<IEnumerable<object>, IO<long>> Copy)>> _pending =
        Atom(Seq<(Type Row, IEnumerable<object> Items, Func<IEnumerable<object>, IO<long>> Copy)>());

    internal DataConnection Rows { get; } = connection;

    internal IO<IO<long>> Insert<TRow>(Seq<TRow> rows) where TRow : class => _pending.SwapIO(held => held.Add((typeof(TRow), rows.AsEnumerable(), Copy<TRow>))).Map(_ => IO.pure((long)rows.Count));

    internal IO<Seq<long>> Flush()
        => _pending.ValueIO.Bind(static pending => toSeq(pending.GroupBy(static entry => entry.Row))
            .MapM(static entries => entries.First().Copy(entries.SelectMany(static entry => entry.Items))));

    private IO<long> Copy<TRow>(IEnumerable<object> items) where TRow : class
        => database.CopyRows(items.Cast<TRow>()).MapFail(static error => ClickHouseInterpreter.Faulted(typeof(TRow), error));
}

file static class SeekSql {
    [Sql.Expression("{0} IS NULL", ServerSideOnly = true, IsPredicate = true, IgnoreGenericParameters = true)]
    internal static bool IsNull<TValue>(TValue value) => throw new ServerSideOnlyException(nameof(IsNull));

    [Sql.Expression("{0} IS NOT NULL", ServerSideOnly = true, IsPredicate = true, IgnoreGenericParameters = true)]
    internal static bool IsNotNull<TValue>(TValue value) => throw new ServerSideOnlyException(nameof(IsNotNull));

    [Sql.Expression("{0} = {1}", ServerSideOnly = true, IsPredicate = true, IgnoreGenericParameters = true)]
    internal static bool Equal<TLeft, TRight>(TLeft left, TRight right) => throw new ServerSideOnlyException(nameof(Equal));

    [Sql.Expression("{0} > {1}", ServerSideOnly = true, IsPredicate = true, IgnoreGenericParameters = true)]
    internal static bool GreaterThan<TLeft, TRight>(TLeft left, TRight right) => throw new ServerSideOnlyException(nameof(GreaterThan));

    [Sql.Expression("{0} < {1}", ServerSideOnly = true, IsPredicate = true, IgnoreGenericParameters = true)]
    internal static bool LessThan<TLeft, TRight>(TLeft left, TRight right) => throw new ServerSideOnlyException(nameof(LessThan));
}

internal sealed class ClickHouseInterpreter(IO<Instant> now, ClickHouseDatabase database, Option<ClickHouseBatch> batch) : StoreInterpreter(now) {
    private static readonly MethodInfo s_readSingleKey = GenericMethod(ReadSingleKeyAsync<object, object>);
    private static readonly MethodInfo s_readPairKeys = GenericMethod(ReadPairKeysAsync<object, object, object>);
    private static readonly MethodInfo s_seekIsNull = GenericMethod(SeekSql.IsNull<object?>);
    private static readonly MethodInfo s_seekIsNotNull = GenericMethod(SeekSql.IsNotNull<object?>);
    private static readonly MethodInfo s_seekEqual = GenericMethod(SeekSql.Equal<object?, object?>);
    private static readonly MethodInfo s_seekGreaterThan = GenericMethod(SeekSql.GreaterThan<object?, object?>);
    private static readonly MethodInfo s_seekLessThan = GenericMethod(SeekSql.LessThan<object?, object?>);

    private static MethodInfo GenericMethod(Delegate target) => target.Method.GetGenericMethodDefinition();

    // --- [LIFECYCLE]

    protected override StoreCapabilities Capabilities => StoreCapabilities.Batch | StoreCapabilities.Rows | StoreCapabilities.StreamRows
        | (database.Writable ? StoreCapabilities.MutateRows | StoreCapabilities.StreamInserts : StoreCapabilities.None);

    public override async ValueTask DisposeAsync() {
        await batch.Match(Some: static _ => ValueTask.CompletedTask, None: database.DisposeAsync).ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    private IO<IO<TResult>> Run<TResult>(Type subject, Func<DataConnection, IO<TResult>> body)
        => batch.Match(
            Some: held => IO.pure(body(held.Rows).MapFail(error => Faulted(subject, error))),
            None: () => database.Rows.Using(body).MapFail(error => Faulted(subject, error)).Map(IO.pure));

    private IO<IO<TResult>> RunWith<TResult>(Type subject, Option<string> queryId, Option<int> mutationsSync, Func<DataConnection, IO<TResult>> body)
        => database.RowsWith(queryId, mutationsSync).Using(body).MapFail(error => Faulted(subject, error)).Map(IO.pure);

    // --- [SCOPES]

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => scope switch {
            Scope.Batch => database.Rows.Using(connection => {
                ClickHouseBatch pending = new(database, connection);
                return from read in IO.lift(() => plan(new ClickHouseInterpreter(Now, database, pending))).Flatten()
                       from copied in pending.Flush()
                       from value in read
                       select value;
            })
                .MapFail(static error => Faulted(typeof(ClickHouseAddress), error)),
            Scope.ReadTransaction or Scope.WriteTransaction => IO.fail<TResult>(Fault.Of(DataReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Scope: scope))),
        };

    private Fin<Unit> Unbatched<TRow>(object change, Option<Scope> scope)
        => Fault.Unless(batch.IsNone && scope.IsNone, DataReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Change: change, Scope: scope));

    private Fin<Unit> Writable<TRow>(object change)
        => Fault.Unless(database.Writable, DataReason.AccessDenied, (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Change: change));

    private Fin<ReplacementLayout> ReplacingLayout<TRow>(object operation) where TRow : class
        => database.Layouts.Find(typeof(TRow))
            .Bind(static layout => layout.Replacement)
            .ToFin(Fault.Of(DataReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Operation: operation)));

    // --- [TABLES]

    internal Fin<IO<IO<Unit>>> Optimize<T>(OptimizeMode mode, Option<Scope> scope) where T : class
        => (Fault.Unless(Enum.IsDefined(mode), DataReason.Invalid, (Row: typeof(T), Mode: mode)),
                Writable<T>(mode),
                Unbatched<T>(mode, scope),
                ClickHouseTypes.TableName(database.Mapping.GetEntityDescriptor(typeof(T))))
            .Apply((_, _, _, table) => Run(typeof(T), rows => {
                string statement = mode switch {
                    OptimizeMode.Merge => $"OPTIMIZE TABLE {table}",
                    OptimizeMode.Final => $"OPTIMIZE TABLE {table} FINAL",
                };
                return IO.liftAsync(env => rows.ExecuteAsync(statement, env.Token)).Map(static _ => unit);
            }))
            .As();

    protected override Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode)
        => (Fault.Unless(Enum.IsDefined(mode), DataReason.Invalid, mode),
                mode is SchemaMode.PlanOnly ? unit : Writable<StoreSchema>(mode),
                Unbatched<StoreSchema>(mode, None))
            .Apply((_, _, _) => ClickHouseSchema.Reconcile(database, mode)
                .MapFail(static error => Faulted(typeof(StoreSchema), error))
                .Map(IO.pure))
            .As();

    internal Fin<IO<IO<TResult>>> Export<TResult>(string query, Option<string> format, Func<Stream, CancellationToken, ValueTask<TResult>> consume,
        QueryOptions? options, Option<Scope> scope) {
        Fin<string> validatedSql = Fault.Unless(!string.IsNullOrWhiteSpace(query), DataReason.Invalid, nameof(query))
            .Bind(_ => format.Match<Fin<string>>(
                Some: token => ClickHouseTypes.ValidateFormat(token).Bind(valid => {
                    string trimmed = query.TrimEnd();
                    return Fault.Unless(!trimmed.EndsWith(';'), DataReason.Invalid, (Query: query, Format: valid))
                        .Map(_ => $"{trimmed} FORMAT {valid}");
                }),
                None: () => query));
        return (validatedSql, Unbatched<TResult>(nameof(Export), scope))
            .Apply((sql, _) => IO.liftAsync(env => database.Source.GetClient().ExecuteRawResultAsync(sql, options, env.Token))
                .Using(raw => IO.liftAsync(raw.ReadDecompressedStreamAsync).Bind(stream => IO.liftVAsync(env => consume(stream, env.Token))),
                    static raw => IO.lift(raw.Dispose))
                .MapFail(static error => Faulted(typeof(TResult), error))
                .Map(IO.pure))
            .As();
    }

    internal Fin<IO<IO<Unit>>> Import<TRow>(string format, IO<Stream> source, Seq<ColumnRef<TRow>> columns, QueryOptions? options, bool compress, Option<Scope> scope)
        where TRow : class {
        EntityDescriptor entity = database.Mapping.GetEntityDescriptor(typeof(TRow));
        return (Writable<TRow>(nameof(Import)),
                Unbatched<TRow>(nameof(Import), scope),
                ClickHouseTypes.ValidateFormat(format),
                ClickHouseTypes.TableName(entity),
                columns.Traverse(column => entity.Described(column.MemberName)
                    .Bind(static held => ClickHouseTypes.ValidateIdentifier(held.ColumnName).Map(ClickHouseTypes.Quoted))).As())
            .Apply((_, _, validFormat, table, selected) => source
                .Using(stream => IO.liftAsync(env => database.Source.GetClient().InsertRawStreamAsync(
                        table,
                        stream,
                        validFormat,
                        selected.IsEmpty ? null : selected,
                        useCompression: compress,
                        options: options,
                        cancellationToken: env.Token))
                    .Using(static _ => IO.pure(unit), static response => IO.lift(response.Dispose)))
                .MapFail(static error => Faulted(typeof(TRow), error))
                .Map(IO.pure))
            .As();
    }

    protected override Fin<IO<IO<Seq<TRow>>>> SelectRows<TRow>(Option<Filter<TRow>> where, Seq<(ColumnRef<TRow> Column, SortOrder Order)> order, Option<int> limit,
        Option<Scope> scope) => SqlTables.Select(database.Mapping, where, order, limit).Map(body => Run(typeof(TRow), body));

    protected override Fin<IO<IO<Seq<TRow>>>> SelectRows<TRow>(Option<Filter<TRow>> where, Seq<RowSort<TRow>> order, Option<RowCursor<TRow>> after, Option<int> limit,
        Option<Scope> scope) => SqlTables.Select(database.Mapping, where, order, after, limit).Map(body => Run(typeof(TRow), body));

    protected override Fin<IO<IO<long>>> CountRows<TRow>(Option<Filter<TRow>> where, Option<Scope> scope)
        => SqlTables.Count(database.Mapping, where).Map(body => Run(typeof(TRow), body));

    protected override Fin<IO<IO<bool>>> ExistsRows<TRow>(Option<Filter<TRow>> where, Option<Scope> scope)
        => SqlTables.Exists(database.Mapping, where).Map(body => Run(typeof(TRow), body));

    protected override Fin<IO<IO<Seq<TResult>>>> QueryRows<TResult>(Func<IDataContext, IQueryable<TResult>> build, Option<Scope> scope)
        => Run(typeof(TResult), SqlTables.Query(build));

    protected override Fin<IO<IO<TResult>>> StreamRows<TRow, TResult>(Func<IDataContext, IQueryable<TRow>> build,
        Func<IAsyncEnumerable<TRow>, CancellationToken, ValueTask<TResult>> consume, Option<Scope> scope)
        => Run(typeof(TRow), SqlTables.Query(build, consume));

    protected override Fin<IO<IO<long>>> CopyRows<TRow>(IAsyncEnumerable<TRow> rows, Option<Scope> scope)
        => (Writable<TRow>(nameof(CopyRows)), Unbatched<TRow>(nameof(CopyRows), scope))
            .Apply((_, _) => database.CopyStream(rows).MapFail(static error => Faulted(typeof(TRow), error)).Map(IO.pure))
            .As();

    // --- [REPLACING_READS]

    internal Fin<IO<IO<Seq<TRow>>>> SelectMode<TRow>(ClickHouseReadMode mode, Option<Filter<TRow>> where, Seq<(ColumnRef<TRow> Column, SortOrder Order)> order,
        Option<int> limit, Option<Scope> scope) where TRow : class {
        if (!Enum.IsDefined(mode))
            return Fault.Of(DataReason.Invalid, (Row: typeof(TRow), Mode: mode));
        if (mode is ClickHouseReadMode.Physical)
            return SelectRows(where, order, limit, scope);

        return (ReplacingLayout<TRow>(mode),
                Fault.Unless(limit.ForAll(static count => count >= 1) && order.ForAll(static key => Enum.IsDefined(key.Order)),
                    DataReason.Invalid, (Row: typeof(TRow), Limit: limit, Order: order)),
                where.Traverse(term => term.Predicate(database.Mapping)).As(),
                order.Traverse(key => database.Mapping.GetEntityDescriptor(typeof(TRow)).Described(key.Column.MemberName)).As())
            .Apply((_, _, predicate, _) => Run(typeof(TRow), db => IO.liftAsync(env => limit
                .Fold(
                    order.Fold(
                        predicate.Fold<IQueryable<TRow>>(db.GetTable<TRow>().AsClickHouse().FinalHint(), static (rows, held) => rows.Where(held)),
                        static (rows, key) => key.Order switch {
                            SortOrder.Ascending => rows.ThenOrBy(key.Column.Selector),
                            SortOrder.Descending => rows.ThenOrByDescending(key.Column.Selector),
                        }),
                    static (rows, count) => rows.Take(count))
                .ToArrayAsync(env.Token)).Map(static rows => toSeq(rows))))
            .As();
    }

    internal Fin<IO<IO<Seq<TRow>>>> SelectMode<TRow>(ClickHouseReadMode mode, Option<Filter<TRow>> where, Seq<RowSort<TRow>> order, Option<RowCursor<TRow>> after,
        Option<int> limit, Option<Scope> scope) where TRow : class {
        if (!Enum.IsDefined(mode))
            return Fault.Of(DataReason.Invalid, (Row: typeof(TRow), Mode: mode));
        if (mode is ClickHouseReadMode.Physical)
            return SelectRows(where, order, after, limit, scope);

        EntityDescriptor entity = database.Mapping.GetEntityDescriptor(typeof(TRow));
        return from layout in ReplacingLayout<TRow>(mode)
               from valid in Fault.Unless(
                   limit.ForAll(static count => count >= 1)
                       && order.ForAll(static key => Enum.IsDefined(key.Order) && Enum.IsDefined(key.Nulls))
                       && order.Map(static key => key.Column.MemberName).Distinct(StringComparer.Ordinal).Count() == order.Count,
                   DataReason.Invalid,
                   (Row: typeof(TRow), Limit: limit, Order: order))
               from descriptors in order.Traverse(key => entity.Described(key.Column.MemberName)).As()
               from sortable in order
                   .Zip(descriptors, static (sort, descriptor) => (Sort: sort, Descriptor: descriptor))
                   .Traverse(entry => Fault.Unless(
                       !IsTextualExact(entry.Descriptor, database.Mapping),
                       DataReason.Unsupported,
                       (Row: typeof(TRow), Column: entry.Sort.Column.MemberName)))
                   .As()
               from predicate in where.Traverse(term => term.Predicate(database.Mapping)).As()
               from seekPredicate in after.Traverse(cursor => LogicalSeekPredicate(entity, database.Mapping, order, descriptors, cursor)).As()
               let sorts = order.Zip(descriptors, static (sort, descriptor) => (Sort: sort, Nullable: IsNullableColumn(descriptor))).Strict()
               select Run(typeof(TRow), db => IO.liftAsync(env => limit
                   .Fold(
                       ApplyOrder(
                           seekPredicate.Fold(
                               predicate.Fold<IQueryable<TRow>>(db.GetTable<TRow>().AsClickHouse().FinalHint(), static (rows, held) => rows.Where(held)),
                               static (rows, held) => rows.Where(held)),
                           sorts),
                       static (rows, count) => rows.Take(count))
                   .ToArrayAsync(env.Token)).Map(static rows => toSeq(rows)));

        static bool IsNullableColumn(ColumnDescriptor descriptor)
            => descriptor.CanBeNull || Nullable.GetUnderlyingType(descriptor.MemberType) is not null || typeof(IOptional).IsAssignableFrom(descriptor.MemberType);

        static Sql.NullsPosition NullPosition(NullOrder nulls, bool nullable)
            => !nullable ? Sql.NullsPosition.None : nulls switch {
                NullOrder.First => Sql.NullsPosition.First,
                NullOrder.Last => Sql.NullsPosition.Last,
            };

        static IQueryable<TRow> ApplyOrder(IQueryable<TRow> source, Seq<(RowSort<TRow> Sort, bool Nullable)> keys)
            => keys.Head.Match(
                Some: first => {
                    IOrderedQueryable<TRow> initial = first.Sort.Order switch {
                        SortOrder.Ascending => source.OrderBy(first.Sort.Column.Selector, NullPosition(first.Sort.Nulls, first.Nullable)),
                        SortOrder.Descending => source.OrderByDescending(first.Sort.Column.Selector, NullPosition(first.Sort.Nulls, first.Nullable)),
                    };
                    return keys.Tail.Fold(initial, static (ordered, next) => next.Sort.Order switch {
                        SortOrder.Ascending => ordered.ThenBy(next.Sort.Column.Selector, NullPosition(next.Sort.Nulls, next.Nullable)),
                        SortOrder.Descending => ordered.ThenByDescending(next.Sort.Column.Selector, NullPosition(next.Sort.Nulls, next.Nullable)),
                    });
                },
                None: () => source);
    }

    private static Fin<Expression<Func<TRow, bool>>> LogicalSeekPredicate<TRow>(EntityDescriptor entity, MappingSchema mapping, Seq<RowSort<TRow>> order,
        Seq<ColumnDescriptor> descriptors, RowCursor<TRow> cursor) where TRow : class {
        Seq<ColumnDescriptor> primaryKey = entity.PrimaryKey;
        bool stable = !order.IsEmpty
            && !primaryKey.IsEmpty
            && primaryKey.ForAll(pk => order.Exists(sort => string.Equals(sort.Column.MemberName, pk.MemberName, StringComparison.Ordinal)));
        ParameterExpression row = Expression.Parameter(typeof(TRow), "row");
        return Fault.Unless(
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
            bool nullable = descriptor.CanBeNull
                || Nullable.GetUnderlyingType(descriptor.MemberType) is not null
                || typeof(IOptional).IsAssignableFrom(descriptor.MemberType);
            MemberExpression access = Expression.MakeMemberAccess(row, descriptor.MemberInfo);
            return value.Match<Fin<(Expression Equal, Option<Expression> After)>>(
                Some: held => {
                    Type unwrapped = UnwrapOptionOrNullable(descriptor.MemberType);
                    Type leaf = SeekLeafType(descriptor);
                    if (!MatchesSeekKind(unwrapped, leaf, held))
                        return Fault.Of(DataReason.Invalid, (Row: typeof(TRow), Column: sort.Column.MemberName, Value: held));
                    return SeekConstant(descriptor, unwrapped, leaf, held, mapping).Map(bound => {
                        Expression equal = Expression.Call(s_seekEqual.MakeGenericMethod(access.Type, bound.Type), access, bound);
                        Expression strict = Expression.Call(
                            (sort.Order is SortOrder.Ascending ? s_seekGreaterThan : s_seekLessThan).MakeGenericMethod(access.Type, bound.Type),
                            access,
                            bound);
                        Expression afterExpr = sort.Nulls is NullOrder.Last && nullable
                            ? Expression.OrElse(strict, Expression.Call(s_seekIsNull.MakeGenericMethod(access.Type), access))
                            : strict;
                        return (Equal: equal, After: Some(afterExpr));
                    });
                },
                None: () => !nullable
                    ? Fault.Of(DataReason.Invalid, (Row: typeof(TRow), Column: sort.Column.MemberName, Value: value))
                    : (
                        Equal: (Expression)Expression.Call(s_seekIsNull.MakeGenericMethod(access.Type), access),
                        After: sort.Nulls is NullOrder.First
                            ? Some<Expression>(Expression.Call(s_seekIsNotNull.MakeGenericMethod(access.Type), access))
                            : None));
        }

        static Fin<Expression> SeekConstant(ColumnDescriptor descriptor, Type unwrapped, Type leaf, FilterValue value, MappingSchema schema) {
            Type target = descriptor.ValueConverter is { ToProviderExpression.ReturnType: var provider }
                ? Nullable.GetUnderlyingType(provider) ?? provider
                : unwrapped;
            return Try.lift<Expression>(() => {
                object clr = value switch {
                    FilterValue.Flag { Value: var flag } => flag,
                    FilterValue.Integer { Value: var integer } => integer,
                    FilterValue.Real { Value: var real } => real,
                    FilterValue.Exact { Value: var exact } => exact,
                    FilterValue.Text { Value: var text } => text,
                    FilterValue.Uuid { Value: var id } => id,
                    FilterValue.Timestamp { Value: var instant } => instant,
                    FilterValue.CalendarDate { Value: var date } => date,
                    FilterValue.Binary { Value: var bytes } => ImmutableCollectionsMarshal.AsArray(bytes) ?? [],
                    FilterValue.Choice { Name: var name } => name,
                    FilterValue.Span { Value: var span } => span,
                };
                object? converted = value switch {
                    FilterValue.Choice { Ordinal: var ordinal } when target == typeof(ulong) => (ulong)ordinal,
                    FilterValue.Choice { Name: var name } when target.IsEnum => Enum.Parse(target, name),
                    FilterValue.Binary { Value: var bytes } when target == typeof(ImmutableArray<byte>) => bytes.IsDefault ? [] : bytes,
                    FilterValue.Binary { Value: var bytes } when target == typeof(ReadOnlyMemory<byte>)
                        => new ReadOnlyMemory<byte>(ImmutableCollectionsMarshal.AsArray(bytes) ?? []),
                    FilterValue.Binary { Value: var bytes } when target == typeof(byte[]) => ImmutableCollectionsMarshal.AsArray(bytes) ?? [],
                    FilterValue.Binary or FilterValue.Flag or FilterValue.Integer or FilterValue.Real or FilterValue.Exact or FilterValue.Text
                        or FilterValue.Uuid or FilterValue.Timestamp or FilterValue.CalendarDate or FilterValue.Choice or FilterValue.Span
                        => schema.ChangeType(clr, target),
                };
                return Expression.Constant(converted, target);
            })
                .Run()
                .MapFail(error => Fault.Of(DataReason.Invalid, (Row: typeof(TRow), Column: descriptor.MemberName, Leaf: leaf, Value: value), inner: error));
        }
    }

    private static Type UnwrapOptionOrNullable(Type type) {
        Type current = type;
        while (true) {
            if (Nullable.GetUnderlyingType(current) is { } underlying) {
                current = underlying;
                continue;
            }

            if (current.IsGenericType && current.GetGenericTypeDefinition() == typeof(Option<>)) {
                current = current.GenericTypeArguments[0];
                continue;
            }

            return current;
        }
    }

    private static Type SeekLeafType(ColumnDescriptor descriptor) {
        Type raw = descriptor.ValueConverter is { ToProviderExpression.ReturnType: var provider } ? provider : descriptor.MemberType;
        return UnwrapOptionOrNullable(raw);
    }

    private static bool IsTextualExact(ColumnDescriptor descriptor, MappingSchema mapping) {
        Type unwrapped = UnwrapOptionOrNullable(descriptor.MemberType);
        Type leaf = SeekLeafType(descriptor);
        bool isExact = leaf == typeof(decimal) || leaf == typeof(ulong) || (unwrapped.IsEnum && unwrapped.GetEnumUnderlyingType() == typeof(ulong));
        if (!isExact)
            return false;

        bool isText = Enum.TryParse(descriptor.DbType, ignoreCase: true, out DataType dbType)
            && dbType is DataType.NVarChar or DataType.VarChar or DataType.Text or DataType.NChar or DataType.Char;
        DataType storage = descriptor.GetDbDataType(completeDataType: true).DataType switch {
            DataType.Undefined => mapping.GetDataType(leaf).Type.DataType,
            var resolved => resolved,
        };
        return isText || storage is DataType.NVarChar or DataType.VarChar or DataType.Text or DataType.NChar or DataType.Char;
    }

    private static bool MatchesSeekKind(Type unwrapped, Type leaf, FilterValue value) {
        Type effective = unwrapped.IsEnum ? unwrapped : leaf;
        return value switch {
            FilterValue.Flag => effective == typeof(bool),
            FilterValue.Integer => effective == typeof(sbyte) || effective == typeof(byte) || effective == typeof(short) || effective == typeof(ushort)
                || effective == typeof(int) || effective == typeof(uint) || effective == typeof(long),
            FilterValue.Real { Value: var real } => effective == typeof(float)
                ? double.IsFinite(real) && float.IsFinite((float)real)
                : effective == typeof(double) && double.IsFinite(real),
            FilterValue.Exact { Value: var exact } => effective == typeof(decimal)
                || (effective == typeof(ulong) && exact is >= 0m and <= ulong.MaxValue && decimal.Truncate(exact) == exact),
            FilterValue.Text { Value: var text } => effective == typeof(string) || (effective == typeof(char) && text.Length is 1),
            FilterValue.Uuid => effective == typeof(Guid),
            FilterValue.Timestamp => effective == typeof(Instant),
            FilterValue.CalendarDate => effective == typeof(LocalDate),
            FilterValue.Binary => effective == typeof(byte[]) || effective == typeof(ImmutableArray<byte>) || effective == typeof(ReadOnlyMemory<byte>),
            FilterValue.Choice { Name: var name } => effective.IsEnum
                && Enum.TryParse(effective, name, ignoreCase: false, out object? parsed)
                && parsed is Enum chosen
                && Enum.IsDefined(effective, chosen),
            FilterValue.Span => effective == typeof(NodaTime.Duration),
        };
    }

    internal Fin<IO<IO<long>>> CountMode<TRow>(ClickHouseReadMode mode, Option<Filter<TRow>> where, Option<Scope> scope) where TRow : class {
        if (!Enum.IsDefined(mode))
            return Fault.Of(DataReason.Invalid, (Row: typeof(TRow), Mode: mode));
        if (mode is ClickHouseReadMode.Physical)
            return CountRows(where, scope);

        return (ReplacingLayout<TRow>(mode), where.Traverse(term => term.Predicate(database.Mapping)).As())
            .Apply((_, predicate) => Run(typeof(TRow), db => IO.liftAsync(env => predicate
                .Fold<IQueryable<TRow>>(db.GetTable<TRow>().AsClickHouse().FinalHint(), static (rows, held) => rows.Where(held))
                .LongCountAsync(env.Token))))
            .As();
    }

    internal Fin<IO<IO<bool>>> ExistsMode<TRow>(ClickHouseReadMode mode, Option<Filter<TRow>> where, Option<Scope> scope) where TRow : class {
        if (!Enum.IsDefined(mode))
            return Fault.Of(DataReason.Invalid, (Row: typeof(TRow), Mode: mode));
        if (mode is ClickHouseReadMode.Physical)
            return ExistsRows(where, scope);

        return (ReplacingLayout<TRow>(mode), where.Traverse(term => term.Predicate(database.Mapping)).As())
            .Apply((_, predicate) => Run(typeof(TRow), db => IO.liftAsync(env => predicate
                .Fold<IQueryable<TRow>>(db.GetTable<TRow>().AsClickHouse().FinalHint(), static (rows, held) => rows.Where(held))
                .AnyAsync(env.Token))))
            .As();
    }

    internal Fin<IO<IO<Seq<TResult>>>> QueryWithTables<TResult>(Func<IDataContext, ClickHouseTables, IQueryable<TResult>> build, Option<Scope> scope)
        => Run(typeof(TResult), db => IO.liftAsync(env => build(db, new ClickHouseTables(db, database.Layouts)).ToArrayAsync(env.Token)).Map(static rows => toSeq(rows)));

    internal Fin<IO<IO<TResult>>> StreamWithTables<TRow, TResult>(Func<IDataContext, ClickHouseTables, IQueryable<TRow>> build,
        Func<IAsyncEnumerable<TRow>, CancellationToken, ValueTask<TResult>> consume, Option<Scope> scope)
        => Run(typeof(TRow), db => IO.liftVAsync(env => consume(build(db, new ClickHouseTables(db, database.Layouts)).AsAsyncEnumerable(), env.Token)));

    internal Fin<IO<IO<TResult>>> QuerySql<TResult>(string sql, ClickHouseParameterCollection? parameters, QueryOptions? options,
        Func<DbDataReader, CancellationToken, ValueTask<TResult>> consume, Option<Scope> scope)
        => (Fault.Unless(!string.IsNullOrWhiteSpace(sql), DataReason.Invalid, nameof(sql)), Unbatched<TResult>(nameof(QuerySql), scope))
            .Apply((_, _) => IO.liftAsync(env => database.Source.GetClient().ExecuteReaderAsync(sql, parameters, options, env.Token))
                .Using(reader => IO.liftVAsync(env => consume(reader, env.Token)))
                .MapFail(static error => Faulted(typeof(TResult), error))
                .Map(IO.pure))
            .As();

    // --- [WRITES]

    protected override Fin<IO<IO<long>>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope)
        => Writable<TRow>(mode).Bind(_ => mode switch {
            WriteMode.Insert or WriteMode.BulkCopy => Inserted(rows),
            WriteMode.Upsert or WriteMode.Merge => Keys<TRow>(mode).Map(_ => Inserted(rows)),
            WriteMode.Update => from allowed in Unbatched<TRow>(mode, scope)
                                from keys in Keys<TRow>(mode)
                                select rows.IsEmpty
                                    ? IO.pure(IO.pure(0L))
                                    : Run(typeof(TRow), db => UpdateKeyed(db, keys, rows)),
            WriteMode.Delete => from allowed in Unbatched<TRow>(mode, scope)
                                from keys in Keys<TRow>(mode)
                                select rows.IsEmpty
                                    ? IO.pure(IO.pure(0L))
                                    : RunWith(typeof(TRow), None, Some(2), db => DeleteKeyed(db, keys, rows)),
        });

    internal Fin<IO<IO<long>>> AppendUpsert<TRow>(Seq<TRow> rows, Option<Scope> scope) where TRow : class
        => from allowed in Fault.Unless(scope.ForAll(static held => held is Scope.Batch), DataReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Scope: scope))
           from writable in Writable<TRow>(nameof(AppendUpsert))
           from layout in ReplacingLayout<TRow>(nameof(AppendUpsert))
           from versioned in Fault.Unless(layout.Version.IsSome, DataReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Operation: nameof(AppendUpsert)))
           from keys in ValidReplacementKeys<TRow>(nameof(AppendUpsert), layout)
           select Inserted(rows);

    internal Fin<IO<IO<long>>> AppendTombstones<TRow>(Seq<TRow> rows, Option<Scope> scope) where TRow : class
        => from allowed in Fault.Unless(scope.ForAll(static held => held is Scope.Batch), DataReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Scope: scope))
           from writable in Writable<TRow>(nameof(AppendTombstones))
           from layout in ReplacingLayout<TRow>(nameof(AppendTombstones))
           from deleted in layout.Deleted.ToFin(Fault.Of(DataReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Operation: nameof(AppendTombstones))))
           from versioned in Fault.Unless(layout.Version.IsSome, DataReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Operation: nameof(AppendTombstones)))
           from keys in ValidReplacementKeys<TRow>(nameof(AppendTombstones), layout)
           from marked in Fault.Unless(
               rows.ForAll(row => deleted.GetValue(row) is true or (byte)1),
               DataReason.Invalid,
               (Row: typeof(TRow), DeletedColumn: deleted.ColumnName))
           select Inserted(rows);

    private Fin<Seq<ColumnDescriptor>> ValidReplacementKeys<TRow>(object mode, ReplacementLayout layout) where TRow : class {
        Seq<ColumnDescriptor> keys = database.Mapping.GetEntityDescriptor(typeof(TRow)).PrimaryKey;
        Seq<string> names = keys.Map(static key => key.ColumnName);
        return Fault.Unless(!keys.IsEmpty && toHashSet(layout.SortKey) == toHashSet(names),
                DataReason.Invalid,
                (Row: typeof(TRow), Mode: mode, Keys: names, Order: layout.SortKey))
            .Map(_ => keys);
    }

    private Fin<Seq<ColumnDescriptor>> Keys<TRow>(WriteMode mode) where TRow : class {
        if (mode is WriteMode.Delete) {
            Seq<ColumnDescriptor> keys = database.Mapping.GetEntityDescriptor(typeof(TRow)).PrimaryKey;
            return Fault.Unless(!keys.IsEmpty, DataReason.Invalid, (Row: typeof(TRow), Mode: mode, Keys: keys.Map(static key => key.ColumnName))).Map(_ => keys);
        }

        return ReplacingLayout<TRow>(mode).Bind(layout => ValidReplacementKeys<TRow>(mode, layout));
    }

    private IO<IO<long>> Inserted<TRow>(Seq<TRow> rows) where TRow : class
        => rows.IsEmpty
            ? IO.pure(IO.pure(0L))
            : batch.Match(
                Some: held => held.Insert(rows),
                None: () => database.CopyRows(rows.AsEnumerable()).MapFail(static error => Faulted(typeof(TRow), error)).Map(IO.pure));

    private IO<long> DeleteKeyed<TRow>(DataConnection db, Seq<ColumnDescriptor> keys, Seq<TRow> rows) where TRow : class {
        IO<long> Apply((TRow Row, Seq<object?> Key)[] chunk) {
            TRow[] candidates = [.. chunk.Select(static pair => pair.Row)];
            IQueryable<TRow> held = db.GetTable<TRow>().Where(row => Enumerable.Contains(candidates, row));
            return SqlTables.Delete(held, Counted);
        }

        return toSeq(rows.Rev().Map(row => (Row: row, Key: SqlTables.Key(keys, row))).DistinctBy(static pair => pair.Key).Reverse().Chunk(database.KeyBatchSize))
            .MapM(Apply)
            .Map(static counts => counts.Sum(static count => count));
    }

    private IO<long> UpdateKeyed<TRow>(DataConnection db, Seq<ColumnDescriptor> keys, Seq<TRow> rows) where TRow : class {
        IO<long> Apply((TRow Row, Seq<object?> Key)[] chunk) {
            TRow[] candidates = [.. chunk.Select(static pair => pair.Row)];
            IQueryable<TRow> held = db.GetTable<TRow>().AsClickHouse().FinalHint().Where(row => Enumerable.Contains(candidates, row));
            return IO.liftAsync(env => ReadExistingKeysAsync(held, keys, env.Token))
                .Bind(existing => toSeq(chunk).Filter(pair => existing.Contains(pair.Key)).Map(static pair => pair.Row).Strict() switch {
                    { IsEmpty: true } => IO.pure(0L),
                    var kept => database.CopyRows(kept.AsEnumerable()),
                });
        }

        return toSeq(rows.Rev().Map(row => (Row: row, Key: ClrKey(keys, row))).DistinctBy(static pair => pair.Key).Reverse().Chunk(database.KeyBatchSize))
            .MapM(Apply)
            .Map(static counts => counts.Sum(static count => count));
    }

    private static async Task<HashSet<Seq<object?>>> ReadExistingKeysAsync<TRow>(IQueryable<TRow> query, Seq<ColumnDescriptor> keys, CancellationToken token)
        where TRow : class {
        if (keys.Count is 1) {
            Func<IQueryable<TRow>, ColumnDescriptor, CancellationToken, Task<HashSet<Seq<object?>>>> read =
                s_readSingleKey.MakeGenericMethod(typeof(TRow), keys[0].MemberType)
                    .CreateDelegate<Func<IQueryable<TRow>, ColumnDescriptor, CancellationToken, Task<HashSet<Seq<object?>>>>>();
            return await read(query, keys[0], token).ConfigureAwait(false);
        }

        if (keys.Count is 2) {
            Func<IQueryable<TRow>, ColumnDescriptor, ColumnDescriptor, CancellationToken, Task<HashSet<Seq<object?>>>> read =
                s_readPairKeys.MakeGenericMethod(typeof(TRow), keys[0].MemberType, keys[1].MemberType)
                    .CreateDelegate<Func<IQueryable<TRow>, ColumnDescriptor, ColumnDescriptor, CancellationToken, Task<HashSet<Seq<object?>>>>>();
            return await read(query, keys[0], keys[1], token).ConfigureAwait(false);
        }

        TRow[] found = await query.ToArrayAsync(token).ConfigureAwait(false);
        return toHashSet(found.Select(row => ClrKey(keys, row)));
    }

    private static async Task<HashSet<Seq<object?>>> ReadSingleKeyAsync<TRow, TKey>(IQueryable<TRow> query, ColumnDescriptor key, CancellationToken token)
        where TRow : class {
        ParameterExpression row = Expression.Parameter(typeof(TRow), "row");
        Expression<Func<TRow, TKey>> selector = Expression.Lambda<Func<TRow, TKey>>(Expression.MakeMemberAccess(row, key.MemberInfo), row);
        TKey[] found = await query.Select(selector).ToArrayAsync(token).ConfigureAwait(false);
        return toHashSet(found.Select(static value => Seq(NormalizedKeyPart(value))));
    }

    private static async Task<HashSet<Seq<object?>>> ReadPairKeysAsync<TRow, TFirst, TSecond>(IQueryable<TRow> query, ColumnDescriptor first, ColumnDescriptor second,
        CancellationToken token) where TRow : class {
        ParameterExpression row = Expression.Parameter(typeof(TRow), "row");
        Expression<Func<TRow, TFirst>> firstSelector = Expression.Lambda<Func<TRow, TFirst>>(Expression.MakeMemberAccess(row, first.MemberInfo), row);
        Expression<Func<TRow, TSecond>> secondSelector = Expression.Lambda<Func<TRow, TSecond>>(Expression.MakeMemberAccess(row, second.MemberInfo), row);
        Expression<Func<TRow, (TFirst, TSecond)>> projected = StoreMapping.Project(firstSelector, secondSelector, static (left, right) => new ValueTuple<TFirst, TSecond>(left, right));
        (TFirst, TSecond)[] found = await query.Select(projected).ToArrayAsync(token).ConfigureAwait(false);
        return toHashSet(found.Select(static pair => Seq(NormalizedKeyPart(pair.Item1), NormalizedKeyPart(pair.Item2))));
    }

    private static Seq<object?> ClrKey<TRow>(Seq<ColumnDescriptor> keys, TRow row) where TRow : class
        => keys.Map(key => NormalizedKeyPart(key.GetValue(row))).Strict();

    private static object? NormalizedKeyPart(object? value)
        => value switch {
            byte[] bytes => toSeq(bytes),
            ImmutableArray<byte> bytes => bytes.IsDefault ? Seq<byte>() : toSeq(bytes),
            ReadOnlyMemory<byte> memory => toSeq(memory.ToArray()),
            Memory<byte> memory => toSeq(memory.ToArray()),
            _ => value,
        };

    // --- [MUTATIONS]

    protected override Fin<IO<IO<long>>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope)
        => (Writable<TRow>(nameof(UpdateRows)), Unbatched<TRow>(nameof(UpdateRows), scope), SqlTables.Update(database.Mapping, where, updates, Counted))
            .Apply((_, _, update) => RunWith(typeof(TRow), None, Some(2), update))
            .As();

    protected override Fin<IO<IO<long>>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope)
        => (Writable<TRow>(nameof(DeleteRows)), Unbatched<TRow>(nameof(DeleteRows), scope), SqlTables.Delete(database.Mapping, where, Counted))
            .Apply((_, _, delete) => RunWith(typeof(TRow), None, Some(2), delete))
            .As();

    internal Fin<IO<IO<ClickHouseMutationOutcome>>> LightweightDelete<TRow>(Filter<TRow> where, Option<string> queryId, Option<Scope> scope) where TRow : class {
        EntityDescriptor entity = database.Mapping.GetEntityDescriptor(typeof(TRow));
        return (Writable<TRow>(nameof(LightweightDelete)),
                Unbatched<TRow>(nameof(LightweightDelete), scope),
                Fault.Unless(queryId.ForAll(static id => !string.IsNullOrWhiteSpace(id)), DataReason.Invalid, nameof(queryId)),
                ClickHouseTypes.TableName(entity),
                ClickHouseTypes.FilterSql(entity, database.Mapping, where))
            .Apply((_, _, _, table, predicate) => (from id in queryId.Match(Some: IO.pure, None: static () => IO.lift(static () => Guid.CreateVersion7().ToString("N")))
                                                   let sql = $"DELETE FROM {table} WHERE {predicate}"
                                                   from deleted in IO.liftAsync(env => database.Source.GetClient().ExecuteNonQueryAsync(
                                                       sql, options: new QueryOptions { QueryId = id }, cancellationToken: env.Token))
                                                   select (ClickHouseMutationOutcome)new ClickHouseMutationOutcome.LightweightDeleted(id))
                .MapFail(static error => Faulted(typeof(TRow), error))
                .Map(IO.pure))
            .As();
    }

    internal Fin<IO<IO<ClickHouseMutationOutcome>>> MutateUpdate<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, ClickHouseMutationMode mode,
        Option<string> queryId, Option<Scope> scope) where TRow : class
        => (Writable<TRow>(nameof(MutateUpdate)),
                Unbatched<TRow>(nameof(MutateUpdate), scope),
                Fault.Unless(Enum.IsDefined(mode) && !updates.IsEmpty && queryId.ForAll(static id => !string.IsNullOrWhiteSpace(id)),
                    DataReason.Invalid, (Row: typeof(TRow), Mode: mode, Updates: updates.Count, QueryId: queryId)),
                SqlTables.Update(database.Mapping, where, updates))
            .Apply((_, _, _, update) => RunMutation<TRow>(mode, queryId, update))
            .As();

    internal Fin<IO<IO<ClickHouseMutationOutcome>>> MutateDelete<TRow>(Filter<TRow> where, ClickHouseMutationMode mode, Option<string> queryId, Option<Scope> scope)
        where TRow : class
        => (Writable<TRow>(nameof(MutateDelete)),
                Unbatched<TRow>(nameof(MutateDelete), scope),
                Fault.Unless(Enum.IsDefined(mode) && queryId.ForAll(static id => !string.IsNullOrWhiteSpace(id)),
                    DataReason.Invalid, (Row: typeof(TRow), Mode: mode, QueryId: queryId)),
                SqlTables.Delete(database.Mapping, where))
            .Apply((_, _, _, delete) => RunMutation<TRow>(mode, queryId, delete))
            .As();

    private IO<IO<ClickHouseMutationOutcome>> RunMutation<TRow>(ClickHouseMutationMode mode, Option<string> queryId, Func<DataConnection, IO<long>> body)
        where TRow : class {
        int sync = mode switch {
            ClickHouseMutationMode.SubmitAsync => 0,
            ClickHouseMutationMode.WaitLocal => 1,
            ClickHouseMutationMode.WaitReplicas => 2,
        };
        return (from id in queryId.Match(Some: IO.pure, None: static () => IO.lift(static () => Guid.CreateVersion7().ToString("N")))
                from executed in database.RowsWith(Some(id), Some(sync)).Using(body)
                select (ClickHouseMutationOutcome)(mode is ClickHouseMutationMode.SubmitAsync
                    ? new ClickHouseMutationOutcome.Submitted(id)
                    : new ClickHouseMutationOutcome.Completed(id, mode)))
            .MapFail(static error => Faulted(typeof(TRow), error))
            .Map(IO.pure);
    }

    private static IO<long> Counted<TRow>(IQueryable<TRow> held, IO<long> mutation) where TRow : class
        => from count in IO.liftAsync(env => held.LongCountAsync(env.Token))
           from applied in when(count > 0, mutation.Map(static _ => unit)).As()
           select count;

    // --- [FAULTS]

    internal static Error Faulted(Type subject, Error error)
        => Error.Many(error.FoldM(leaf => Seq(leaf switch {
            Fault<DataReason> => leaf,
            _ when leaf.Is(Errors.TimedOut) => Fault.Of(DataReason.Unavailable, subject, inner: leaf),
            _ when leaf.Exception.ValueUnsafe() is ErrorException raised && raised.ToError() is Fault<DataReason> fault => fault,
            _ => leaf.Exception.Bind(Classified).Map<Error>(held => Fault.Of(held.Reason, subject, held.Row, leaf)).IfNone(leaf),
        })).As());

    private static Option<(DataReason Reason, Option<int> Row)> Classified(Exception thrown)
        => thrown switch {
            ClickHouseServerException { ErrorCode: var code } => (ClassifiedCode((ClickHouseErrorCode)code), Option<int>.None),
            ClickHouseTcpServerException { Code: var code } => (ClassifiedCode(code), Option<int>.None),
            ClickHouseTcpConnectionException => (DataReason.Unavailable, Option<int>.None),
            ClickHouseTcpProtocolException => (DataReason.Corrupt, Option<int>.None),
            ClickHouseTcpException => Optional(thrown.InnerException).Bind(Classified) || Some((Reason: DataReason.Invalid, Row: Option<int>.None)),
            ClickHouseBulkCopySerializationException { RowIndex: var row } => (DataReason.Invalid, Some(row)),
            HttpRequestException or TimeoutException => (DataReason.Unavailable, Option<int>.None),
            LinqToDB.Common.LinqToDBConvertException => (DataReason.Corrupt, Option<int>.None),
            LinqToDBException => Optional(thrown.InnerException).Bind(Classified) || Some((Reason: DataReason.Invalid, Row: Option<int>.None)),
            _ => Optional(thrown.InnerException).Bind(Classified),
        };

    private static DataReason ClassifiedCode(ClickHouseErrorCode code)
        => code switch {
            ClickHouseErrorCode.UnknownTable or ClickHouseErrorCode.TableIsDropped or ClickHouseErrorCode.UnknownDatabase or ClickHouseErrorCode.NoSuchColumnInTable
                or ClickHouseErrorCode.UnknownIdentifier => DataReason.SchemaBlocked,
            ClickHouseErrorCode.AccessDenied or ClickHouseErrorCode.AuthenticationFailed or ClickHouseErrorCode.UnknownUser or ClickHouseErrorCode.WrongPassword
                or ClickHouseErrorCode.RequiredPassword or ClickHouseErrorCode.IpAddressNotAllowed or ClickHouseErrorCode.ReadOnly => DataReason.AccessDenied,
            ClickHouseErrorCode.TooManySimultaneousQueries or ClickHouseErrorCode.TooManyParts or ClickHouseErrorCode.ServerOverloaded => DataReason.Throttled,
            ClickHouseErrorCode.MemoryLimitExceeded or ClickHouseErrorCode.TimeoutExceeded or ClickHouseErrorCode.TooSlow or ClickHouseErrorCode.SocketTimeout
                or ClickHouseErrorCode.NetworkError or ClickHouseErrorCode.NoFreeConnection or ClickHouseErrorCode.AllConnectionTriesFailed
                or ClickHouseErrorCode.Aborted or ClickHouseErrorCode.TableIsReadOnly or ClickHouseErrorCode.SessionNotFound or ClickHouseErrorCode.SessionIsLocked
                or ClickHouseErrorCode.QueryWasCancelled or ClickHouseErrorCode.KeeperException => DataReason.Unavailable,
            ClickHouseErrorCode.TableAlreadyExists or ClickHouseErrorCode.DatabaseAlreadyExists => DataReason.Taken,
            ClickHouseErrorCode.NotImplemented or ClickHouseErrorCode.UnsupportedMethod => DataReason.Unsupported,
            _ => DataReason.Invalid,
        };
}

// --- [EXPERIMENTAL_TCP] ----------------------------------------------------------------

#pragma warning disable CHTCP0001
[Experimental(ClickHouseAddress.ExperimentalTcpDiagnosticId)]
internal sealed class ClickHouseTcpInterpreter(IO<Instant> now, IClickHouseTcpClient client, bool ownsClient, bool writable, int insertBatchSize) : StoreInterpreter(now) {
    private int _disposed;

    protected override StoreCapabilities Capabilities => StoreCapabilities.None;

    public override async ValueTask DisposeAsync() {
        if (Interlocked.Exchange(ref _disposed, 1) is 0 && ownsClient)
            await client.DisposeAsync().ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => IO.fail<TResult>(Fault.Of(DataReason.Unsupported, (Engine: typeof(ClickHouseTcpInterpreter), Scope: scope)));

    private Fin<Unit> Unscoped<TSubject>(object operation, Option<Scope> scope)
        => Fault.Unless(scope.IsNone, DataReason.Unsupported, (Engine: typeof(ClickHouseTcpInterpreter), Subject: typeof(TSubject), Operation: operation, Scope: scope));

    private Fin<Unit> Writable<TSubject>(object operation)
        => Fault.Unless(writable, DataReason.AccessDenied, (Engine: typeof(ClickHouseTcpInterpreter), Subject: typeof(TSubject), Operation: operation));

    private Fin<(string Sql, int ChunkSize)> InsertPlan(string table, Seq<string> columns, ClickHouseTcpInsertOptions? options) {
        int chunkSize = options?.MaxRowsPerBlock ?? insertBatchSize;
        return (Fault.Unless(chunkSize > 0, DataReason.Invalid, (Table: table, MaxRowsPerBlock: chunkSize)),
                ClickHouseTypes.FormatTableReference(table),
                columns.Traverse(ClickHouseTypes.FormatColumnReference).As()
                    .Bind(quoted => Fault.Unless(quoted.Distinct(StringComparer.Ordinal).Count() == quoted.Count, DataReason.Invalid, (Table: table, Columns: columns)).Map(_ => quoted)))
            .Apply((_, quotedTable, quotedColumns) => (
                Sql: quotedColumns.IsEmpty
                    ? $"INSERT INTO {quotedTable} VALUES"
                    : $"INSERT INTO {quotedTable} ({string.Join(", ", quotedColumns)}) VALUES",
                ChunkSize: chunkSize))
            .As();
    }

    private static ClickHouseTcpInsertOptions ChunkOptions(ClickHouseTcpInsertOptions? options, string queryId, int chunkSize, Option<int> chunkNumber) {
        string? dedup = options?.DeduplicationToken;
        string? scopedDedup = string.IsNullOrEmpty(dedup)
            ? dedup
            : chunkNumber.Match(Some: index => string.Create(CultureInfo.InvariantCulture, $"{dedup}-{index}"), None: () => dedup);
        return options is null
            ? new ClickHouseTcpInsertOptions { QueryId = queryId, MaxRowsPerBlock = chunkSize }
            : options with { QueryId = queryId, MaxRowsPerBlock = chunkSize, DeduplicationToken = scopedDedup };
    }

    internal Fin<IO<IO<ClickHouseTcpWriteReceipt>>> InsertRows<TRow>(string table, Seq<TRow> rows, Seq<string> columns, ClickHouseTcpInsertOptions? options,
        Option<Scope> scope) where TRow : class
        => (Writable<TRow>(nameof(InsertRows)), Unscoped<TRow>(nameof(InsertRows), scope), InsertPlan(table, columns, options))
            .Apply((_, _, plan) => rows.IsEmpty
                ? IO.pure(IO.pure(new ClickHouseTcpWriteReceipt([])))
                : IO.liftAsync(async env => {
                    string baseId = string.IsNullOrWhiteSpace(options?.QueryId) ? Guid.CreateVersion7().ToString("N") : options.QueryId;
                    List<string> ids = [];
                    TRow[][] chunks = [.. rows.AsEnumerable().Chunk(plan.ChunkSize)];
                    for (int index = 0; index < chunks.Length; index++) {
                        string id = chunks.Length is 1 ? baseId : string.Create(CultureInfo.InvariantCulture, $"{baseId}-{index + 1}");
                        Option<int> chunkNumber = chunks.Length is 1 ? None : Some(index + 1);
                        await client.InsertRowsAsync(plan.Sql, chunks[index], ChunkOptions(options, id, plan.ChunkSize, chunkNumber), env.Token).ConfigureAwait(false);
                        ids.Add(id);
                    }

                    return new ClickHouseTcpWriteReceipt(toSeq(ids));
                })
                    .MapFail(static error => ClickHouseInterpreter.Faulted(typeof(TRow), error))
                    .Map(IO.pure))
            .As();

    internal Fin<IO<IO<ClickHouseTcpWriteReceipt>>> InsertRows<TRow>(string table, IAsyncEnumerable<TRow> rows, Seq<string> columns, ClickHouseTcpInsertOptions? options,
        Option<Scope> scope) where TRow : class
        => (Writable<TRow>(nameof(InsertRows)), Unscoped<TRow>(nameof(InsertRows), scope), InsertPlan(table, columns, options))
            .Apply((_, _, plan) => IO.liftAsync(async env => {
                string baseId = string.IsNullOrWhiteSpace(options?.QueryId) ? Guid.CreateVersion7().ToString("N") : options.QueryId;
                List<TRow> buffer = new(plan.ChunkSize);
                List<string> ids = [];
                int batchIndex = 0;
                await foreach (TRow row in rows.WithCancellation(env.Token).ConfigureAwait(false)) {
                    buffer.Add(row);
                    if (buffer.Count >= plan.ChunkSize) {
                        batchIndex++;
                        string id = string.Create(CultureInfo.InvariantCulture, $"{baseId}-{batchIndex}");
                        await client.InsertRowsAsync(plan.Sql, buffer, ChunkOptions(options, id, plan.ChunkSize, Some(batchIndex)), env.Token).ConfigureAwait(false);
                        ids.Add(id);
                        buffer.Clear();
                    }
                }

                if (buffer.Count > 0) {
                    batchIndex++;
                    string id = batchIndex is 1 ? baseId : string.Create(CultureInfo.InvariantCulture, $"{baseId}-{batchIndex}");
                    Option<int> chunkNumber = batchIndex is 1 ? None : Some(batchIndex);
                    await client.InsertRowsAsync(plan.Sql, buffer, ChunkOptions(options, id, plan.ChunkSize, chunkNumber), env.Token).ConfigureAwait(false);
                    ids.Add(id);
                }

                return new ClickHouseTcpWriteReceipt(toSeq(ids));
            })
                .MapFail(static error => ClickHouseInterpreter.Faulted(typeof(TRow), error))
                .Map(IO.pure))
            .As();

    internal Fin<IO<IO<ClickHouseTcpWriteReceipt>>> InsertColumns(string table, IReadOnlyList<IColumn> columns, ClickHouseTcpInsertOptions? options, Option<Scope> scope)
        => from _ in Writable<IColumn>(nameof(InsertColumns))
           from unscoped in Unscoped<IColumn>(nameof(InsertColumns), scope)
           from nonEmpty in Fault.Unless(columns is { Count: > 0 } && columns.All(static column => column is not null),
               DataReason.Invalid, (Table: table, Columns: columns is null ? 0 : columns.Count))
           let expectedRows = columns[0].RowCount
           from aligned in Fault.Unless(columns.All(column => column.RowCount == expectedRows), DataReason.Invalid, (Table: table, ExpectedRows: expectedRows))
           from plan in InsertPlan(table, toSeq(columns.Select(static column => column.Name)), options)
           select expectedRows is 0
               ? IO.pure(IO.pure(new ClickHouseTcpWriteReceipt([])))
               : IO.liftAsync(async env => {
                   string id = string.IsNullOrWhiteSpace(options?.QueryId) ? Guid.CreateVersion7().ToString("N") : options.QueryId;
                   await client.InsertAsync(plan.Sql, columns, ChunkOptions(options, id, plan.ChunkSize, None), env.Token).ConfigureAwait(false);
                   return new ClickHouseTcpWriteReceipt([id]);
               })
                   .MapFail(static error => ClickHouseInterpreter.Faulted(typeof(IColumn), error))
                   .Map(IO.pure);

    internal Fin<IO<IO<TState>>> StreamBlocks<TState>(string sql, TState seed, Func<TState, Block, CancellationToken, ValueTask<TState>> step,
        ClickHouseTcpQueryOptions? options, Option<Scope> scope)
        => (Fault.Unless(!string.IsNullOrWhiteSpace(sql), DataReason.Invalid, nameof(sql)), Unscoped<TState>(nameof(StreamBlocks), scope))
            .Apply((_, _) => IO.liftVAsync(async env => {
                TState current = seed;
                await foreach (Block block in client.StreamAsync(sql, options, env.Token).ConfigureAwait(false))
                    current = await step(current, block, env.Token).ConfigureAwait(false);
                return current;
            })
                .MapFail(static error => ClickHouseInterpreter.Faulted(typeof(TState), error))
                .Map(IO.pure))
            .As();

    internal Fin<IO<IO<TResult>>> StreamRows<TRow, TResult>(string sql, Func<IAsyncEnumerable<TRow>, CancellationToken, ValueTask<TResult>> consume,
        ClickHouseTcpQueryOptions? options, Option<Scope> scope) where TRow : class
        => (Fault.Unless(!string.IsNullOrWhiteSpace(sql), DataReason.Invalid, nameof(sql)), Unscoped<TRow>(nameof(StreamRows), scope))
            .Apply((_, _) => IO.liftVAsync(env => consume(client.QueryAsync<TRow>(sql, options, env.Token), env.Token))
                .MapFail(static error => ClickHouseInterpreter.Faulted(typeof(TRow), error))
                .Map(IO.pure))
            .As();

    internal Fin<IO<IO<Seq<TRow>>>> QueryRows<TRow>(string sql, ClickHouseTcpQueryOptions? options, Option<Scope> scope) where TRow : class
        => (Fault.Unless(!string.IsNullOrWhiteSpace(sql), DataReason.Invalid, nameof(sql)), Unscoped<TRow>(nameof(QueryRows), scope))
            .Apply((_, _) => IO.liftAsync(async env => {
                List<TRow> rows = [];
                await foreach (TRow row in client.QueryAsync<TRow>(sql, options, env.Token).ConfigureAwait(false))
                    rows.Add(row);
                return toSeq(rows);
            })
                .MapFail(static error => ClickHouseInterpreter.Faulted(typeof(TRow), error))
                .Map(IO.pure))
            .As();

    internal Fin<IO<IO<string>>> Execute(string sql, ClickHouseTcpQueryOptions? options, Option<Scope> scope)
        => (Fault.Unless(!string.IsNullOrWhiteSpace(sql), DataReason.Invalid, nameof(sql)), Unscoped<Unit>(nameof(Execute), scope))
            .Apply((_, _) => IO.liftAsync(async env => {
                string id = string.IsNullOrWhiteSpace(options?.QueryId) ? Guid.CreateVersion7().ToString("N") : options.QueryId;
                ClickHouseTcpQueryOptions effective = options is null ? new ClickHouseTcpQueryOptions { QueryId = id } : options with { QueryId = id };
                await client.ExecuteAsync(sql, effective, env.Token).ConfigureAwait(false);
                return id;
            })
                .MapFail(static error => ClickHouseInterpreter.Faulted(typeof(ClickHouseTcpInterpreter), error))
                .Map(IO.pure))
            .As();
}
#pragma warning restore CHTCP0001
