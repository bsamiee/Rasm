using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.DataProvider.SQLite;
using LinqToDB.Mapping;
using Microsoft.Data.Sqlite;
using NodaTime;
using Rasm.Sqlite.Connections;
using Rasm.Sqlite.Search;
using Rasm.Storage.Records;
using Rasm.Traversals;
using SQLitePCL;

namespace Rasm.Sqlite.Schema;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed record EventRow(long Sequence, StreamKey Stream, long Version, string Type, ReadOnlyMemory<byte> Data, Instant At);

internal sealed record EventTagRow(string Kind, string Value, long Sequence);

internal sealed record SqliteSchema(MappingSchema Mapping, FrozenDictionary<Type, SqliteTable> Tables, HashSet<string> Retired, Option<string> Vec0) {
    private enum Phase {
        Detach,
        Rename,
        Loosen,
        Alter,
        Rebuild,
        Retire,
        Drop,
        Create,
        Refill,
    }

    // --- [DECLARATION]

    internal static Fin<SqliteSchema> Of(StoreSchema declared, SqlDialect dialect, Option<string> vec0) {
        string events = $"{dialect.TablePrefix}events";
        string tags = $"{dialect.TablePrefix}event_tags";
        StoreSchema schema = declared
            .Entity(
                map => map.HasTableName(events).HasPrimaryKey(static row => row.Sequence).HasIdentity(static row => row.Sequence),
                [
                    new SchemaSpec<EventRow>.Index(
                        $"{events}_stream",
                        IndexKind.Unique,
                        [ColumnRef.Of(static (EventRow row) => row.Stream), ColumnRef.Of(static (EventRow row) => row.Version)]),
                    new SchemaSpec<EventRow>.Index(
                        $"{events}_type",
                        IndexKind.BTree,
                        [ColumnRef.Of(static (EventRow row) => row.Type), ColumnRef.Of(static (EventRow row) => row.Sequence)]),
                ])
            .Entity(
                map => map
                    .HasTableName(tags)
                    .HasPrimaryKey(static row => row.Kind, 0)
                    .HasPrimaryKey(static row => row.Value, 1)
                    .HasPrimaryKey(static row => row.Sequence, 2),
                [
                    new SchemaSpec<EventTagRow>.Index($"{tags}_by_sequence", IndexKind.BTree, [ColumnRef.Of(static (EventTagRow row) => row.Sequence)]),
                    SchemaSpec.ForeignKey(
                        $"{tags}_sequence",
                        [(ColumnRef.Of(static (EventTagRow row) => row.Sequence), ColumnRef.Of(static (EventRow row) => row.Sequence))],
                        DeleteAction.Cascade),
                ]);

        MappingSchema mapping = new(schema.Mapping, SqliteStorage.Schema);
        return from tables in schema.Entities(new TableReader(mapping, dialect, vec0)).Traverse(identity).As()
               let repeated = toSeq(tables
                       .Bind(static table => table.Objects)
                       .CountBy(static held => held.Identity))
                   .Filter(static count => count.Value > 1)
                   .Map(static count => count.Key)
               from distinct in Fault.Unless(repeated.IsEmpty, StorageReason.Invalid, repeated)
               from unique in Fault.Unless(
                   tables.Map(static table => table.Descriptor.ObjectType).Distinct().Count == tables.Count,
                   StorageReason.Invalid,
                   tables.Map(static table => table.Descriptor.ObjectType))
               select new SqliteSchema(
                   mapping,
                   tables.ToFrozenDictionary(static table => table.Descriptor.ObjectType),
                   toHashSet(declared.RetiredTables),
                   vec0);
    }

    internal Fin<SqliteTable> Table(Type entity) => Tables.TryGetValue(entity, out SqliteTable? table) ? table : Fault.Of(StorageReason.Unsupported, (typeof(SqliteSchema), entity));

    // --- [PLAN]

    private (Seq<(Phase Phase, SchemaStep Step)> Steps, Seq<SqliteObject> Recorded) Plan(Seq<SqliteObject> recorded, HashMap<string, HashSet<string>> live) {
        Seq<SqliteTable> tables = toSeq(Tables.Values);
        HashSet<string> declared = toHashSet(tables.Map(static table => table.Descriptor.Name.Name));
        Seq<(string Former, string Next)> renames = tables.Choose(table => table.Former
            .Filter(former => live.ContainsKey(former) && !live.ContainsKey(table.Descriptor.Name.Name))
            .Map(former => (Former: former, Next: table.Descriptor.Name.Name)));
        HashMap<string, string> formerTables = toHashMap(renames.Map(static rename => (rename.Next, rename.Former)));
        Seq<SqliteObject> ledger = recorded.Map(row => renames.Fold(row, static (held, rename) => held.Reowned(rename.Former, rename.Next))).Strict();
        ILookup<string, SqliteObject> owned = ledger.ToLookup(static row => row.Owner, StringComparer.Ordinal);
        HashMap<string, HashSet<string>> columns = renames.Fold(
            live,
            static (held, rename) => held.Find(rename.Former).Map(names => held.Remove(rename.Former).Add(rename.Next, names)).IfNone(held));
        ILookup<string, (string Former, string Next)> renamedColumns = tables.SelectMany(table => {
            string name = table.Descriptor.Name.Name;
            return ColumnRenames(table, columns.Find(name)).Map(rename => (Table: name, Rename: rename));
        }).ToLookup(static row => row.Table, static row => row.Rename, StringComparer.Ordinal);
        HashMap<(string Table, string Next), string> formerColumns = toHashMap(renamedColumns
            .SelectMany(static table => table.Select(rename => ((table.Key, rename.Next), rename.Former))));
        string FormerTable(string next) => formerTables.Find(next).IfNone(next);
        string FormerColumn(string tableName, string next) => formerColumns.Find((tableName, next)).IfNone(next);
        (Seq<SqliteObject> retired, Seq<SqliteObject> kept) = ledger.Filter(row => !declared.Contains(row.Owner)).Partition(row => Retired.Contains(row.Owner));
        Seq<(Seq<(Phase Phase, SchemaStep Step)> Steps, Seq<SqliteObject> Recorded)> changes = tables
            .Map(table => Changed(table, toSeq(owned[table.Descriptor.Name.Name]), columns.Find(table.Descriptor.Name.Name), toSeq(renamedColumns[table.Descriptor.Name.Name]), FormerTable, FormerColumn))
            .Strict();
        return (
            toSeq((renames.Map(static rename => Altered(Phase.Rename, rename.Next, $"ALTER TABLE {rename.Former.Quoted()} RENAME TO {rename.Next.Quoted()}"))
                    + changes.Bind(static change => change.Steps)
                    + retired
                        .Filter(row => row.Kind is SqliteObjectKind.Lexical || (row.Kind is SqliteObjectKind.Vector && Vec0.IsSome))
                        .Map(static row => Altered(Phase.Drop, row.Name, row.Dropped))
                    + toSeq(Retired)
                        .Filter(name => columns.ContainsKey(name) && !declared.Contains(name))
                        .Map(static name => Altered(Phase.Retire, name, $"DROP TABLE {name.Quoted()}")))
                .OrderBy(static row => row.Phase)),
            changes.Bind(static change => change.Recorded) + kept + retired.Filter(row => row.Kind is SqliteObjectKind.Vector && Vec0.IsNone));
    }

    private static Seq<(string Former, string Next)> ColumnRenames(SqliteTable table, Option<HashSet<string>> live)
        => table.Columns.Choose(column => column.Former
            .Filter(former => live.Exists(names => names.Contains(former) && !names.Contains(column.Name)))
            .Map(former => (Former: former, Next: column.Name))).Strict();

    private (Seq<(Phase Phase, SchemaStep Step)> Steps, Seq<SqliteObject> Recorded) Changed(SqliteTable table, Seq<SqliteObject> ledger, Option<HashSet<string>> live,
        Seq<(string Former, string Next)> renames, Func<string, string> formerTable, Func<string, string, string> formerColumn) {
        string name = table.Descriptor.Name.Name;
        Option<HashSet<string>> columns = live.Map(names => renames.Fold(names, static (held, rename) => held.Remove(rename.Former).Add(rename.Next)));
        (Seq<SqliteObject> frozen, Seq<SqliteObject> recorded) = ledger
            .Map(row => renames.Fold(row, static (held, rename) => held.RekeyedColumn(rename.Former, rename.Next)))
            .Partition(row => row.Kind is SqliteObjectKind.Vector && Vec0.IsNone);
        HashSet<string> expected = toHashSet(recorded.Filter(static row => row.Kind is SqliteObjectKind.Column or SqliteObjectKind.RowId).Map(static row => row.Name));
        return (
            (ledger.IsEmpty, columns.Map(names => names == expected).ToNullable()) switch {
                (true, null) => (Phase.Create, (SchemaStep)new SchemaStep.Create(name, table.Created(name)))
                    .Cons(Edits([], table.Objects.Filter(static part => part.IsAttached)).Bind(static edit => Replaced(edit.Was, edit.Now))),
                (true, not null) => Seq(Halted(name, "live table has no recorded schema")),
                (false, null) => Seq(Halted(name, "recorded table is missing from the database")),
                (false, false) => Seq(Halted(name, "live columns differ from recorded columns")),
                (false, true) => renames.Map(rename => Altered(
                        Phase.Rename,
                        $"{name}.{rename.Next}",
                        $"ALTER TABLE {name.Quoted()} RENAME COLUMN {rename.Former.Quoted()} TO {rename.Next.Quoted()}"))
                    + Edited(table, recorded, columns.IfNone([]), row => table.PreRenameSql(row, formerTable, formerColumn), Vec0.IsSome),
            },
            table.Objects + frozen);
    }

    private static Seq<(Phase Phase, SchemaStep Step)> Edited(SqliteTable table, Seq<SqliteObject> recorded, HashSet<string> columns,
        Func<SqliteObject, string> preRenameSql, bool hasVec0) {
        Seq<(SqliteChange Change, SqliteObject Row, Option<SqliteObject> Was, Option<SqliteObject> Now)> edits = Edits(
                recorded.Filter(row => row.Kind is not SqliteObjectKind.NotNull || table.Column(row.Name).IsSome),
                table.Objects,
                preRenameSql)
            .Map(edit => (table.Change(edit.Row, edit.Was), edit.Row, edit.Was, edit.Now))
            .Strict();
        Seq<(Phase Phase, SchemaStep Step)> rebuild = edits.Exists(static edit => edit.Change is SqliteChange.Rebuilt)
            ? Seq((Phase.Rebuild, (SchemaStep)new SchemaStep.Rebuild(table.Descriptor.Name.Name, table.Rebuilt(columns))))
            : [];
        Seq<(SqliteObject Row, Option<SqliteObject> Was, Option<SqliteObject> Now)> applied = rebuild.IsEmpty
            ? edits.Filter(static edit => edit.Change is SqliteChange.Altered).Map(static edit => (edit.Row, edit.Was, edit.Now))
            : Edits(recorded.Filter(static row => row.Kind is SqliteObjectKind.Lexical or SqliteObjectKind.Vector), table.Objects.Filter(static part => part.IsAttached));
        bool refill = applied.Exists(static edit => edit.Now.IsSome && edit.Row.Kind is SqliteObjectKind.Lexical or SqliteObjectKind.Vector or SqliteObjectKind.Trigger);
        return edits.Filter(static edit => edit.Change is SqliteChange.Refused).Map(static edit => Halted(edit.Row.Path, (edit.Was.IsSome, edit.Now.IsSome) switch {
            (true, true) => "column changed without a RetypedColumn retirement",
            (true, false) => "column left the declaration without a DroppedColumn retirement",
            (false, _) => "NOT NULL column has no DEFAULT for existing rows",
        }))
            + applied.Bind(static edit => Replaced(edit.Was, edit.Now))
            + rebuild
            + (refill ? table.Refills(hasVec0).Map(static statement => Altered(Phase.Refill, statement.Name, statement.Sql)) : []);
    }

    private static Seq<(SqliteObject Row, Option<SqliteObject> Was, Option<SqliteObject> Now)> Edits(Seq<SqliteObject> recorded, Seq<SqliteObject> declared,
        Func<SqliteObject, string>? preRenameSql = null) {
        HashMap<(SqliteObjectKind Space, string Owner, string Name), SqliteObject> prior = toHashMap(recorded.Map(static row => (row.Identity, row)));
        HashSet<(SqliteObjectKind Space, string Owner, string Name)> present = toHashSet(declared.Map(static row => row.Identity));
        return recorded.Filter(row => !present.Contains(row.Identity)).Map(static row => (Row: row, Was: Some(row), Now: Option<SqliteObject>.None))
            + declared.Map(row => (Row: row, Was: prior.Find(row.Identity), Now: Some(row)))
                .Filter(edit => edit.Was.Match(
                    Some: was => was != edit.Row && (preRenameSql is null || !string.Equals(was.Sql, preRenameSql(edit.Row), StringComparison.Ordinal)),
                    None: static () => true));
    }

    private static Seq<(Phase Phase, SchemaStep Step)> Replaced(Option<SqliteObject> was, Option<SqliteObject> now)
        => was.Map(static row => Altered(Departure(row.Kind), row.Path, row.Dropped)).ToSeq()
            + now.Map(row => row.IsAttached && was.IsNone
                ? (Phase.Create, new SchemaStep.Create(row.Path, row.Added))
                : Altered(row.IsAttached ? Phase.Create : Phase.Alter, row.Path, row.Added)).ToSeq();

    private static Phase Departure(SqliteObjectKind kind)
        => kind switch {
            SqliteObjectKind.Index or SqliteObjectKind.Trigger => Phase.Detach,
            SqliteObjectKind.Check => Phase.Loosen,
            SqliteObjectKind.Column or SqliteObjectKind.NotNull or SqliteObjectKind.RowId => Phase.Alter,
            SqliteObjectKind.Table => Phase.Retire,
            SqliteObjectKind.Lexical or SqliteObjectKind.Vector => Phase.Drop,
        };

    private static (Phase Phase, SchemaStep Step) Altered(Phase phase, string name, string sql) => (phase, new SchemaStep.Alter(name, sql));

    private static (Phase Phase, SchemaStep Step) Halted(string name, string reason) => (Phase.Detach, new SchemaStep.Hazard(name, reason));

    // --- [APPLICATION]

    internal IO<Seq<SchemaStep>> Reconcile(DataConnection db, SchemaMode mode)
        => mode switch {
            SchemaMode.PlanOnly => Planned(db).Map(static plan => plan.Steps.Map(static row => row.Step).Strict()),
            SchemaMode.ApplySafe or SchemaMode.ApplyAllowRebuild => (
                from handle in IO.lift(() => SqliteDatabase.Handle((SqliteConnection)db.OpenDbConnection()))
                from saved in ForeignKeys(handle, -1)
                from disabled in use(ForeignKeys(handle, 0), _ => ForeignKeys(handle, saved).Map(static _ => unit))
                from steps in Applied(db, mode)
                select steps).Bracket(),
        };

    private static IO<int> ForeignKeys(sqlite3 handle, int enabled)
        => IO.lift(() => {
            int code = raw.sqlite3_db_config(handle, raw.SQLITE_DBCONFIG_ENABLE_FKEY, enabled, out int current);
            SqliteException.ThrowExceptionForRC(code, handle);
            return current;
        });

    private IO<(Seq<(Phase Phase, SchemaStep Step)> Steps, Seq<SqliteObject> Recorded, HashSet<(SqliteObjectKind Kind, string Name)> Attached)> Planned(DataConnection db)
        => from exists in IO.liftAsync(env => db.ExecuteAsync<long>(
               "SELECT EXISTS(SELECT 1 FROM main.sqlite_schema WHERE type = 'table' AND name = @ledger)",
               env.Token,
               new DataParameter("ledger", db.MappingSchema.GetEntityDescriptor(typeof(SqliteObject)).Name.Name)))
           from recorded in exists is 0 ? IO.pure<SqliteObject[]>([]) : IO.liftAsync(env => db.GetTable<SqliteObject>().ToArrayAsync(env.Token))
           from columns in IO.liftAsync(env => db.QueryToArrayAsync(
               static row => (Table: row.GetString(0), Name: row.GetString(1)),
               "SELECT l.name, x.name FROM pragma_table_list AS l, pragma_table_xinfo(l.name, l.schema) AS x WHERE l.schema = 'main' AND l.type = 'table'",
               env.Token))
           from attachments in IO.liftAsync(env => db.QueryToArrayAsync(
               static row => (Type: row.GetString(0), Table: row.GetString(1), Name: row.GetString(2)),
               """
               SELECT type, tbl_name, name FROM main.sqlite_schema WHERE type IN ('index', 'trigger') AND sql IS NOT NULL
               UNION ALL
               SELECT type, name, name FROM pragma_table_list WHERE schema = 'main' AND type = 'virtual'
               """,
               env.Token))
           let live = toHashSet(attachments)
           let present = toSeq(recorded).Filter(row => row.Kind switch {
               SqliteObjectKind.Index => live.Contains(("index", row.Owner, row.Name)),
               SqliteObjectKind.Trigger => live.Contains(("trigger", row.Owner, row.Name)),
               SqliteObjectKind.Lexical => live.Contains(("virtual", row.Name, row.Name)),
               SqliteObjectKind.Vector => Vec0.IsNone || live.Contains(("virtual", row.Name, row.Name)),
               SqliteObjectKind.Table or SqliteObjectKind.Column or SqliteObjectKind.NotNull or SqliteObjectKind.Check or SqliteObjectKind.RowId => true,
           })
           let plan = Plan(
               present,
               toHashMap(columns
                   .ToLookup(static column => column.Table, static column => column.Name, StringComparer.Ordinal)
                   .Select(static table => (table.Key, toHashSet(table)))))
           select (plan.Steps, plan.Recorded, toHashSet(
               from row in recorded
               where row.Kind is SqliteObjectKind.Index or SqliteObjectKind.Trigger
               select (row.Kind, row.Name)));

    private IO<Seq<SchemaStep>> Applied(DataConnection db, SchemaMode mode)
        => IO.liftAsync(env => db.BeginTransactionAsync(env.Token)).Using(transaction =>
                from plan in Planned(db)
                from steps in IO.lift(StoreSchema.Gate(mode, plan.Steps.Map(static row => row.Step).Strict()))
                from applied in steps.MapM(step => Execute(db, plan.Attached, step))
                from orphans in plan.Steps.Exists(static row => row.Phase is Phase.Rebuild or Phase.Retire)
                    ? IO.liftAsync(env => db.QueryToArrayAsync<string>("""SELECT "table" FROM pragma_foreign_key_check""", env.Token))
                    : IO.pure<string[]>([])
                from sound in IO.lift(Fault.Unless(orphans is [], StorageReason.SchemaBlocked, toSeq(orphans)))
                from recorded in when(!steps.IsEmpty, Record(db, plan.Recorded))
                from committed in IO.liftAsync(env => transaction.CommitAsync(env.Token).ToUnit())
                select applied);

    private static IO<SchemaStep> Execute(DataConnection db, HashSet<(SqliteObjectKind Kind, string Name)> attached, SchemaStep step)
        => from expanded in step is SchemaStep.Rebuild rebuild
               ? IO.liftAsync(env => db.QueryToArrayAsync(
                       static row => (Kind: row.GetString(0) is "index" ? SqliteObjectKind.Index : SqliteObjectKind.Trigger, Name: row.GetString(1), Sql: row.GetString(2)),
                       """
                       SELECT type, name, sql FROM main.sqlite_schema
                       WHERE tbl_name = @table COLLATE NOCASE AND type IN ('index', 'trigger') AND sql IS NOT NULL ORDER BY rowid
                       """,
                       env.Token,
                       new DataParameter("table", rebuild.ObjectName)))
                   .Map<SchemaStep>(held => rebuild with {
                       Sql = rebuild.Sql + toSeq(held).Filter(row => !attached.Contains((row.Kind, row.Name))).Map(static row => row.Sql),
                   })
               : IO.pure(step)
           from ran in (expanded switch {
               SchemaStep.Create { Sql: var sql } => Seq(sql),
               SchemaStep.Alter { Sql: var sql } => Seq(sql),
               SchemaStep.Rebuild { Sql: var statements } => statements,
               SchemaStep.Hazard => [],
           }).MapM(db.Executed)
           select expanded;

    private static IO<Unit> Record(DataConnection db, Seq<SqliteObject> ledger)
        => from created in IO.liftAsync(env => db.CreateTableAsync<SqliteObject>(tableOptions: TableOptions.CreateIfNotExists, token: env.Token))
           from cleared in IO.liftAsync(env => db.GetTable<SqliteObject>().DeleteAsync(env.Token))
           from written in IO.liftAsync(env => db.BulkCopyAsync(ledger, env.Token))
           select unit;

    // --- [MAINTENANCE]

    internal IO<Seq<MaintenanceStep>> Merged(DataConnection db, MaintenanceMode mode) {
        return toSeq(Tables.Values).Choose(static table => table.Lexical).MapM(Merge).Map(static rows => rows.Somes());

        IO<Option<MaintenanceStep>> Merge(SqliteLexical lexical)
            => from segments in IO.liftAsync(env => db.ExecuteAsync<long>($"SELECT count(DISTINCT segid) FROM {$"{lexical.Name}_idx".Quoted()}", env.Token))
               from merged in when(
                   segments > 1 && mode is MaintenanceMode.Apply,
                   IO.liftAsync(env => db.FTS5OptimizeAsync(lexical.Rows(db), env.Token).ToUnit()))
               select segments > 1 ? Some<MaintenanceStep>(new MaintenanceStep.Rebuilt(lexical.Name)) : None;
    }

    internal IO<Seq<MaintenanceStep>> Damaged(DataConnection db) {
        bool hasVec0 = Vec0.IsSome;
        return from rows in IO.liftAsync(env => db.QueryToArrayAsync(
               static row => (Subject: row.GetString(0), Reason: row.GetString(1)),
               string.Join(
                   " UNION ALL ",
                   """
                   SELECT 'database' AS "Subject", integrity_check AS "Reason" FROM pragma_integrity_check WHERE integrity_check <> 'ok'
                   UNION ALL
                   SELECT "table", 'row ' || coalesce(rowid, '') || ' refers to no row of ' || parent FROM pragma_foreign_key_check
                   """.Cons(hasVec0
                       ? toSeq(Tables.Values).Choose(static table => table.Vector.Map(vector => vector.MembershipFindings(table.Descriptor.Name.Name, table.RowId)))
                       : [])),
               env.Token))
               from lexical in toSeq(Tables.Values)
                   .Choose(static table => table.Lexical)
                   .MapM(Integrity)
               let refills = toSeq(Tables.Values).Bind(table => table.Refills(hasVec0))
               select (toSeq(rows) + lexical.Somes()).Map<MaintenanceStep>(damage => new MaintenanceStep.Finding(
                   damage.Subject,
                   damage.Reason,
                   Some(string.Join("; ", refills.Filter(refill => string.Equals(refill.Name, damage.Subject, StringComparison.Ordinal)).Map(static refill => refill.Sql)))
                       .Filter(static sql => sql is not "")));

        IO<Option<(string Subject, string Reason)>> Integrity(SqliteLexical index)
            => db.Executed($"INSERT INTO {index.Name.Quoted()}({index.Name.Quoted()}, rank) VALUES('integrity-check', 1)")
                .Map(static _ => Option<(string Subject, string Reason)>.None)
                | @catch(
                    static error => error.Exception.Exists(static thrown => thrown is SqliteException { SqliteErrorCode: raw.SQLITE_CORRUPT }),
                    error => IO.pure(Some((Subject: index.Name, Reason: error.Message))));
    }
}
