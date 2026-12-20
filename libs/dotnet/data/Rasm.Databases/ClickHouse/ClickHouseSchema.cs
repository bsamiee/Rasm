using ClickHouse.Driver;
using ClickHouse.Driver.Tcp;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.Internal.SqlProvider;
using LinqToDB.Mapping;
using Rasm.Storage.Records;
using Rasm.Traversals;

namespace Rasm.Databases.ClickHouse;

// --- [MODELS] --------------------------------------------------------------------------

[Table("tables", Database = "system")]
file sealed record SystemTable(
    [property: Column("database")] string Database,
    [property: Column("name")] string Name,
    [property: Column("uuid")] Guid Uuid,
    [property: Column("engine_full")] string EngineFull) {
    internal static IQueryable<SystemTable> Find(DataConnection db, string[] catalogs, string[] names)
        => db.GetTable<SystemTable>().Where(row => Enumerable.Contains(catalogs, row.Database) && Enumerable.Contains(names, row.Name));

    internal bool Declares(string clauses, params Seq<string> following)
        => string.Equals(EngineFull, clauses, StringComparison.Ordinal) || following.Exists(clause => EngineFull.StartsWith($"{clauses} {clause} ", StringComparison.Ordinal));
}

[Table("columns", Database = "system")]
file sealed record SystemColumn(
    [property: Column("database")] string Database,
    [property: Column("table")] string Table,
    [property: Column("name")] string Name,
    [property: Column("type")] string Type,
    [property: Column("default_kind")] string DefaultKind,
    [property: Column("default_expression")] string DefaultExpression,
    [property: Column("compression_codec")] string Codec) {
    internal ColumnShape Shape
        => new(
            Name,
            Type,
            DefaultKind.Length > 0 ? Some((DefaultKind, DefaultExpression)) : None,
            Codec.Length > 0 ? Some(Codec) : None);
}

file sealed record ColumnShape(string Name, string Type, Option<(string Kind, string Expression)> Default, Option<string> Codec) {
    internal string Definition => string.Join(' ', Seq(
        Some(Type),
        Default.Map(static clause => $"{clause.Kind} {clause.Expression}"),
        Codec).Somes());

    internal Seq<SchemaStep> Changes(string catalog, string table, ColumnShape live) {
        string modify = $"ALTER TABLE {ClickHouseTypes.Qualified(catalog, table)} MODIFY COLUMN {ClickHouseTypes.Quoted(Name)}";
        return string.Equals(Type, live.Type, StringComparison.Ordinal)
            ? Seq(
                Default != live.Default ? Some<SchemaStep>(new SchemaStep.Alter(table, Default.Match(
                    Some: clause => $"{modify} {clause.Kind} {clause.Expression}",
                    None: () => $"{modify} REMOVE {live.Default.Map(static clause => clause.Kind).IfNone("")}"))) : None,
                Codec != live.Codec ? Some<SchemaStep>(new SchemaStep.Alter(table, Codec.Match(
                    Some: codec => $"{modify} {codec}", None: () => $"{modify} REMOVE CODEC"))) : None).Somes()
            : [new SchemaStep.Rebuild(table, [$"{modify} {Definition}"])];
    }
}

internal sealed record TableReplacement(string Catalog, string Name, Guid Original, Guid Staged, string Create, string Copy) {
    private string StageName => $"_{Staged:N}_rebuild";
    private string Stage => ClickHouseTypes.Qualified(Catalog, StageName);
    private string Target => ClickHouseTypes.Qualified(Catalog, Name);
    private string Exchange => $"EXCHANGE TABLES {Stage} AND {Target}";
    private string Drop => $"DROP TABLE IF EXISTS {Stage}";

    internal SchemaStep.Rebuild Step => new(Name, [Create, Copy, Exchange, Drop]);

    internal IO<Unit> Apply(ClickHouseDatabase database, DataConnection db) {
        string[] catalogs = [Catalog];
        string[] names = [Name, StageName];
        string exchangeId = $"{Staged:N}-{nameof(Exchange)}";

        IO<(Option<Guid> Target, Option<Guid> Stage)> Inspect(DataConnection connection)
            => IO.liftAsync(env => SystemTable.Find(connection, catalogs, names)
                    .Select(static row => new { row.Name, row.Uuid }).ToArrayAsync(env.Token))
                .Map(rows => (
                    Target: Optional(rows.SingleOrDefault(row => string.Equals(row.Name, Name, StringComparison.Ordinal))?.Uuid),
                    Stage: Optional(rows.SingleOrDefault(row => string.Equals(row.Name, StageName, StringComparison.Ordinal))?.Uuid)));

        IO<Unit> Execute(string sql, string queryId)
            => database.RowsWith(Some(queryId)).Using(connection => IO.liftAsync(env => connection.ExecuteAsync(sql, env.Token))).Map(static _ => unit);

        IO<Fin<(Option<Guid> Target, Option<Guid> Stage)>> Observe()
            => database.Rows.Using(Inspect).Try().runFin.As();

        Error Failed(Error cause, WriteDisposition disposition, string phase, string queryId, Option<(Option<Guid> Target, Option<Guid> Stage)> observed = default)
            => new StorageFailure(disposition, (Target, Stage, Original, Staged, Phase: phase, QueryId: queryId, Observed: observed),
                ClickHouseInterpreter.Faulted((Target, Phase: phase), cause));

        IO<Unit> Clean(
            (Option<Guid> Target, Option<Guid> Stage) observed, WriteDisposition disposition, Guid expectedStage)
            => observed.Stage == Some(expectedStage)
                ? Execute(Drop, $"{Staged:N}-{nameof(Drop)}")
                    .MapFail(error => Failed(error, disposition, nameof(Drop), $"{Staged:N}-{nameof(Drop)}", observed))
                : unitIO;

        IO<Unit> Finish(Fin<Unit> exchanged)
            => Observe().Bind(observed => observed.Match(
                Succ: state => (state.Target == Some(Staged), state.Stage) switch {
                    (true, var stage) when stage == Some(Original) || stage.IsNone => Clean(state, WriteDisposition.Committed, Original),
                    _ => exchanged.Match(
                        Succ: _ => IO.fail<Unit>(Failed(Fault.Of(StorageReason.Unavailable, Target), WriteDisposition.Committed, nameof(Exchange), exchangeId, state)),
                        Fail: cause => Refused(cause) && state == (Some(Original), Some(Staged))
                            ? IO.fail<Unit>(Failed(cause, WriteDisposition.NotStarted, nameof(Exchange), exchangeId, state))
                                .Ensuring(Clean(state, WriteDisposition.NotStarted, Staged))
                            : IO.fail<Unit>(Failed(cause, WriteDisposition.Unknown, nameof(Exchange), exchangeId, state))),
                },
                Fail: error => IO.fail<Unit>(Failed(exchanged.Match(Succ: _ => error, Fail: cause => cause + error),
                    exchanged.IsSucc ? WriteDisposition.Committed : WriteDisposition.Unknown, nameof(Exchange), exchangeId))));

        IO<Unit> BeforeFailure(Error cause, string phase, string queryId, bool terminal)
            => Observe().Bind(observed => observed.Match(
                Succ: state => terminal && state == (Some(Original), Some(Staged))
                    ? IO.fail<Unit>(Failed(cause, WriteDisposition.NotStarted, phase, queryId, state))
                        .Ensuring(Clean(state, WriteDisposition.NotStarted, Staged))
                    : IO.fail<Unit>(Failed(cause, terminal ? WriteDisposition.NotStarted : WriteDisposition.Unknown, phase, queryId, state)),
                Fail: error => IO.fail<Unit>(Failed(cause + error, WriteDisposition.Unknown, phase, queryId))));

        IO<Unit> Replace(EnvIO caller) {
            IO<Fin<Unit>> Attempt(string sql, string id)
                => IO.liftVAsync(() => Execute(sql, id).RunAsync(caller)).Try().runFin.As();

            string createId = $"{Staged:N}-{nameof(Create)}";
            string copyId = $"{Staged:N}-{nameof(Copy)}";
            return Attempt(Create, createId).Bind(created => created.Match(
                Succ: _ => caller.Token.IsCancellationRequested
                    ? BeforeFailure(Errors.Cancelled, nameof(Copy), copyId, terminal: true)
                    : Attempt(Copy, copyId).Bind(copied => copied.Match(
                        Succ: _ => caller.Token.IsCancellationRequested
                            ? BeforeFailure(Errors.Cancelled, nameof(Exchange), exchangeId, terminal: true)
                            : Execute(Exchange, exchangeId).Try().runFin.As().Bind(Finish),
                        Fail: cause => BeforeFailure(cause, nameof(Copy), copyId, Refused(cause)))),
                Fail: cause => BeforeFailure(cause, nameof(Create), createId, Refused(cause))));
        }

        return from before in Inspect(db)
               from engine in IO.liftAsync(env => db.ExecuteAsync<string>(
                   "SELECT engine FROM system.databases WHERE name = @catalog", DataParameter.VarChar("catalog", Catalog), env.Token))
               from available in IO.lift(Fault.Unless((engine is "Atomic" or "Shared") && Original != Guid.Empty && before == (Some(Original), Option<Guid>.None),
                   StorageReason.SchemaBlocked, (Target, Stage, Engine: engine, Observed: before)))
               from replaced in IO.liftVAsync(env => Replace(env).Uninterrupted.RunAsync(env))
               select unit;
    }

    private static bool Refused(Error cause)
        => cause.Exception.Exists(static thrown => thrown is ClickHouseServerException {
            ErrorCode: (int)ClickHouseErrorCode.UnknownTable or (int)ClickHouseErrorCode.UnknownDatabase or (int)ClickHouseErrorCode.AccessDenied
                or (int)ClickHouseErrorCode.ReadOnly or (int)ClickHouseErrorCode.NotImplemented or (int)ClickHouseErrorCode.TableAlreadyExists,
        });

}

internal sealed record TableChange(SchemaStep Step, Option<TableReplacement> Replacement = default);

file sealed class DeclaredTable(string catalog, string name, Seq<ColumnShape> columns, TableLayout layout, Option<string> renamedFrom,
    Seq<(string From, string To)> renamedColumns, HashSet<string> dropped, HashSet<string> retyped, HashSet<string> generated) {

    // --- [STATEMENTS]

    private readonly string _listed = string.Join(", ", columns.Map(static column => $"{ClickHouseTypes.Quoted(column.Name)} {column.Definition}"));

    internal Seq<(string Database, string Name)> Names => name.Cons(renamedFrom.ToSeq()).Map(table => (catalog, table));

    internal Option<SystemTable> LiveTarget(HashMap<(string Database, string Name), SystemTable> tables, out Option<SchemaStep> conflict) {
        Option<SystemTable> named = tables.Find((catalog, name));
        Option<SystemTable> former = renamedFrom.Filter(previous => !string.Equals(previous, name, StringComparison.Ordinal))
            .Bind(previous => tables.Find((catalog, previous)));
        conflict = named.Bind(_ => former.Map<SchemaStep>(previous => new SchemaStep.Hazard(name, $"both {previous.Name} and {name} exist")));
        return conflict.IsSome ? None : named || former;
    }

    private (Seq<(string From, string To)> Renames, ILookup<string, string> Targets, ILookup<string, ColumnShape> Present) Matched(Seq<ColumnShape> live) {
        HashSet<string> existing = toHashSet(live.Map(static column => column.Name));
        Seq<(string From, string To)> renames = renamedColumns.Filter(pair => existing.Contains(pair.From) && !existing.Contains(pair.To)).Strict();
        ILookup<string, string> targets = renames.ToLookup(static pair => pair.From, static pair => pair.To, StringComparer.Ordinal);
        return (renames, targets, live.ToLookup(column => targets[column.Name].FirstOrDefault() ?? column.Name, StringComparer.Ordinal));
    }

    internal bool NeedsNormalization(Seq<ColumnShape> live) {
        ILookup<string, ColumnShape> present = Matched(live).Present;
        return columns.Exists(declared => present[declared.Name].Any(column => declared != column));
    }

    internal IO<(string Structure, string Clauses)> CanonicalClauses(DataConnection connection) {
        IO<string> Canonical(string clauses) {
            const string Marker = " ENGINE = ";
            return IO.liftAsync(env => connection.ExecuteAsync<string>(
                    "SELECT formatQuerySingleLine(@q)",
                    DataParameter.VarChar("q", $"CREATE TABLE t (c UInt8){Marker}{clauses}"),
                    env.Token))
                .Bind(static text => text.IndexOf(Marker, StringComparison.Ordinal) is var at and >= 0
                    ? IO.pure(text[(at + Marker.Length)..])
                    : IO.fail<string>(Fault.Of(StorageReason.Corrupt, (Engine: typeof(ClickHouseSchema), Formatted: text))));
        }

        return from structure in Canonical(layout.Structure)
               from clauses in layout.Ttl.Traverse(_ => Canonical(layout.Clauses)).As()
               select (Structure: structure, Clauses: clauses.IfNone(structure));
    }

    internal IO<string> CreateTemporary(DataConnection session)
        => from id in IO.lift(static () => Guid.CreateVersion7())
           let temporary = $"_{id:N}"
           let create = $"CREATE TEMPORARY TABLE {ClickHouseTypes.Quoted(temporary)} ({_listed})"
           from created in IO.liftAsync(env => session.ExecuteAsync(create, env.Token))
           select temporary;

    // --- [STEPS]

    internal Seq<TableChange> Steps(Option<SystemTable> liveTarget, Option<SchemaStep> conflict, Seq<ColumnShape> current, Option<Seq<ColumnShape>> normalized,
        Option<(string Structure, string Clauses)> target, Guid rebuildToken)
        => conflict.Match(
            Some: static hazard => Seq(new TableChange(hazard)),
            None: () => (from live in liveTarget
                         from clauses in target
                         select Altered(live, current, normalized.IfNone(columns), clauses, rebuildToken))
                .IfNone(() => [new TableChange(new SchemaStep.Create(name, $"CREATE TABLE {ClickHouseTypes.Qualified(catalog, name)} ({_listed}) ENGINE = {layout.Clauses}"))]));

    private Seq<TableChange> Altered(SystemTable live, Seq<ColumnShape> current, Seq<ColumnShape> wanted, (string Structure, string Clauses) target, Guid rebuildToken) {
        string table = ClickHouseTypes.Qualified(catalog, name);
        SchemaStep Alter(string change) => new SchemaStep.Alter(name, $"ALTER TABLE {table} {change}");

        (Seq<(string From, string To)> renames, ILookup<string, string> targets, ILookup<string, ColumnShape> present) = Matched(current);
        HashSet<string> declared = toHashSet(wanted.Map(static column => column.Name));
        Seq<(ColumnShape Declared, ColumnShape Live)> shared = wanted
            .Bind(column => toSeq(present[column.Name]).Map(held => (Declared: column, Live: held)))
            .Strict();
        (Seq<ColumnShape> removed, Seq<ColumnShape> unknown) = current
            .Filter(column => !declared.Contains(column.Name) && !targets.Contains(column.Name))
            .Partition(column => dropped.Contains(column.Name));

        Seq<SchemaStep> hazards = (unknown.Map(static column => column.Name)
                + columns.Filter(column => !declared.Contains(column.Name)).Map(static column => column.Name)
                + toSeq(targets.Where(static matches => matches.Skip(1).Any()).Select(static matches => matches.Key))
                + toSeq(present.Where(static matches => matches.Skip(1).Any()).Select(static matches => matches.Key))
                + shared.Filter(pair => !string.Equals(pair.Declared.Type, pair.Live.Type, StringComparison.Ordinal) && !retyped.Contains(pair.Declared.Name))
                    .Map(static pair => pair.Declared.Name))
            .Distinct()
            .Map<SchemaStep>(reason => new SchemaStep.Hazard(name, reason));
        Seq<SchemaStep> rename = string.Equals(live.Name, name, StringComparison.Ordinal)
            ? []
            : [new SchemaStep.Alter(name, $"RENAME TABLE {ClickHouseTypes.Qualified(catalog, live.Name)} TO {table}")];
        Seq<TableChange> updates = (live.Declares(target.Clauses, "SETTINGS"), live.Declares(target.Structure, "TTL", "SETTINGS")) switch {
            (false, false) => Seq(Rebuilt(table, live.Uuid, rebuildToken, shared)),
            (var same, _) => (renames.Map(pair => Alter($"RENAME COLUMN {ClickHouseTypes.Quoted(pair.From)} TO {ClickHouseTypes.Quoted(pair.To)}"))
                + columns.Filter(column => !present.Contains(column.Name)).Map(column => Alter($"ADD COLUMN {ClickHouseTypes.Quoted(column.Name)} {column.Definition}"))
                + shared.Filter(pair => retyped.Contains(pair.Declared.Name) || string.Equals(pair.Declared.Type, pair.Live.Type, StringComparison.Ordinal))
                    .Bind(pair => pair.Declared.Changes(catalog, name, pair.Live))
                + (same ? [] : Seq(Alter(layout.Ttl.Match(Some: static ttl => $"MODIFY TTL {ttl}", None: static () => "REMOVE TTL"))))
                + removed.Map(column => Alter($"DROP COLUMN {ClickHouseTypes.Quoted(column.Name)}"))).Map(static step => new TableChange(step)),
        };
        return (hazards + rename).Map(static step => new TableChange(step)) + updates;
    }

    private TableChange Rebuilt(string table, Guid original, Guid staged, Seq<(ColumnShape Declared, ColumnShape Live)> shared) {
        string stage = ClickHouseTypes.Qualified(catalog, $"_{staged:N}_rebuild");
        Seq<(string To, string From)> carried = shared.Filter(pair => !generated.Contains(pair.Declared.Name))
            .Map(static pair => (To: ClickHouseTypes.Quoted(pair.Declared.Name), From: ClickHouseTypes.Quoted(pair.Live.Name)))
            .Strict();
        return carried.IsEmpty ? new TableChange(new SchemaStep.Hazard(name, "rebuilding would retain no writable column")) : Replacement();

        TableChange Replacement() {
            TableReplacement replacement = new(catalog, name, original, staged,
                $"CREATE TABLE {stage} UUID '{staged:D}' ({_listed}) ENGINE = {layout.Clauses}",
                $"INSERT INTO {stage} ({string.Join(", ", carried.Map(static pair => pair.To))}) "
                + $"SELECT {string.Join(", ", carried.Map(static pair => pair.From))} FROM {table}");
            return new TableChange(replacement.Step, replacement);
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class ServerColumns(FluentMappingBuilder mapping) : EntityReader<Unit> {
    public override Unit Read<T>(Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements)
        => specs.Choose(static spec => spec switch {
            SchemaSpec<T>.Computed computed => Some(computed.Column),
            SchemaSpec<T>.Stored stored => Some(stored.Column),
            SchemaSpec<T>.Index or SchemaSpec<T>.Statistics or SchemaSpec<T>.Traffic or SchemaSpec<T>.Notices or SchemaSpec<T>.Partitioned
                or SchemaSpec<T>.TemporalUnique or SchemaSpec<T>.Bm25 or SchemaSpec<T>.Vector or SchemaSpec<T>.Check or SchemaSpec<T>.Default
                or SchemaSpec<T>.ForeignKey => None,
        }).Iter(column => mapping.Entity<T>().Property(column.Selector).HasSkipOnInsert(skipOnInsert: true).HasSkipOnUpdate(skipOnUpdate: true));
}

file sealed class TableReader(ClickHouseDatabase database, string catalog, ISqlBuilder types) : EntityReader<Either<Seq<SchemaStep>, DeclaredTable>> {
    public override Either<Seq<SchemaStep>, DeclaredTable> Read<T>(Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements) {
        EntityDescriptor entity = database.Mapping.GetEntityDescriptor(typeof(T));
        Option<TableLayout> layout = database.Layouts.Find(typeof(T));
        Seq<(SchemaSpec<T> Spec, Option<(ColumnRef<T> Column, string Kind, string Expression)> Clause)> stated = specs
            .Filter(static spec => spec is not SchemaSpec<T>.Traffic { Workload: Workload.AppendOnly })
            .Map(static spec => (Spec: spec, Clause: spec switch {
                SchemaSpec<T>.Default { Column: var column, Expression: var expression } => Some((Column: column, Kind: "DEFAULT", Expression: expression)),
                SchemaSpec<T>.Computed { Column: var column, Expression: var expression } => Some((Column: column, Kind: "ALIAS", Expression: expression)),
                SchemaSpec<T>.Stored { Column: var column, Expression: var expression } => Some((Column: column, Kind: "MATERIALIZED", Expression: expression)),
                SchemaSpec<T>.Traffic or SchemaSpec<T>.Index or SchemaSpec<T>.Statistics or SchemaSpec<T>.Notices or SchemaSpec<T>.Partitioned
                    or SchemaSpec<T>.TemporalUnique or SchemaSpec<T>.Bm25 or SchemaSpec<T>.Vector or SchemaSpec<T>.Check or SchemaSpec<T>.ForeignKey => None,
            })).Strict();
        ILookup<string, (string Kind, string Expression)> clauses = stated
            .Choose(static row => row.Clause)
            .ToLookup(static item => item.Column.MemberName, static item => (item.Kind, item.Expression), StringComparer.Ordinal);
        HashMap<string, string> codecs = layout.Map(static held => held.Codecs).IfNone(HashMap<string, string>());
        Seq<(string Name, Fin<ColumnShape> Column)> columns = toSeq(entity.Columns).Map(column => {
            Option<(string Kind, string Expression)> clause = toSeq(clauses[column.MemberName]).Head;
            return (
                Name: column.ColumnName,
                Column: from validName in ClickHouseTypes.ValidateIdentifier(column.ColumnName)
                        from type in ClickHouseTypes.Named(types, column)
                        select new ColumnShape(validName, type, clause, codecs.Find(validName)));
        }).Strict();
        string targetCatalog = entity.DatabaseName ?? catalog;
        Seq<string> identifierIssues = Seq(
                ClickHouseTypes.ValidateIdentifier(targetCatalog).IsFail ? Some(targetCatalog) : None,
                ClickHouseTypes.ValidateIdentifier(entity.TableName).IsFail ? Some(entity.TableName) : None)
            .Somes();
        Seq<SchemaStep> hazards = (identifierIssues
                + stated.Filter(static row => row.Clause.IsNone).Map(static row => row.Spec.Name)
                + toSeq(clauses.Where(held => entity[held.Key] is null || held.Skip(1).Any()).Select(static held => held.Key))
                + columns.Filter(static column => column.Column.IsFail).Map(static column => column.Name))
            .Distinct()
            .Map<SchemaStep>(reason => new SchemaStep.Hazard(entity.TableName, reason));
        Option<string> Named(ColumnRef<T> column) => Optional(entity[column.MemberName]).Map(static held => held.ColumnName);

        (Option<string> renamedTable, Seq<(string From, string To)> renames, HashSet<string> dropped, HashSet<string> retyped) = retirements.Fold(
            (Table: Option<string>.None, Columns: Seq<(string From, string To)>(), Dropped: HashSet<string>(), Retyped: HashSet<string>()),
            (held, entry) => entry switch {
                Retirement<T>.RenamedTable { From: var former } => held with { Table = held.Table || Some(former) },
                Retirement<T>.RenamedColumn { From: var former, To: var column } => held with {
                    Columns = held.Columns + Named(column).Map(name => (From: former, To: name)).ToSeq(),
                },
                Retirement<T>.DroppedColumn { Column: var column } => held with { Dropped = held.Dropped.TryAdd(column) },
                Retirement<T>.RetypedColumn { Column: var column } => held with { Retyped = Named(column).Fold(held.Retyped, static (set, name) => set.TryAdd(name)) },
            });
        HashSet<string> generated = toHashSet(stated.Filter(static row => row.Spec is SchemaSpec<T>.Stored or SchemaSpec<T>.Computed)
            .Choose(static row => row.Clause)
            .Choose(clause => Named(clause.Column)));

        return layout.Match<Either<Seq<SchemaStep>, DeclaredTable>>(
            Some: held => hazards.IsEmpty
                ? new DeclaredTable(
                    targetCatalog,
                    entity.TableName,
                    columns.Choose(static column => column.Column.ToOption()).Strict(),
                    held,
                    renamedTable,
                    renames,
                    dropped,
                    retyped,
                    generated)
                : hazards,
            None: () => hazards.Add(new SchemaStep.Hazard(entity.TableName, typeof(T).Name)));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ClickHouseSchema {
    internal static MappingSchema Mapped(StoreSchema schema) {
        MappingSchema mapping = new(schema.Mapping, ClickHouseTypes.Schema);
        FluentMappingBuilder fluent = new(mapping);
        _ = schema.Entities(new ServerColumns(fluent)).Strict();
        _ = fluent.Build();
        return mapping;
    }

    internal static IO<Seq<SchemaStep>> Reconcile(ClickHouseDatabase database, SchemaMode mode, Option<Func<IO<Seq<SchemaStep>>, IO<Seq<SchemaStep>>>> withWritesPaused) {
        static IO<Unit> Execute(DataConnection connection, string statement) => IO.liftAsync(env => connection.ExecuteAsync(statement, env.Token)).Map(static _ => unit);

        IO<Unit> Apply(DataConnection connection, TableChange change)
            => change.Step switch {
                SchemaStep.Create create => Execute(connection, create.Sql),
                SchemaStep.Alter alter => Execute(connection, alter.Sql),
                SchemaStep.Rebuild rebuild => change.Replacement.Match(
                    Some: plan => plan.Apply(database, connection),
                    None: () => rebuild.Sql.IterM(sql => Execute(connection, sql))),
                SchemaStep.Hazard => IO.fail<Unit>(Fault.Of(StorageReason.SchemaBlocked, change.Step)),
            };

        IO<Seq<SchemaStep>> work = database.Rows.Using(connection =>
            from current in IO.liftAsync(env => connection.ExecuteAsync<string>("SELECT currentDatabase()", env.Token))
            from changes in Planned(database, connection, current, mode)
            from steps in IO.lift(StoreSchema.Gate(mode, changes.Map(static change => change.Step)))
            from applied in mode is SchemaMode.PlanOnly ? unitIO : ApplyChanges(connection, changes)
            select steps);

        return withWritesPaused.Fold(work, (run, paused) => IO.lift(() => paused(run)).Flatten());

        IO<Unit> ApplyChanges(DataConnection connection, Seq<TableChange> changes) {
            Seq<string> replacements = changes.Choose(static change => change.Replacement.Map(static plan => plan.Name)).Strict();
            return withWritesPaused.IsNone && !replacements.IsEmpty
                ? IO.fail<Unit>(Fault.Of(StorageReason.SchemaBlocked, (Tables: replacements, Operation: nameof(ClickHouseAddress.ReconcileWithWritesPaused))))
                : changes.FoldM(Seq<object>(), (applied, change) => Apply(connection, change).Map(_ => applied.Add(change.Step))
                    .MapFail(error => StorageFailure.After(applied, error))).Map(static _ => unit);
        }
    }

    private static IO<Seq<TableChange>> Planned(ClickHouseDatabase database, DataConnection connection, string current, SchemaMode mode) {
        ISqlBuilder types = connection.DataProvider.CreateSqlBuilder(connection.MappingSchema, connection.Options);
        Seq<Either<Seq<SchemaStep>, DeclaredTable>> entities = database.Schema.Entities(new TableReader(database, current, types)).Strict();
        Seq<DeclaredTable> declared = entities.Choose(static entity => entity.ToOption()).Strict();
        Seq<string> retired = database.Schema.RetiredTables;
        Seq<(string Database, string Name)> targets = (declared.Bind(static table => table.Names) + retired.Map(name => (Database: current, Name: name))).Strict();
        string[] databases = [.. targets.Map(static table => table.Database).Distinct(StringComparer.Ordinal)];
        string[] names = [.. targets.Map(static table => table.Name).Distinct(StringComparer.Ordinal)];
        Seq<TableChange> hazards = entities.Bind(static entity => entity.Swap().ToOption().IfNone(Seq<SchemaStep>())).Map(static step => new TableChange(step));
        return targets.IsEmpty ? IO.pure(hazards) : Compared();

        IO<Seq<TableChange>> Compared()
            => from tables in IO.liftAsync(env => SystemTable.Find(connection, databases, names).ToArrayAsync(env.Token))
               from liveColumns in IO.liftAsync(env => connection.GetTable<SystemColumn>()
                   .Where(column => Enumerable.Contains(databases, column.Database) && Enumerable.Contains(names, column.Table))
                   .ToArrayAsync(env.Token))
               let liveByKey = toHashMap(tables.Select(static table => (Key: (table.Database, table.Name), Value: table)))
               let columnsByTable = liveColumns.ToLookup(static column => (column.Database, column.Table), static column => column.Shape)
               let classified = declared.Map(table => {
                   Option<SystemTable> live = table.LiveTarget(liveByKey, out Option<SchemaStep> conflict);
                   Seq<ColumnShape> existing = live.Match(Some: held => toSeq(columnsByTable[(held.Database, held.Name)]), None: static () => Seq<ColumnShape>());
                   bool normalize = live.IsSome && table.NeedsNormalization(existing);
                   return (Table: table, Live: live, Conflict: conflict, Existing: existing, Normalize: normalize);
               }).Strict()
               from canonical in classified
                   .Filter(static item => item.Live.IsSome)
                   .MapM(item => item.Table.CanonicalClauses(connection).Map(target => (item.Table, Target: target)))
               let canonicalByTable = toHashMap(canonical)
               let unresolved = classified.Filter(static item => item.Normalize).Map(static item => item.Table).Strict()
               from normalized in !unresolved.IsEmpty && database.Writable && mode is not SchemaMode.PlanOnly
                   ? Normalized(database.Reconciliation, unresolved)
                   : IO.pure(HashMap<DeclaredTable, Seq<ColumnShape>>())
               from tableSteps in classified.MapM(item => IO.lift(static () => Guid.CreateVersion7()).Map(token =>
                   item.Table.Steps(item.Live, item.Conflict, item.Existing, normalized.Find(item.Table), canonicalByTable.Find(item.Table), token)))
               select hazards + tableSteps.Flatten()
                   + retired.Filter(name => liveByKey.ContainsKey((current, name)))
                       .Map(name => new TableChange(new SchemaStep.Alter(name, $"DROP TABLE {ClickHouseTypes.Qualified(current, name)}")));

        static IO<HashMap<DeclaredTable, Seq<ColumnShape>>> Normalized(IO<DataConnection> reconciliation, Seq<DeclaredTable> tables)
            => reconciliation.Using(session =>
                from pairs in tables.MapM(table => use(table.CreateTemporary(session),
                        name => IO.liftAsync(env => session.ExecuteAsync($"DROP TEMPORARY TABLE IF EXISTS {ClickHouseTypes.Quoted(name)}", env.Token)).Map(static _ => unit))
                    .Map(temp => (Table: table, Temp: temp)))
                let tempNames = pairs.Map(static pair => pair.Temp).ToArray()
                from columns in IO.liftAsync(env => session.GetTable<SystemColumn>()
                    .Where(column => column.Database == "" && Enumerable.Contains(tempNames, column.Table))
                    .ToArrayAsync(env.Token))
                let byTemp = columns.ToLookup(static column => column.Table, static column => column.Shape, StringComparer.Ordinal)
                select toHashMap(pairs.Map(pair => (pair.Table, toSeq(byTemp[pair.Temp])))));
    }
}
