using System.Collections.Generic;
using System.Data;
using System.Linq.Expressions;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.Mapping;
using NodaTime;
using Rasm.Traversals;

namespace Rasm.Storage.Records;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SqlAccess {
    Read,
    Write,
    Direct,
}

// --- [SERVICES] ------------------------------------------------------------------------

public abstract partial class SqlInterpreter(IO<Instant> now, SqlDialect dialect, IAsyncDisposable resources, Option<(DataConnection Db, Scope Scope)> ambient)
    : StoreInterpreter(now) {

    // --- [LIFECYCLE]

    protected SqlDialect Dialect { get; } = dialect;

    protected Option<Scope> AmbientScope => ambient.Map(static held => held.Scope);

    protected abstract MappingSchema Mapping { get; }

    protected internal override StoreCapabilities Capabilities
        => StoreCapabilities.ReadTransaction | StoreCapabilities.WriteTransaction | StoreCapabilities.InteractiveTransaction
            | StoreCapabilities.Documents | StoreCapabilities.DeleteDocument | StoreCapabilities.Values
            | StoreCapabilities.Rows | StoreCapabilities.MutateRows | StoreCapabilities.Queues | StoreCapabilities.StreamRows | StoreCapabilities.StreamInserts;

    public override async ValueTask DisposeAsync() {
        await ambient.Match(Some: static _ => ValueTask.CompletedTask, None: resources.DisposeAsync).ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
        GC.SuppressFinalize(this);
    }

    // --- [ENGINE]

    protected abstract IO<T> Opened<T>(SqlAccess access, Option<IsolationLevel> isolation, Func<DataConnection, IO<T>> body);

    protected abstract StoreInterpreter Joined(IO<Instant> now, DataConnection db, Scope scope);

    protected Error Faulted(Error error)
        => error switch {
            ManyErrors multiple => Error.Many(toSeq(multiple.AsIterable()).Map(Faulted)),
            _ when error.Is(Errors.TimedOut) => Fault.Of(StorageReason.Unavailable, GetType(), inner: error),
            _ when Dialect.MapFault(error) is var mapped && !ReferenceEquals(mapped, error) => mapped,
            _ => error.Exception.Bind(SqlTables.LinqFault).Map<Error>(found => Fault.Of(found.Reason, found.Subject, inner: error)).IfNone(error),
        };

    // --- [SESSIONS]

    public Fin<IO<IO<T>>> Session<T>(SqlAccess access, Func<DataConnection, Instant, IO<T>> body, Option<IsolationLevel> isolation = default, Option<Scope> scope = default)
        => Session(access, db => Now.Bind(at => body(db, at)), isolation, scope);

    public Fin<IO<IO<T>>> Session<T>(SqlAccess access, Func<DataConnection, IO<T>> body, Option<IsolationLevel> isolation = default, Option<Scope> scope = default) {
        Option<Scope> current = AmbientScope || scope;
        return Fault
            .Unless(
                current.ForAll(held => (access, held) is (SqlAccess.Read, Scope.ReadTransaction or Scope.WriteTransaction) or (SqlAccess.Write, Scope.WriteTransaction)),
                StorageReason.Unsupported,
                (Engine: GetType(), Access: access, Scope: current))
            .Map(_ => ambient
                .Match(
                    Some: held => IO.lift(() => body(held.Db)).Flatten(),
                    None: () => Opened(access, isolation, body))
                .MapFail(Faulted)
                .Map(IO.pure));
    }

    protected internal override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => IO.lift(Entered(scope, scoped => IO.lift(() => plan(scoped)).Flatten().Flatten())).Flatten();

    protected internal override Fin<IO<IO<TResult>>> RunInteractiveTransaction<TResult>(IsolationLevel isolation, Func<StoreInterpreter, IO<TResult>> work)
        => Entered(new Scope.WriteTransaction(isolation), work).Map(static transaction => transaction.Map(IO.pure));

    private Fin<IO<TResult>> Entered<TResult>(Scope scope, Func<StoreInterpreter, IO<TResult>> work) {
        return Fault.Unless(ambient.IsNone, StorageReason.Invalid, (Engine: GetType(), Scope: scope, Ambient: AmbientScope))
            .Bind(Fin<IO<TResult>> (_) => scope switch {
                Scope.ReadTransaction { Isolation: var isolation } => Open(SqlAccess.Read, isolation),
                Scope.WriteTransaction { Isolation: var isolation } => Open(SqlAccess.Write, isolation),
                Scope.Batch => Fault.Of(StorageReason.Unsupported, (Engine: GetType(), Scope: scope)),
            });

        IO<TResult> Open(SqlAccess access, IsolationLevel isolation)
            => Opened(access, Some(isolation), db => Now.Bind(at => work(Joined(IO.pure(at), db, scope)))).MapFail(Faulted);
    }

    protected internal override Fin<IO<IO<TResult>>> RunSavepoint<TResult>(Func<StoreInterpreter, IO<TResult>> work)
        => ambient.Filter(static held => held.Scope is Scope.WriteTransaction)
            .Bind(static held => Optional(held.Db.Transaction).Filter(static transaction => transaction.SupportsSavepoints))
            .ToFin(Fault.Of(StorageReason.Unsupported, (Engine: GetType(), Scope: AmbientScope)))
            .Map(transaction => (from name in IO.lift(static () => nameof(Operation.Savepoint) + Guid.NewGuid().ToString("N"))
                                 from _ in IO.liftAsync(env => transaction.SaveAsync(name, env.Token).ToUnit())
                                 select name)
                .Using(_ => work(this), (name, result) => when(result.IsFail, IO.liftAsync(() => transaction.RollbackAsync(name, CancellationToken.None).ToUnit()))
                    .As().Bind(_ => IO.liftAsync(() => transaction.ReleaseAsync(name, CancellationToken.None).ToUnit())))
                .MapFail(Faulted)
                .Map(IO.pure));

    // --- [SCHEMA]

    public static StoreSchema Owned(StoreSchema schema, SqlDialect dialect)
        => schema
            .Entity(Celled<Stored<EncodedBytes>>($"{dialect.TablePrefix}documents", dialect), Noticed(dialect, static (CellRow<Stored<EncodedBytes>> row) => row.Scope))
            .Entity(Celled<EncodedBytes>($"{dialect.TablePrefix}values", dialect), Noticed(dialect, static (CellRow<EncodedBytes> row) => row.Scope))
            .Entity(
                map => map
                    .HasAttribute(Named($"{dialect.TablePrefix}work", dialect))
                    .HasPrimaryKey(static row => row.Queue, 0)
                    .HasPrimaryKey(static row => row.Id, 1),
                [
                    new SchemaSpec<WorkRow>.Index(
                        $"{dialect.TablePrefix}work_held",
                        IndexKind.Unique,
                        WorkRow.Reservation),
                    new SchemaSpec<WorkRow>.Index($"{dialect.TablePrefix}work_updated", IndexKind.BTree, [
                        ColumnRef.Of(static (WorkRow row) => row.Queue),
                        ColumnRef.Of(static (WorkRow row) => row.UpdatedAt),
                    ]),
                    new SchemaSpec<WorkRow>.Index(
                        $"{dialect.TablePrefix}work_live",
                        IndexKind.BTree,
                        [
                            ColumnRef.Of(static (WorkRow row) => row.Queue),
                            ColumnRef.Of(static (WorkRow row) => row.Status),
                            ColumnRef.Of(static (WorkRow row) => row.Priority),
                            ColumnRef.Of(static (WorkRow row) => row.VisibleAt),
                            ColumnRef.Of(static (WorkRow row) => row.Id),
                        ],
                        Filter.Compare(static (WorkRow row) => row.Status, WorkStatus.Ready) | Filter.Compare(static (WorkRow row) => row.Status, WorkStatus.Leased),
                        Descending: [ColumnRef.Of(static (WorkRow row) => row.Priority)]),
                    new SchemaSpec<WorkRow>.Check($"{dialect.TablePrefix}work_status", Filter.In(static (WorkRow row) => row.Status, toSeq(Enum.GetValues<WorkStatus>()))),
                    new SchemaSpec<WorkRow>.Traffic(Workload.Hot),
                    .. Noticed(dialect, static row => row.Queue, ColumnRef.Of(static (WorkRow row) => row.Status)),
                ]);

    private static Seq<SchemaSpec<TRow>> Noticed<TRow>(SqlDialect dialect, Expression<Func<TRow, string>> channel, params Seq<ColumnRef<TRow>> of) where TRow : class
        => dialect.EmitNotices ? [new SchemaSpec<TRow>.Notices(ColumnRef.Of(channel), of)] : [];

    private static TableAttribute Named(string table, SqlDialect dialect) => new(table) { Schema = dialect.DatabaseSchema.ValueUnsafe(), IsColumnAttributeRequired = false };

    private static Action<EntityMappingBuilder<CellRow<TCell>>> Celled<TCell>(string table, SqlDialect dialect)
        => map => map
            .HasAttribute(Named(table, dialect))
            .HasPrimaryKey(static row => row.Scope, 0)
            .HasPrimaryKey(static row => row.Key, 1)
            .Property(static row => row.Json).HasDataType(DataType.Json);

    // --- [ROWS]

    protected internal override Fin<IO<IO<Seq<TRow>>>> SelectRows<TRow>(Option<Filter<TRow>> where, Seq<(ColumnRef<TRow> Column, SortOrder Order)> order, Option<int> limit,
        Option<Scope> scope) => SqlTables.Select(Mapping, where, order, limit).Bind(run => Session(SqlAccess.Read, run, scope: scope));

    protected internal override Fin<IO<IO<Seq<TRow>>>> SelectRows<TRow>(Option<Filter<TRow>> where, Seq<RowSort<TRow>> order, Option<RowCursor<TRow>> after, Option<int> limit,
        Option<Scope> scope) => SqlTables.Select(Mapping, where, order, after, limit).Bind(run => Session(SqlAccess.Read, run, scope: scope));

    protected internal override Fin<IO<IO<long>>> CountRows<TRow>(Option<Filter<TRow>> where, Option<Scope> scope)
        => SqlTables.Count(Mapping, where).Bind(run => Session(SqlAccess.Read, run, scope: scope));

    protected internal override Fin<IO<IO<bool>>> ExistsRows<TRow>(Option<Filter<TRow>> where, Option<Scope> scope)
        => SqlTables.Exists(Mapping, where).Bind(run => Session(SqlAccess.Read, run, scope: scope));

    protected internal override Fin<IO<IO<Seq<TResult>>>> QueryRows<TResult>(Func<IDataContext, IQueryable<TResult>> build, Option<Scope> scope)
        => Session(SqlAccess.Read, SqlTables.Query(build), scope: scope);

    protected internal override Fin<IO<IO<TResult>>> StreamRows<TRow, TResult>(Func<IDataContext, IQueryable<TRow>> build,
        Func<IAsyncEnumerable<TRow>, CancellationToken, ValueTask<TResult>> consume, Option<Scope> scope)
        => Session(SqlAccess.Read, SqlTables.Query(build, consume), scope: scope);

    protected internal override Fin<IO<IO<long>>> CopyRows<TRow>(IAsyncEnumerable<TRow> rows, Option<Scope> scope)
        => Session(SqlAccess.Write, db => SqlTables.Copy(db, rows), Some(IsolationLevel.ReadCommitted), scope);

    protected internal override Fin<IO<IO<long>>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope)
        => SqlTables.Write(Mapping, mode, rows, Dialect)
            .Bind(run => Session(SqlAccess.Write, run, Some(IsolationLevel.ReadCommitted), scope));

    protected internal override Fin<IO<IO<long>>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope)
        => SqlTables.Update(Mapping, where, updates).Bind(run => Session(SqlAccess.Write, run, scope: scope));

    protected internal override Fin<IO<IO<long>>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope)
        => SqlTables.Delete(Mapping, where).Bind(run => Session(SqlAccess.Write, run, scope: scope));

    // --- [MAINTENANCE]

    protected IO<Seq<MaintenanceStep>> Cleared<TId>(DataConnection db, Instant at, MaintenanceMode mode, Retention retention) {
        return from values in Removed<CellRow<EncodedBytes>, TId>(db, mode, rows => rows.Where(row => row.ExpiresAt <= at))
               from work in retention.FinishedWork.Map(kept => at - kept).Traverse(Finished).As()
               select values + work.ToSeq().Flatten();

        IO<Seq<MaintenanceStep>> Finished(Instant before)
            => Removed<WorkRow, TId>(db, mode, rows => rows
                .Where(static row => row.Status != WorkStatus.Ready && row.Status != WorkStatus.Leased)
                .Where(row => row.UpdatedAt <= before
                    && (row.HeldKey == null || row.DedupeFor == null || MaintenanceSql.Passed(row.UpdatedAt, row.DedupeFor, at, NodaConstants.NanosecondsPerTick))));
    }

    private IO<Seq<MaintenanceStep>> Removed<TRow, TId>(DataConnection db, MaintenanceMode mode, Func<IQueryable<TRow>, IQueryable<TRow>> spent) where TRow : class {
        int batch = db.Options.BulkCopyOptions.MaxBatchSize is > 0 and var countLimit ? countLimit : 10_000;
        EntityDescriptor entity = db.MappingSchema.GetEntityDescriptor(typeof(TRow));
        Expression<Func<TRow, TId>> rowId = entity.Column<TRow, TId>(Dialect.RowIdColumn);
        return (mode switch {
            MaintenanceMode.Inspect => IO.liftAsync(env => spent(db.GetTable<TRow>()).LongCountAsync(env.Token)),
            MaintenanceMode.Apply => +Monad.recur(0L, removed => IO
                .liftAsync(env => {
                    IQueryable<TId> taken = Dialect.Unlocked(spent(db.GetTable<TRow>()).Take(batch)).Select(rowId).AsCte();
                    return db.GetTable<TRow>().TagQuery(nameof(Maintain)).Where(StoreMapping.Compose(rowId, value => taken.Contains(value))).DeleteAsync(env.Token);
                })
                .Map(count => count < batch ? Next.Done<long, long>(removed + count) : Next.Loop<long, long>(removed + count))),
        })
            .Map(count => Emptied(entity.Name.ToString(), count));
    }

    protected static Seq<MaintenanceStep> Emptied(string subject, long count) => count is 0 ? [] : Seq<MaintenanceStep>(new MaintenanceStep.Removed(subject, count));

    // --- [SEARCH]

    protected Fin<IO<IO<Seq<Hit<TRow>>>>> Searched<TRow, TId>(SearchMode mode, int limit, string rowId, Seq<ColumnDescriptor> fields,
        Option<Expression<Func<TRow, bool>>> predicate,
        Func<Expression<Func<TRow, TId>>, Seq<(string Text, bool IsPhrase, bool IsExcluded)>, int, Fin<Func<DataConnection, IO<Seq<(TId Row, double Score)>>>>> lexical,
        Func<Expression<Func<TRow, TId>>, ReadOnlyMemory<float>, int, Fin<Func<DataConnection, IO<Seq<(TId Row, double Score)>>>>> nearest,
        Option<VectorMetric> vectorMetric = default,
        IComparer<TId>? tieBreaker = null)
        where TRow : class where TId : notnull {
        EntityDescriptor entity = Mapping.GetEntityDescriptor(typeof(TRow));
        Expression<Func<TRow, TId>> id = entity.Column<TRow, TId>(rowId);
        Option<Seq<(string Text, bool IsPhrase, bool IsExcluded)>> words = mode.Words.Map(static query => query.Lexemes.Strict());
        bool fieldOnly = words.Exists(static lexemes => lexemes.IsEmpty);
        if (mode is SearchMode.Lexical && fieldOnly)
            return (
                    Fault.Unless(!fields.IsEmpty, StorageReason.Unsupported, (Row: typeof(TRow), Mode: nameof(SearchMode.Lexical))),
                    predicate.ToFin(Fault.Of(StorageReason.Unsupported, (Row: typeof(TRow), Mode: nameof(SearchMode.Lexical)))))
                .Apply(static (_, filter) => filter)
                .As()
                .Bind(filter => Session(
                    SqlAccess.Read,
                    (db, _) => IO
                        .liftAsync(env => Ordered(
                                db.GetTable<TRow>().TagQuery(nameof(QueryIndex)).Where(filter),
                                entity,
                                id)
                            .Take(limit)
                            .ToArrayAsync(env.Token))
                        .Map(static rows => toSeq(rows).Map(static row => new Hit<TRow>(row, 0d, [])).Strict()),
                    Some(IsolationLevel.RepeatableRead)));

        int depth = mode.CandidateDepth(limit);
        Option<Seq<(string Text, bool IsPhrase, bool IsExcluded)>> activeWords = words.Filter(static lexemes => !lexemes.IsEmpty);
        Option<Func<string, Seq<System.Range>>> highlight = activeWords.Map(SearchQuery.Highlighter);
        Func<DataConnection, IO<Seq<(TId Row, double Score)>>> unasked = static _ => IO.pure(Seq<(TId Row, double Score)>());
        return (
                SearchIndex.ValidateFusion(mode, vectorMetric),
                fieldOnly ? Fault.Unless(!fields.IsEmpty, StorageReason.Unsupported, (Row: typeof(TRow), Mode: nameof(SearchMode.Lexical))) : unit,
                activeWords.Traverse(terms => lexical(id, terms, depth)).As(),
                mode.Nearest.Traverse(embedding => nearest(id, embedding, depth)).As())
            .Apply((_, _, worded, embedded) => (Worded: worded.IfNone(unasked), Embedded: embedded.IfNone(unasked)))
            .As()
            .Bind(sides => Session(
                SqlAccess.Read,
                (db, _) => from matches in sides.Worded(db)
                           from vectors in sides.Embedded(db)
                           from ranked in IO.lift(SearchIndex.Fuse(mode, matches, vectors, limit, vectorMetric, tieBreaker))
                           from hits in Read(db, highlight, id, fields, ranked)
                           select hits,
                Some(IsolationLevel.RepeatableRead)));

        static IQueryable<TRow> Ordered(IQueryable<TRow> rows, EntityDescriptor descriptor, Expression<Func<TRow, TId>> fallback)
            => descriptor.PrimaryKey.IsEmpty
                ? rows.OrderBy(fallback)
                : descriptor.PrimaryKey.Fold(rows, static (ordered, column) => {
                    ParameterExpression row = Expression.Parameter(typeof(TRow), "row");
                    Expression<Func<TRow, object?>> key = Expression.Lambda<Func<TRow, object?>>(Expression.Convert(Expression.MakeMemberAccess(row, column.MemberInfo), typeof(object)), row);
                    return ordered.ThenOrBy(key);
                });
    }

    private static IO<Seq<Hit<TRow>>> Read<TRow, TId>(DataConnection db, Option<Func<string, Seq<System.Range>>> highlight, Expression<Func<TRow, TId>> rowId,
        Seq<ColumnDescriptor> fields, Seq<(TId Row, double Score)> ranked) where TRow : class where TId : notnull
        => ranked.IsEmpty
            ? IO.pure(Seq<Hit<TRow>>())
            : IO
                .liftAsync(env => {
                    IEnumerable<TId> ids = ranked.Map(static hit => hit.Row).AsEnumerable();
                    return db.GetTable<TRow>()
                        .TagQuery(nameof(QueryIndex))
                        .Where(StoreMapping.Compose(rowId, value => ids.Contains(value)))
                        .Select(StoreMapping.Project(rowId, static (row, id) => new { Id = id, Row = row }))
                        .ToArrayAsync(env.Token);
                })
                .Map(found => toSeq(ranked.Join(
                        found,
                        static hit => hit.Row,
                        static row => row.Id,
                        (hit, row) => new Hit<TRow>(
                            row.Row,
                            hit.Score,
                            highlight.ToSeq().Bind(spans => fields.Map(field => (
                                Field: field.MemberName,
                                Spans: Optional(field.GetProviderValue(row.Row) as string).ToSeq().Bind(spans)))))))
                    .Strict());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class MaintenanceSql {
    [Sql.Expression(ProviderName.PostgreSQL, "{0} + {1} <= {2}", ServerSideOnly = true, IsPredicate = true)]
    [Sql.Expression(ProviderName.SQLite, "{0} + {1} / {3} + ({1} % {3} > 0) <= {2}", ServerSideOnly = true, IsPredicate = true)]
    internal static bool Passed(Instant from, NodaTime.Duration? span, Instant at, long tick) => throw new ServerSideOnlyException(nameof(Passed));
}
