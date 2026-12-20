using System.Collections.Generic;
using System.Data.Common;
using System.Linq.Expressions;
using ClickHouse.Driver;
using ClickHouse.Driver.ADO.Parameters;
using ClickHouse.Driver.Copy;
using ClickHouse.Driver.Tcp;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.DataProvider.ClickHouse;
using LinqToDB.Mapping;
using NodaTime;
using Rasm.Storage.Records;
using Rasm.Traversals;

namespace Rasm.Databases.ClickHouse;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ClickHouseInterpreter(IO<Instant> now, ClickHouseDatabase database, Option<ClickHouseBatch> batch) : StoreInterpreter(now) {
    // --- [LIFECYCLE]

    protected override StoreCapabilities Capabilities => StoreCapabilities.Batch | StoreCapabilities.Rows | StoreCapabilities.StreamRows
        | (database.Writable ? StoreCapabilities.MutateRows | StoreCapabilities.StreamInserts : StoreCapabilities.None);

    public override async ValueTask DisposeAsync() {
        await batch.Match(Some: static _ => ValueTask.CompletedTask, None: database.DisposeAsync).ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    private static Execution<TResult> Run<TResult>(Type subject, IO<TResult> body, Func<TResult, object>? receipt = null)
        => Execution.Direct(body.MapFail(error => Faulted(subject, error)), receipt);

    private Execution<TResult> Run<TResult>(Type subject, Func<DataConnection, IO<TResult>> body)
        => batch.Match(
            Some: held => Execution.Deferred(IO.pure(body(held.Rows).MapFail(error => Faulted(subject, error)))),
            None: () => Run(subject, database.Rows.Using(body)));

    private Execution<long> RunMutation(Type subject, Func<DataConnection, IO<long>> body)
        => Run(subject, database.RowsWith(mutationsSync: Some(2)).Using(body), count => (subject, count));

    // --- [SCOPES]

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<Execution<TResult>>> plan)
        => scope switch {
            Scope.Batch => database.Rows.Using(connection => {
                ClickHouseBatch pending = new(connection);
                return from prepared in IO.lift(() => plan(new ClickHouseInterpreter(Now, database, pending)))
                       from read in prepared.Submit()
                       from copied in pending.Flush()
                       from value in read.MapFail(error => StorageFailure.After(copied, error))
                       select value;
            })
                .MapFail(static error => Faulted(typeof(ClickHouseAddress), error)),
            Scope.ReadTransaction or Scope.WriteTransaction => IO.fail<TResult>(Fault.Of(StorageReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Scope: scope))),
        };

    private Fin<Unit> Unbatched<TRow>(object change, Option<Scope> scope)
        => Fault.Unless(batch.IsNone && scope.IsNone, StorageReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Change: change, Scope: scope));

    private Fin<Unit> Writable<TRow>(object change)
        => Fault.Unless(database.Writable, StorageReason.AccessDenied, (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Change: change));

    private Fin<ReplacementLayout> ReplacingLayout<TRow>(object operation) where TRow : class
        => database.Layouts.Find(typeof(TRow))
            .Bind(static layout => layout.Replacement)
            .ToFin(Fault.Of(StorageReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Operation: operation)));

    // --- [TABLES]

    internal Fin<Execution<Unit>> Optimize<T>(OptimizeMode mode, Option<Scope> scope) where T : class
        => (Fault.Unless(Enum.IsDefined(mode), StorageReason.Invalid, (Row: typeof(T), Mode: mode)),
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

    protected override Fin<Execution<Seq<SchemaStep>>> Reconcile(SchemaMode mode) => Reconcile(mode, None, None);

    internal Fin<Execution<Seq<SchemaStep>>> Reconcile(SchemaMode mode, Option<Scope> scope, Option<Func<IO<Seq<SchemaStep>>, IO<Seq<SchemaStep>>>> withWritesPaused)
        => (Fault.Unless(Enum.IsDefined(mode), StorageReason.Invalid, mode),
                mode is SchemaMode.PlanOnly ? unit : Writable<StoreSchema>(mode),
                Unbatched<StoreSchema>(mode, scope))
            .Apply((_, _, _) => Run(typeof(StoreSchema), ClickHouseSchema.Reconcile(database, mode, withWritesPaused)))
            .As();

    internal Fin<Execution<TResult>> Export<TResult>(string query, Option<string> format, Func<Stream, CancellationToken, ValueTask<TResult>> consume,
        QueryOptions? options, Option<Scope> scope) {
        Fin<string> validatedSql = Fault.Unless(!string.IsNullOrWhiteSpace(query), StorageReason.Invalid, nameof(query))
            .Bind(_ => format.Match(
                Some: token => ClickHouseTypes.ValidateFormat(token).Bind(valid => {
                    string trimmed = query.TrimEnd();
                    return Fault.Unless(trimmed[^1] is not ';', StorageReason.Invalid, (Query: query, Format: valid))
                        .Map(_ => $"{trimmed} FORMAT {valid}");
                }),
                None: () => query));
        return (validatedSql, Unbatched<TResult>(nameof(Export), scope))
            .Apply((sql, _) => Run(typeof(TResult), IO.liftAsync(env => database.Source.GetClient().ExecuteRawResultAsync(sql, options, env.Token))
                .Using(raw => IO.liftAsync(raw.ReadDecompressedStreamAsync).Bind(stream => IO.liftVAsync(env => consume(stream, env.Token))),
                    static raw => IO.lift(raw.Dispose))))
            .As();
    }

    internal Fin<Execution<Unit>> Import<TRow>(string format, IO<Stream> source, Seq<ColumnRef<TRow>> columns, QueryOptions? options, bool compress, Option<Scope> scope)
        where TRow : class {
        EntityDescriptor entity = database.Mapping.GetEntityDescriptor(typeof(TRow));
        return (Writable<TRow>(nameof(Import)),
                Unbatched<TRow>(nameof(Import), scope),
                ClickHouseTypes.ValidateFormat(format),
                ClickHouseTypes.TableName(entity),
                columns.Traverse(column => entity.Described(column.MemberName)
                    .Bind(static held => ClickHouseTypes.ValidateIdentifier(held.ColumnName).Map(ClickHouseTypes.Quoted))).As())
            .Apply((_, _, validFormat, table, selected) => Run(typeof(TRow), source
                .Using(stream => IO.liftAsync(env => database.Source.GetClient().InsertRawStreamAsync(
                        table,
                        stream,
                        validFormat,
                        selected.IsEmpty ? null : selected,
                        useCompression: compress,
                        options: options,
                        cancellationToken: env.Token))
                    .Using(static _ => unitIO, static response => IO.lift(response.Dispose)))))
            .As();
    }

    protected override Fin<Execution<Seq<TRow>>> SelectRows<TRow>(RowQuery<TRow> query, Option<Scope> scope)
        => SelectMode(ClickHouseReadMode.Physical, query);

    protected override Fin<Execution<long>> CountRows<TRow>(Option<Filter<TRow>> where, Option<Scope> scope)
        => SqlTables.Count(database.Mapping, where).Map(body => Run(typeof(TRow), body));

    protected override Fin<Execution<bool>> ExistsRows<TRow>(Option<Filter<TRow>> where, Option<Scope> scope)
        => SqlTables.Exists(database.Mapping, where).Map(body => Run(typeof(TRow), body));

    protected override Fin<Execution<Seq<TResult>>> QueryRows<TResult>(Func<IDataContext, IQueryable<TResult>> build, Option<Scope> scope)
        => Run(typeof(TResult), SqlTables.Query(build));

    protected override Fin<Execution<TResult>> StreamRows<TRow, TResult>(Func<IDataContext, IQueryable<TRow>> build,
        Func<IAsyncEnumerable<TRow>, CancellationToken, ValueTask<TResult>> consume, Option<Scope> scope)
        => Run(typeof(TRow), SqlTables.Query(build, consume));

    protected override Fin<Execution<long>> CopyRows<TRow>(IAsyncEnumerable<TRow> rows, Option<Scope> scope)
        => (Writable<TRow>(nameof(CopyRows)), Unbatched<TRow>(nameof(CopyRows), scope), database.CopyStream(rows))
            .Apply((_, _, copy) => Run(typeof(TRow), copy, count => (Row: typeof(TRow), Count: count)))
            .As();

    // --- [QUERY]

    private Fin<Execution<TResult>> Read<TRow, TResult>(ClickHouseReadMode mode,
        Func<Func<DataConnection, IQueryable<TRow>>?, Fin<Func<DataConnection, IO<TResult>>>> plan) where TRow : class
        => (mode switch {
            ClickHouseReadMode.Physical => plan(null),
            ClickHouseReadMode.Logical => ReplacingLayout<TRow>(mode).Bind(_ => plan(static db => db.GetTable<TRow>().AsClickHouse().FinalHint())),
        }).Map(body => Run(typeof(TRow), body));

    internal Fin<Execution<Seq<TRow>>> SelectMode<TRow>(ClickHouseReadMode mode, RowQuery<TRow> query, Func<EntityDescriptor, Seq<ColumnDescriptor>>? uniqueKey = null)
        where TRow : class
        => Read<TRow, Seq<TRow>>(mode, source => SqlTables.Select(database.Mapping, query, source, uniqueKey ?? (mode switch {
            ClickHouseReadMode.Logical => entity => database.Layouts.Find(entity.ObjectType).Bind(static layout => layout.Replacement)
                .Map(replacement => toSeq(entity.Columns).Filter(column => replacement.SortKey.Exists(name => string.Equals(name, column.ColumnName, StringComparison.Ordinal))).Strict())
                .IfNone([]),
            ClickHouseReadMode.Physical => static _ => [],
        })));

    internal Fin<Execution<long>> CountMode<TRow>(ClickHouseReadMode mode, Option<Filter<TRow>> where) where TRow : class
        => Read<TRow, long>(mode, source => SqlTables.Count(database.Mapping, where, source));

    internal Fin<Execution<bool>> ExistsMode<TRow>(ClickHouseReadMode mode, Option<Filter<TRow>> where) where TRow : class
        => Read<TRow, bool>(mode, source => SqlTables.Exists(database.Mapping, where, source));

    internal Fin<Execution<Seq<TResult>>> QueryWithTables<TResult>(Func<IDataContext, ClickHouseTables, IQueryable<TResult>> build)
        => Run(typeof(TResult), SqlTables.Query(db => build(db, new ClickHouseTables(db, database.Layouts))));

    internal Fin<Execution<TResult>> StreamWithTables<TRow, TResult>(Func<IDataContext, ClickHouseTables, IQueryable<TRow>> build,
        Func<IAsyncEnumerable<TRow>, CancellationToken, ValueTask<TResult>> consume)
        => Run(typeof(TRow), SqlTables.Query(db => build(db, new ClickHouseTables(db, database.Layouts)), consume));

    internal Fin<Execution<TResult>> QuerySql<TResult>(string sql, ClickHouseParameterCollection? parameters, QueryOptions? options,
        Func<DbDataReader, CancellationToken, ValueTask<TResult>> consume, Option<Scope> scope)
        => (Fault.Unless(!string.IsNullOrWhiteSpace(sql), StorageReason.Invalid, nameof(sql)), Unbatched<TResult>(nameof(QuerySql), scope))
            .Apply((_, _) => Run(typeof(TResult), IO.liftAsync(env => database.Source.GetClient().ExecuteReaderAsync(sql, parameters, options, env.Token))
                .Using(reader => IO.liftVAsync(env => consume(reader, env.Token)))))
            .As();

    // --- [WRITES]

    protected override Fin<Execution<long>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope)
        => Writable<TRow>(mode).Bind(_ => mode switch {
            WriteMode.Insert or WriteMode.BulkCopy => Inserted(rows),
            WriteMode.Upsert or WriteMode.Merge => Keys<TRow>(mode).Bind(_ => Inserted(rows)),
            WriteMode.Update => from allowed in Unbatched<TRow>(mode, scope)
                                from keys in Keys<TRow>(mode)
                                from plan in rows.IsEmpty
                                    ? Execution.Direct(IO.pure(0L))
                                    : database.CopyRows<TRow>().Map(copy => Run(typeof(TRow),
                                        database.Rows.Using(db => UpdateKeyed(db, keys, rows, copy)), count => (Row: typeof(TRow), Count: count)))
                                select plan,
            WriteMode.Delete => from allowed in Unbatched<TRow>(mode, scope)
                                from keys in Keys<TRow>(mode)
                                select rows.IsEmpty
                                    ? Execution.Direct(IO.pure(0L))
                                    : RunMutation(typeof(TRow), db => DeleteKeyed(db, keys, rows)),
        });

    internal Fin<Execution<long>> AppendUpsert<TRow>(Seq<TRow> rows, Option<Scope> scope) where TRow : class
        => from allowed in Fault.Unless(scope.ForAll(static held => held is Scope.Batch), StorageReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Scope: scope))
           from writable in Writable<TRow>(nameof(AppendUpsert))
           from layout in ReplacingLayout<TRow>(nameof(AppendUpsert))
           from versioned in Fault.Unless(layout.Version.IsSome, StorageReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Operation: nameof(AppendUpsert)))
           from keys in ValidReplacementKeys<TRow>(nameof(AppendUpsert), layout)
           from insert in Inserted(rows)
           select insert;

    internal Fin<Execution<long>> AppendTombstones<TRow>(Seq<TRow> rows, Option<Scope> scope) where TRow : class
        => from allowed in Fault.Unless(scope.ForAll(static held => held is Scope.Batch), StorageReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Scope: scope))
           from writable in Writable<TRow>(nameof(AppendTombstones))
           from layout in ReplacingLayout<TRow>(nameof(AppendTombstones))
           from deleted in layout.Deleted.ToFin(Fault.Of(StorageReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Operation: nameof(AppendTombstones))))
           from versioned in Fault.Unless(layout.Version.IsSome, StorageReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Row: typeof(TRow), Operation: nameof(AppendTombstones)))
           from keys in ValidReplacementKeys<TRow>(nameof(AppendTombstones), layout)
           from marked in Fault.Unless(
               rows.ForAll(row => deleted.MemberAccessor.GetValue(row) is true or (byte)1),
               StorageReason.Invalid,
               (Row: typeof(TRow), DeletedColumn: deleted.ColumnName))
           from insert in Inserted(rows)
           select insert;

    private Fin<Seq<ColumnDescriptor>> ValidReplacementKeys<TRow>(object mode, ReplacementLayout layout) where TRow : class {
        Seq<ColumnDescriptor> keys = database.Mapping.GetEntityDescriptor(typeof(TRow)).PrimaryKey;
        Seq<string> names = keys.Map(static key => key.ColumnName);
        return Fault.Unless(!keys.IsEmpty && toHashSet(layout.SortKey) == toHashSet(names),
                StorageReason.Invalid,
                (Row: typeof(TRow), Mode: mode, Keys: names, Order: layout.SortKey))
            .Map(_ => keys);
    }

    private Fin<Seq<ColumnDescriptor>> Keys<TRow>(WriteMode mode) where TRow : class {
        Seq<ColumnDescriptor> keys = database.Mapping.GetEntityDescriptor(typeof(TRow)).PrimaryKey;
        return mode is WriteMode.Delete
            ? Fault.Unless(!keys.IsEmpty, StorageReason.Invalid, (Row: typeof(TRow), Mode: mode)).Map(_ => keys)
            : ReplacingLayout<TRow>(mode).Bind(layout => ValidReplacementKeys<TRow>(mode, layout));
    }

    private Fin<Execution<long>> Inserted<TRow>(Seq<TRow> rows) where TRow : class
        => rows.IsEmpty
            ? Execution.Direct(IO.pure(0L))
            : database.CopyRows<TRow>().Map(copy => batch.Match(
                Some: held => Execution.Deferred(held.Insert(rows, copy)),
                None: () => Run(typeof(TRow), copy(rows), count => (Row: typeof(TRow), Count: count))));

    private IO<long> DeleteKeyed<TRow>(DataConnection db, Seq<ColumnDescriptor> keys, Seq<TRow> rows) where TRow : class
        => Keyed(rows, row => SqlTables.Key(keys, row), (candidates, _) => SqlTables.Delete(
            db.GetTable<TRow>().Where(row => Enumerable.Contains(candidates, row)), Counted));

    private IO<long> UpdateKeyed<TRow>(DataConnection db, Seq<ColumnDescriptor> keys, Seq<TRow> rows, Func<IEnumerable<TRow>, IO<long>> copy) where TRow : class {
        ParameterExpression row = Expression.Parameter(typeof(TRow), "row");
        Expression<Func<TRow, object?[]>> project = Expression.Lambda<Func<TRow, object?[]>>(
            Expression.NewArrayInit(typeof(object), keys.Map(key => Expression.Convert(Expression.MakeMemberAccess(row, key.MemberInfo), typeof(object)))), row);
        return Keyed(rows, item => keys.Map(key => NormalizedKeyPart(key.MemberAccessor.GetValue(item))).Strict(),
            (candidates, chunk) => IO.liftAsync(env => db.GetTable<TRow>().AsClickHouse().FinalHint()
                    .Where(item => Enumerable.Contains(candidates, item)).Select(project).ToArrayAsync(env.Token))
                .Bind(found => {
                    LanguageExt.HashSet<Seq<object?>> existing = toHashSet(found.Select(static values => toSeq(values).Map(NormalizedKeyPart).Strict()));
                    Seq<TRow> kept = toSeq(chunk.Where(pair => existing.Contains(pair.Key)).Select(static pair => pair.Row)).Strict();
                    return kept.IsEmpty ? IO.pure(0L) : copy(kept);
                }));
    }

    private IO<long> Keyed<TRow>(Seq<TRow> rows, Func<TRow, Seq<object?>> key, Func<TRow[], (TRow Row, Seq<object?> Key)[], IO<long>> change)
        where TRow : class
        => toSeq(rows.Rev().Map(row => (Row: row, Key: key(row))).DistinctBy(static pair => pair.Key).Reverse().Chunk(database.KeyBatchSize))
            .FoldM(0L, (count, batchRows) => change([.. batchRows.Select(static pair => pair.Row)], batchRows).Map(changed => count + changed));

    private static object? NormalizedKeyPart(object? value)
        => value switch {
            byte[] bytes => toSeq(bytes),
            ImmutableArray<byte> bytes => bytes.IsDefault ? Seq<byte>() : toSeq(bytes),
            ReadOnlyMemory<byte> memory => toSeq(memory.ToArray()),
            Memory<byte> memory => toSeq(memory.ToArray()),
            _ => value,
        };

    // --- [MUTATIONS]

    protected override Fin<Execution<long>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope)
        => (Writable<TRow>(nameof(UpdateRows)), Unbatched<TRow>(nameof(UpdateRows), scope), SqlTables.Update(database.Mapping, where, updates, Counted))
            .Apply((_, _, update) => RunMutation(typeof(TRow), update))
            .As();

    protected override Fin<Execution<long>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope)
        => (Writable<TRow>(nameof(DeleteRows)), Unbatched<TRow>(nameof(DeleteRows), scope), SqlTables.Delete(database.Mapping, where, Counted))
            .Apply((_, _, delete) => RunMutation(typeof(TRow), delete))
            .As();

    internal Fin<Execution<ClickHouseMutationOutcome>> LightweightDelete<TRow>(Filter<TRow> where, Option<string> queryId, Option<Scope> scope) where TRow : class {
        EntityDescriptor entity = database.Mapping.GetEntityDescriptor(typeof(TRow));
        return (Writable<TRow>(nameof(LightweightDelete)),
                Unbatched<TRow>(nameof(LightweightDelete), scope),
                Fault.Unless(queryId.ForAll(static id => !string.IsNullOrWhiteSpace(id)), StorageReason.Invalid, nameof(queryId)),
                ClickHouseTypes.TableName(entity),
                ClickHouseTypes.FilterSql(database.Mapping, where))
            .Apply((_, _, _, table, predicate) => ExecuteMutation<TRow>(queryId, id =>
                IO.liftAsync(env => database.Source.GetClient().ExecuteNonQueryAsync(
                        $"DELETE FROM {table} WHERE {predicate}", options: new QueryOptions { QueryId = id }, cancellationToken: env.Token))
                    .Map<ClickHouseMutationOutcome>(_ => new ClickHouseMutationOutcome.LightweightDeleted(id))))
            .As();
    }

    internal Fin<Execution<ClickHouseMutationOutcome>> MutateUpdate<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, ClickHouseMutationMode mode,
        Option<string> queryId, Option<Scope> scope) where TRow : class
        => (Writable<TRow>(nameof(MutateUpdate)),
                Unbatched<TRow>(nameof(MutateUpdate), scope),
                Fault.Unless(Enum.IsDefined(mode) && !updates.IsEmpty && queryId.ForAll(static id => !string.IsNullOrWhiteSpace(id)),
                    StorageReason.Invalid, (Row: typeof(TRow), Mode: mode, Updates: updates.Count, QueryId: queryId)),
                SqlTables.Update(database.Mapping, where, updates))
            .Apply((_, _, _, update) => RunMutation<TRow>(mode, queryId, update))
            .As();

    internal Fin<Execution<ClickHouseMutationOutcome>> MutateDelete<TRow>(Filter<TRow> where, ClickHouseMutationMode mode, Option<string> queryId, Option<Scope> scope)
        where TRow : class
        => (Writable<TRow>(nameof(MutateDelete)),
                Unbatched<TRow>(nameof(MutateDelete), scope),
                Fault.Unless(Enum.IsDefined(mode) && queryId.ForAll(static id => !string.IsNullOrWhiteSpace(id)),
                    StorageReason.Invalid, (Row: typeof(TRow), Mode: mode, QueryId: queryId)),
                SqlTables.Delete(database.Mapping, where))
            .Apply((_, _, _, delete) => RunMutation<TRow>(mode, queryId, delete))
            .As();

    private Execution<ClickHouseMutationOutcome> RunMutation<TRow>(ClickHouseMutationMode mode, Option<string> queryId, Func<DataConnection, IO<long>> body)
        where TRow : class {
        int sync = mode switch {
            ClickHouseMutationMode.SubmitAsync => 0,
            ClickHouseMutationMode.WaitLocal => 1,
            ClickHouseMutationMode.WaitReplicas => 2,
        };
        return ExecuteMutation<TRow>(queryId, id => database.RowsWith(Some(id), Some(sync)).Using(body)
            .Map<ClickHouseMutationOutcome>(_ => mode is ClickHouseMutationMode.SubmitAsync
                ? new ClickHouseMutationOutcome.Submitted(id)
                : new ClickHouseMutationOutcome.Completed(id, mode)));
    }

    private static Execution<ClickHouseMutationOutcome> ExecuteMutation<TRow>(Option<string> queryId, Func<string, IO<ClickHouseMutationOutcome>> execute)
        => Execution.Direct(queryId.Match(Some: IO.pure, None: static () => IO.lift(static () => Guid.CreateVersion7().ToString("N")))
            .Bind(id => IO.liftVAsync(env => IO.liftVAsync(() => execute(id).RunAsync(env))
                .MapFail(error => new StorageFailure(WriteDisposition.Unknown, (Row: typeof(TRow), QueryId: id), Faulted(typeof(TRow), error)))
                .Uninterrupted.RunAsync(env))), static receipt => receipt);

    private static IO<long> Counted<TRow>(IQueryable<TRow> held, IO<long> mutation) where TRow : class
        => from count in IO.liftAsync(env => held.LongCountAsync(env.Token))
           from applied in when(count > 0, mutation.Map(static _ => unit)).As()
           select count;

    // --- [FAULTS]

    internal static Error Faulted(object subject, Error error)
        => Error.Many(error.FoldM(leaf => Seq(leaf switch {
            _ when leaf.IsType<Fault<StorageReason>>() || leaf.IsType<StorageFailure>() => leaf,
            _ when leaf.Is(Errors.TimedOut) => Fault.Of(StorageReason.Unavailable, subject, inner: leaf),
            _ when leaf.Exception.ValueUnsafe() is ErrorException raised && raised.ToError() is var original && original.IsType<Fault<StorageReason>>() => original,
            _ => leaf.Exception.Bind(Classified).Map<Error>(held => Fault.Of(held.Reason, subject, held.Row, leaf)).IfNone(leaf),
        })).As());

    private static Option<(StorageReason Reason, Option<int> Row)> Classified(Exception thrown)
        => thrown switch {
            ClickHouseServerException { ErrorCode: var code } => (ClassifiedCode((ClickHouseErrorCode)code), Option<int>.None),
            ClickHouseTcpServerException { Code: var code } => (ClassifiedCode(code), Option<int>.None),
            ClickHouseTcpConnectionException => (StorageReason.Unavailable, Option<int>.None),
            ClickHouseTcpProtocolException => (StorageReason.Corrupt, Option<int>.None),
            ClickHouseTcpException => Optional(thrown.InnerException).Bind(Classified) || Some((Reason: StorageReason.Invalid, Row: Option<int>.None)),
            ClickHouseBulkCopySerializationException { RowIndex: var row } => (StorageReason.Invalid, Some(row)),
            HttpRequestException or TimeoutException => (StorageReason.Unavailable, Option<int>.None),
            LinqToDB.Common.LinqToDBConvertException => (StorageReason.Corrupt, Option<int>.None),
            LinqToDBException => Optional(thrown.InnerException).Bind(Classified) || Some((Reason: StorageReason.Invalid, Row: Option<int>.None)),
            _ => Optional(thrown.InnerException).Bind(Classified),
        };

    private static StorageReason ClassifiedCode(ClickHouseErrorCode code)
        => code switch {
            ClickHouseErrorCode.UnknownTable or ClickHouseErrorCode.TableIsDropped or ClickHouseErrorCode.UnknownDatabase or ClickHouseErrorCode.NoSuchColumnInTable
                or ClickHouseErrorCode.UnknownIdentifier => StorageReason.SchemaBlocked,
            ClickHouseErrorCode.AccessDenied or ClickHouseErrorCode.AuthenticationFailed or ClickHouseErrorCode.UnknownUser or ClickHouseErrorCode.WrongPassword
                or ClickHouseErrorCode.RequiredPassword or ClickHouseErrorCode.IpAddressNotAllowed or ClickHouseErrorCode.ReadOnly => StorageReason.AccessDenied,
            ClickHouseErrorCode.TooManySimultaneousQueries or ClickHouseErrorCode.TooManyParts or ClickHouseErrorCode.ServerOverloaded => StorageReason.Throttled,
            ClickHouseErrorCode.MemoryLimitExceeded or ClickHouseErrorCode.TimeoutExceeded or ClickHouseErrorCode.TooSlow or ClickHouseErrorCode.SocketTimeout
                or ClickHouseErrorCode.NetworkError or ClickHouseErrorCode.NoFreeConnection or ClickHouseErrorCode.AllConnectionTriesFailed
                or ClickHouseErrorCode.Aborted or ClickHouseErrorCode.TableIsReadOnly or ClickHouseErrorCode.SessionNotFound or ClickHouseErrorCode.SessionIsLocked
                or ClickHouseErrorCode.QueryWasCancelled or ClickHouseErrorCode.KeeperException => StorageReason.Unavailable,
            ClickHouseErrorCode.TableAlreadyExists or ClickHouseErrorCode.DatabaseAlreadyExists => StorageReason.Taken,
            ClickHouseErrorCode.NotImplemented or ClickHouseErrorCode.UnsupportedMethod => StorageReason.Unsupported,
            _ => StorageReason.Invalid,
        };
}
