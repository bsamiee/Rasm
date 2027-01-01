using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.DataProvider.SQLite;
using LinqToDB.Mapping;
using Microsoft.Data.Sqlite;
using NodaTime;
using Rasm.Storage.Records;
using Rasm.Traversals;
using SQLitePCL;

namespace Rasm.Sqlite.Schema;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record EventRow(long Sequence, StreamKey Stream, long Version, string Type, ReadOnlyMemory<byte> Data, Instant At);
internal sealed record EventTagRow(string Kind, string Value, long Sequence);

internal sealed record SqliteSchema(MappingSchema Mapping, FrozenDictionary<Type, SqliteTable> Tables, HashSet<string> Retired, Option<string> Vec0) {
    private enum Phase {
        Detach,
        Rename,
        Alter,
        Rebuild,
        Retire,
        Drop,
        CreateTable,
        Attach,
        Refill,
    }

    private sealed record TableObservation(
        SqliteTable Table, string Name, Option<string> Former, Option<HashSet<string>> Columns, Seq<(string Former, string Next)> Renames);

    private static (Phase Phase, SchemaStep Step) Halted(string name, string reason) => (Phase.Detach, new SchemaStep.Hazard(name, reason));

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
        static Option<string> Existing(Option<string> prior, string next, Func<string, bool> exists)
            => prior.Filter(old => !string.Equals(old.IdentifierKey(), next.IdentifierKey(), StringComparison.Ordinal) && exists(old.IdentifierKey()));

        Seq<TableObservation> tables = toSeq(Tables.Values.OrderBy(static table => table.Descriptor.Name.Name, StringComparer.Ordinal)).Map(table => {
            string name = table.Descriptor.Name.Name;
            Option<string> former = Existing(table.Former, name, live.ContainsKey);
            Option<HashSet<string>> columns = live.Find(former.IfNone(name).IdentifierKey());
            Seq<(string Former, string Next)> renames = columns.ToSeq().Bind(names => table.Columns
                .Choose(column => Existing(column.Former, column.Name, names.Contains).Map(old => (Former: old, Next: column.Name)))).Strict();
            return new TableObservation(table, name, former, columns, renames);
        }).Strict();
        static Seq<(Phase Phase, SchemaStep Step)> Conflicts(Seq<(string Former, string Next)> moves, Func<string, bool> exists, Func<string, string> path)
            => moves.Filter(move => exists(move.Next.IdentifierKey())).Map(move => Halted(path(move.Next), $"both {move.Former} and {move.Next} exist"))
                + toSeq(moves.CountBy(static move => move.Former.IdentifierKey())).Filter(static count => count.Value > 1)
                    .Map(count => Halted(path(count.Key), "multiple rename targets"));

        Seq<(Phase Phase, SchemaStep Step)> conflicts = (Conflicts(
                tables.Choose(table => table.Former.Map(former => (former, table.Name))), live.ContainsKey, identity)
            + tables.Bind(table => table.Columns.ToSeq().Bind(names => Conflicts(table.Renames, names.Contains, next => $"{table.Name}.{next}")))).Strict();
        return conflicts.IsEmpty ? Compared(tables, recorded, live) : (conflicts, recorded);
    }

    private (Seq<(Phase Phase, SchemaStep Step)> Steps, Seq<SqliteObject> Recorded) Compared(
        Seq<TableObservation> tables, Seq<SqliteObject> recorded, HashMap<string, HashSet<string>> live) {
        HashMap<string, string> formerTables = toHashMap(tables.Choose(table => table.Former.Map(former => (table.Name.IdentifierKey(), former))));
        HashMap<(string Table, string Column), string> formerColumns = toHashMap(tables.Bind(table => table.Renames
            .Map(rename => ((table.Name.IdentifierKey(), rename.Next.IdentifierKey()), rename.Former))));
        string FormerTable(string name) => formerTables.Find(name.IdentifierKey()).IfNone(name);
        string FormerColumn(string table, string column) => formerColumns.Find((table.IdentifierKey(), column.IdentifierKey())).IfNone(column);

        ILookup<string, SqliteObject> owned = recorded.ToLookup(static row => row.Owner.IdentifierKey(), StringComparer.Ordinal);
        HashSet<string> declared = toHashSet(tables.Map(table => FormerTable(table.Name).IdentifierKey()));
        HashSet<string> retiredTables = toHashSet(Retired.Map(static name => name.IdentifierKey()));
        (Seq<SqliteObject> retired, Seq<SqliteObject> kept) = recorded.Filter(row => !declared.Contains(row.Owner.IdentifierKey()))
            .Partition(row => retiredTables.Contains(row.Owner.IdentifierKey()));
        Seq<(Seq<(Phase Phase, SchemaStep Step)> Steps, Seq<SqliteObject> Recorded)> changes = tables.Map(table =>
            Changed(table, toSeq(owned[FormerTable(table.Name).IdentifierKey()]), FormerTable, FormerColumn)).Strict();
        return (
            toSeq((tables.Choose(table => table.Former.Map(former =>
                        Altered(Phase.Rename, table.Name, $"ALTER TABLE {former.Quoted()} RENAME TO {table.Name.Quoted()}")))
                    + changes.Bind(static change => change.Steps)
                    + retired.Filter(row => row.Kind is SqliteObjectKind.View or SqliteObjectKind.Lexical || (row.Kind is SqliteObjectKind.Vector && Vec0.IsSome))
                        .Map(static row => Altered(Phase.Drop, row.Name, row.Dropped))
                    + toSeq(Retired).Filter(name => live.ContainsKey(name.IdentifierKey()) && !declared.Contains(name.IdentifierKey()))
                        .Map(static name => Altered(Phase.Retire, name, $"DROP TABLE {name.Quoted()}")))
                .OrderBy(static row => row.Phase)),
            changes.Bind(static change => change.Recorded) + kept + retired.Filter(row => row.Kind is SqliteObjectKind.Vector && Vec0.IsNone));
    }

    private (Seq<(Phase Phase, SchemaStep Step)> Steps, Seq<SqliteObject> Recorded) Changed(
        TableObservation observed, Seq<SqliteObject> ledger, Func<string, string> formerTable, Func<string, string, string> formerColumn) {
        (SqliteTable table, string name, Option<string> former, Option<HashSet<string>> live, Seq<(string Former, string Next)> renames) = observed;
        HashMap<string, string> targets = toHashMap(renames.Map(static rename => (rename.Former.IdentifierKey(), rename.Next)));
        (Seq<SqliteObject> frozen, Seq<SqliteObject> recorded) = (former.IsNone && renames.IsEmpty
                ? ledger
                : ledger.Map(row => row.Renamed(name, targets)))
            .Partition(row => row.Kind is SqliteObjectKind.Vector && Vec0.IsNone);
        return (
            (ledger.IsEmpty, live.Map(names => names == ColumnNames(ledger)).ToNullable()) switch {
                (true, null) => (Phase.CreateTable, (SchemaStep)new SchemaStep.Create(name, table.Created(name)))
                    .Cons(table.Objects.Filter(static part => part.IsAttached)
                        .Map(static row => (Phase.Attach, (SchemaStep)new SchemaStep.Create(row.Path, row.Added)))),
                (true, not null) => Seq(Halted(name, "live table has no recorded schema")),
                (false, null) => Seq(Halted(name, "recorded table is missing from the database")),
                (false, false) => Seq(Halted(name, "live columns differ from recorded columns")),
                (false, true) => renames.Map(rename => Altered(Phase.Rename, $"{name}.{rename.Next}",
                        $"ALTER TABLE {name.Quoted()} RENAME COLUMN {rename.Former.Quoted()} TO {rename.Next.Quoted()}"))
                    + Edited(table, recorded, row => table.PreRenameSql(row, formerTable, formerColumn), Vec0.IsSome),
            },
            table.Objects + frozen);
    }

    private static HashSet<string> ColumnNames(Seq<SqliteObject> rows)
        => toHashSet(rows.Filter(static row => row.Kind is SqliteObjectKind.Column or SqliteObjectKind.RowId).Map(static row => row.Name.IdentifierKey()));

    private static Seq<(Phase Phase, SchemaStep Step)> Edited(SqliteTable table, Seq<SqliteObject> recorded, Func<SqliteObject, string> preRenameSql, bool hasVec0) {
        Seq<(SqliteChange Change, SqliteObject Row, Option<SqliteObject> Was, Option<SqliteObject> Now)> edits = Edits(
                recorded.Filter(row => row.Kind is not SqliteObjectKind.NotNull || table.Column(row.Name).IsSome),
                table.Objects,
                preRenameSql)
            .Map(edit => (table.Change(edit.Row, edit.Was), edit.Row, edit.Was, edit.Now))
            .Strict();
        Seq<(Phase Phase, SchemaStep Step)> rebuild = edits.Exists(static edit => edit.Change is SqliteChange.Rebuilt)
            ? Seq((Phase.Rebuild, (SchemaStep)new SchemaStep.Rebuild(table.Descriptor.Name.Name, table.Rebuilt(ColumnNames(recorded)))))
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
            + recorded.Filter(row => !rebuild.IsEmpty && row.Kind is SqliteObjectKind.View).Map(static row => Altered(Phase.Detach, row.Path, row.Dropped))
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
                ? (Phase.Attach, new SchemaStep.Create(row.Path, row.Added))
                : Altered(row.IsAttached ? Phase.Attach : Phase.Alter, row.Path, row.Added)).ToSeq();

    private static Phase Departure(SqliteObjectKind kind)
        => kind switch {
            SqliteObjectKind.View or SqliteObjectKind.Index or SqliteObjectKind.Trigger => Phase.Detach,
            SqliteObjectKind.Column or SqliteObjectKind.NotNull or SqliteObjectKind.RowId or SqliteObjectKind.Check or SqliteObjectKind.Catalog => Phase.Alter,
            SqliteObjectKind.Table => Phase.Retire,
            SqliteObjectKind.Lexical or SqliteObjectKind.Vector => Phase.Drop,
        };

    private static (Phase Phase, SchemaStep Step) Altered(Phase phase, string name, string sql) => (phase, new SchemaStep.Alter(name, sql));

    // --- [APPLICATION]

    internal IO<Seq<SchemaStep>> Inspect(DataConnection db)
        => Planned(db).Map(static plan => plan.Steps.Map(static row => row.Step).Strict());

    private IO<(Seq<(Phase Phase, SchemaStep Step)> Steps, Seq<SqliteObject> Recorded, HashSet<(SqliteObjectKind Kind, string Name)> Attached)> Planned(DataConnection db)
        => from exists in IO.liftAsync(env => db.ExecuteAsync<long>(
               "SELECT EXISTS(SELECT 1 FROM main.sqlite_schema WHERE type = 'table' AND name = @ledger)",
               env.Token,
               new DataParameter("ledger", db.MappingSchema.GetEntityDescriptor(typeof(SqliteObject)).Name.Name)))
           from recorded in exists is 0 ? IO.pure<SqliteObject[]>([]) : IO.liftAsync(env => db.GetTable<SqliteObject>().ToArrayAsync(env.Token))
           from columns in IO.liftAsync(env => db.QueryToArrayAsync(
               static row => (Table: row.GetString(0), Name: row.GetString(1), Type: row.GetString(2), Strict: row.GetBoolean(3), RowId: !row.GetBoolean(4)),
               "SELECT l.name, x.name, x.type, l.strict, l.wr FROM pragma_table_list AS l, pragma_table_xinfo(l.name, l.schema) AS x WHERE l.schema = 'main' AND l.type = 'table'",
               env.Token))
           from catalog in Catalog(db)
           let definitions = toHashMap(catalog.Map(static row => ((row.Type, row.Name.IdentifierKey()), row.Sql)))
           let previous = toSeq(recorded)
           let present = previous.Filter(row => row.Kind is not SqliteObjectKind.Catalog &&
               ((row.Kind is SqliteObjectKind.Vector && Vec0.IsNone) || row.CatalogKey.ForAll(definitions.ContainsKey)))
           let shape = toHashMap(columns.Select(static column => ((column.Table.IdentifierKey(), column.Name.IdentifierKey()), column)))
           let shapes = previous.Filter(static row => row.Kind is SqliteObjectKind.Column or SqliteObjectKind.RowId)
               .Filter(row => shape.Find((row.Owner.IdentifierKey(), row.Name.IdentifierKey())).Exists(column =>
                   !column.Strict || !column.RowId || !DeclaredType(row, column.Type)))
               .Map(static row => Halted(row.Path, "live storage type or table mode differs from the declaration"))
           let drift = previous.Filter(static row => row.Kind is SqliteObjectKind.Catalog)
               .Filter(row => row.CatalogKey.Bind(definitions.Find).Exists(sql => !string.Equals(row.Sql, sql, StringComparison.Ordinal)))
               .Map(static row => Halted(row.Name, "live definition changed outside reconciliation"))
           let plan = Plan(present, toHashMap(columns.GroupBy(static row => row.Table.IdentifierKey(), StringComparer.Ordinal)
               .Select(static table => (table.Key, toHashSet(table.Select(static column => column.Name.IdentifierKey()))))))
           select (shapes + drift + plan.Steps, plan.Recorded, toHashSet(
               from row in previous
               where row.Kind is SqliteObjectKind.Index or SqliteObjectKind.Trigger
               select (row.Kind, row.Name.IdentifierKey())));

    private static bool DeclaredType(SqliteObject row, string type) {
        string prefix = row.Name.Quoted() + " " + type;
        return string.Equals(row.Sql, prefix, StringComparison.OrdinalIgnoreCase) || row.Sql.StartsWith(prefix + " ", StringComparison.OrdinalIgnoreCase);
    }

    private static IO<Seq<(string Type, string Name, string Sql)>> Catalog(DataConnection db)
        => IO.liftAsync(env => db.QueryToArrayAsync(static row => (Type: row.GetString(0), Name: row.GetString(1), Sql: row.GetString(2)),
               "SELECT type, name, sql FROM main.sqlite_schema WHERE sql IS NOT NULL", env.Token))
            .Map(toSeq);

    internal IO<Seq<SchemaStep>> Apply(DataConnection db, SchemaMode mode)
        => from plan in Planned(db)
           from steps in IO.lift(StoreSchema.Gate(mode, plan.Steps.Map(static row => row.Step).Strict()))
           from applied in steps.MapM(step => Execute(db, plan.Attached, step))
           from orphans in plan.Steps.Exists(static row => row.Phase is Phase.Rebuild or Phase.Retire)
               ? IO.liftAsync(env => db.QueryToArrayAsync<string>("""SELECT "table" FROM pragma_foreign_key_check""", env.Token))
               : IO.pure<string[]>([])
           from sound in IO.lift(Fault.Unless(orphans is [], StorageReason.SchemaBlocked, toSeq(orphans)))
           from recorded in when(!steps.IsEmpty, Record(db, plan.Recorded))
           select applied;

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
                       Sql = rebuild.Sql + toSeq(held).Filter(row => !attached.Contains((row.Kind, row.Name.IdentifierKey()))).Map(static row => row.Sql),
                   })
               : IO.pure(step)
           from ran in (expanded switch {
               SchemaStep.Create { Sql: var sql } => Seq(sql),
               SchemaStep.Alter { Sql: var sql } => Seq(sql),
               SchemaStep.Rebuild { Sql: var statements } => statements,
               SchemaStep.Hazard => [],
           }).IterM(db.Executed)
           select expanded;

    private static IO<Unit> Record(DataConnection db, Seq<SqliteObject> ledger)
        => from definitions in Catalog(db)
           let tracked = toHashSet(ledger.Choose(static row => row.CatalogKey))
           let catalog = definitions.Filter(row => tracked.Contains((row.Type, row.Name.IdentifierKey())))
               .Map(static row => new SqliteObject(SqliteObjectKind.Catalog, row.Type, row.Name, row.Sql))
           from created in IO.liftAsync(env => db.CreateTableAsync<SqliteObject>(tableOptions: TableOptions.CreateIfNotExists, token: env.Token))
           from cleared in IO.liftAsync(env => db.GetTable<SqliteObject>().DeleteAsync(env.Token))
           from written in IO.liftAsync(env => db.BulkCopyAsync(ledger + catalog, env.Token))
           select unit;

    // --- [MAINTENANCE]

    internal IO<Seq<MaintenanceStep>> Merged(DataConnection db, bool inspect) {
        return toSeq(Tables.Values).Choose(static table => table.Lexical).ChooseM(Merge);

        IO<Option<MaintenanceStep>> Merge(SqliteLexical lexical)
            => from segments in IO.liftAsync(env => db.ExecuteAsync<long>($"SELECT count(DISTINCT segid) FROM {$"{lexical.Name}_idx".Quoted()}", env.Token))
               from merged in when(
                   segments > 1 && !inspect,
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
                   .ChooseM(Integrity)
               let refills = Tables.Values.SelectMany(table => table.Refills(hasVec0)).ToLookup(static refill => refill.Name, static refill => refill.Sql, StringComparer.Ordinal)
               select (toSeq(rows) + lexical).Map<MaintenanceStep>(damage => new MaintenanceStep.Finding(damage.Subject, damage.Reason,
                   Optional(string.Join("; ", refills[damage.Subject])).Filter(static sql => sql.Length > 0)));

        IO<Option<(string Subject, string Reason)>> Integrity(SqliteLexical index)
            => db.Executed(index.Command("integrity-check", 1))
                .Map(static _ => Option<(string Subject, string Reason)>.None)
                | @catch(
                    static error => error.Exception.Exists(static thrown => thrown is SqliteException { SqliteErrorCode: raw.SQLITE_CORRUPT }),
                    error => IO.pure(Some((Subject: index.Name, Reason: error.Message))));
    }
}
