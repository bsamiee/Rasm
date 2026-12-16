using System.Globalization;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.DataProvider.SQLite;
using LinqToDB.Mapping;
using Microsoft.Data.Sqlite;
using Rasm.Data.Records;
using Rasm.Traversals;
using SQLitePCL;

namespace Rasm.Data.Sqlite;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum SqliteObjectKind {
    Table,
    Column,
    NotNull,
    Check,
    Index,
    Lexical,
    Vector,
    Trigger,
}

internal enum SqliteChange {
    Altered,
    Rebuilt,
    Refused,
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record SqliteObject(SqliteObjectKind Kind, string Owner, string Name, string Sql) {
    internal bool IsAttached => Kind is SqliteObjectKind.Index or SqliteObjectKind.Lexical or SqliteObjectKind.Vector or SqliteObjectKind.Trigger;

    internal (SqliteObjectKind Space, string Path) Identity
        => Kind switch {
            SqliteObjectKind.Column or SqliteObjectKind.NotNull or SqliteObjectKind.Check => (Kind, $"{Owner}.{Name}"),
            SqliteObjectKind.Table or SqliteObjectKind.Index or SqliteObjectKind.Lexical or SqliteObjectKind.Vector or SqliteObjectKind.Trigger => (SqliteObjectKind.Table, Name),
        };

    internal string Added
        => Kind switch {
            SqliteObjectKind.Table or SqliteObjectKind.Index or SqliteObjectKind.Lexical or SqliteObjectKind.Vector or SqliteObjectKind.Trigger => Sql,
            SqliteObjectKind.Column => $"ALTER TABLE {Owner.Quoted()} ADD COLUMN {Sql}",
            SqliteObjectKind.NotNull => $"ALTER TABLE {Owner.Quoted()} ALTER COLUMN {Name.Quoted()} SET NOT NULL",
            SqliteObjectKind.Check => $"ALTER TABLE {Owner.Quoted()} ADD {Sql}",
        };

    internal string Dropped
        => Kind switch {
            SqliteObjectKind.Table or SqliteObjectKind.Lexical or SqliteObjectKind.Vector => $"DROP TABLE {Name.Quoted()}",
            SqliteObjectKind.Index => $"DROP INDEX {Name.Quoted()}",
            SqliteObjectKind.Trigger => $"DROP TRIGGER {Name.Quoted()}",
            SqliteObjectKind.Column => $"ALTER TABLE {Owner.Quoted()} DROP COLUMN {Name.Quoted()}",
            SqliteObjectKind.NotNull => $"ALTER TABLE {Owner.Quoted()} ALTER COLUMN {Name.Quoted()} DROP NOT NULL",
            SqliteObjectKind.Check => $"ALTER TABLE {Owner.Quoted()} DROP CONSTRAINT {Name.Quoted()}",
        };

    internal SqliteObject TableRenamed(string former, string next)
        => this with {
            Owner = Renamed(Owner, former, next),
            Name = Kind is SqliteObjectKind.Table ? Renamed(Name, former, next) : Name,
            Sql = Sql
                .Replace($"REFERENCES {former.Quoted()}(", $"REFERENCES {next.Quoted()}(", StringComparison.Ordinal)
                .Replace($" ON {former.Quoted()}(", $" ON {next.Quoted()}(", StringComparison.Ordinal),
        };

    internal SqliteObject ColumnRenamed(string former, string next)
        => Kind switch {
            SqliteObjectKind.Lexical or SqliteObjectKind.Vector or SqliteObjectKind.Trigger => this,
            SqliteObjectKind.Table or SqliteObjectKind.Column or SqliteObjectKind.NotNull or SqliteObjectKind.Check or SqliteObjectKind.Index => this with {
                Name = Kind is SqliteObjectKind.Column or SqliteObjectKind.NotNull ? Renamed(Name, former, next) : Name,
                Sql = Sql.Replace(former.Quoted(), next.Quoted(), StringComparison.Ordinal),
            },
        };

    private static string Renamed(string name, string former, string next) => string.Equals(name, former, StringComparison.Ordinal) ? next : name;
}

internal sealed record SqliteColumn(string Name, string Definition, bool Required, Option<string> Source, Option<string> Former, bool Retyped, SqliteChange Arrival);

internal sealed record SqliteLexical(string Name, Seq<(ColumnDescriptor Column, double Weight)> Columns);

internal sealed record SqliteVector(string Name, ColumnDescriptor Column, int Dimensions, VectorMetric Metric, string Distance, VectorIndexKind Kind);

internal sealed record SqliteTable(EntityDescriptor Descriptor, string Name, string RowId, Seq<SqliteColumn> Columns, Seq<string> Constraints, Seq<SqliteObject> Parts, Option<SqliteLexical> Lexical,
    Option<SqliteVector> Vector, Option<string> Former, HashSet<string> Dropped) {
    internal const string Synthetic = "_rowid";

    internal Seq<SqliteObject> Objects { get; } = [
        new SqliteObject(SqliteObjectKind.Table, Name, Name, string.Join(", ", Constraints)),
        .. Columns.Map(column => new SqliteObject(SqliteObjectKind.Column, Name, column.Name, column.Definition)),
        .. Columns.Filter(static column => column.Required).Map(column => new SqliteObject(SqliteObjectKind.NotNull, Name, column.Name, "NOT NULL")),
        .. Parts,
    ];

    internal Seq<(string Name, string Sql)> Refills
        => Lexical.Map(static lexical => (lexical.Name, Sql: $"INSERT INTO {lexical.Name.Quoted()}({lexical.Name.Quoted()}) VALUES('rebuild')")).ToSeq()
            + Vector.ToSeq().Bind(vector => Seq(
                (vector.Name, Sql: $"DELETE FROM {vector.Name.Quoted()}"),
                (vector.Name, Sql: $"INSERT INTO {vector.Name.Quoted()}(rowid, embedding) SELECT {RowId.Quoted()}, {vector.Column.ColumnName.Quoted()} FROM {Name.Quoted()} "
                    + $"WHERE {vector.Column.ColumnName.Quoted()} IS NOT NULL")));

    internal Option<string> Unindexed
        => Vector.Map(vector => $"""
            SELECT {vector.Name.Quoted('\'')}, 'row ' || rowid || ' of ' || {Name.Quoted('\'')} || ' is not indexed' FROM (
                SELECT {RowId.Quoted()} AS rowid FROM {Name.Quoted()} WHERE {vector.Column.ColumnName.Quoted()} IS NOT NULL EXCEPT SELECT rowid FROM {vector.Name.Quoted()})
            """);

    internal Option<SqliteColumn> Column(string name) => Columns.Find(column => string.Equals(column.Name, name, StringComparison.Ordinal));

    internal SqliteChange Change(SqliteObject row, bool recorded)
        => row.Kind switch {
            SqliteObjectKind.Table => SqliteChange.Rebuilt,
            SqliteObjectKind.Column => Column(row.Name).Match(
                Some: column => (recorded, column.Retyped) switch {
                    (false, _) => column.Arrival,
                    (true, true) => SqliteChange.Rebuilt,
                    (true, false) => SqliteChange.Refused,
                },
                None: () => (row.Name is Synthetic, Dropped.Contains(row.Name)) switch {
                    (true, _) => SqliteChange.Rebuilt,
                    (false, true) => SqliteChange.Altered,
                    (false, false) => SqliteChange.Refused,
                }),
            SqliteObjectKind.NotNull or SqliteObjectKind.Check or SqliteObjectKind.Index or SqliteObjectKind.Lexical or SqliteObjectKind.Vector or SqliteObjectKind.Trigger => SqliteChange.Altered,
        };

    internal string Created(string name)
        => $"CREATE TABLE {name.Quoted()}({string.Join(", ", Columns.Map(static column => column.Required ? $"{column.Definition} NOT NULL" : column.Definition)
            + Parts.Filter(static part => part.Kind is SqliteObjectKind.Check).Map(static part => part.Sql)
            + Constraints)}) STRICT";

    internal Seq<string> Rebuilt(HashSet<string> held) {
        string staged = $"{Name}__new";
        Seq<(string Column, string Source)> copied = Columns.Filter(column => held.Contains(column.Name)).Choose(static column => column.Source.Map(source => (Column: column.Name.Quoted(), Source: source)));
        return [
            Created(staged),
            .. copied.IsEmpty
                ? Seq<string>()
                : Seq($"INSERT INTO {staged.Quoted()}({string.Join(", ", copied.Map(static copy => copy.Column))}) SELECT {string.Join(", ", copied.Map(static copy => copy.Source))} FROM {Name.Quoted()}"),
            $"DROP TABLE {Name.Quoted()}",
            $"ALTER TABLE {staged.Quoted()} RENAME TO {Name.Quoted()}",
        ];
    }
}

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

    private sealed record LiveColumn(string Table, string Name);

    private sealed record Damage(string Subject, string Reason);

    // --- [DECLARATION]

    internal static Fin<SqliteSchema> Of(StoreSchema declared, Option<string> vec0) {
        MappingSchema mapping = new(declared.Mapping, SqliteStorage.Schema);
        return from tables in declared.Entities(new TableReader(mapping, vec0)).Traverse(identity).As()
               let repeated = toSeq(tables
                       .Bind(static table => table.Objects)
                       .CountBy(static held => held.Identity))
                   .Filter(static count => count.Value > 1)
                   .Map(static count => count.Key)
               from distinct in Fault.Unless(repeated.IsEmpty, DataReason.Invalid, repeated)
               select new SqliteSchema(
                   mapping,
                   tables.ToFrozenDictionary(static table => table.Descriptor.ObjectType),
                   toHashSet(declared.RetiredTables),
                   vec0.Filter(_ => tables.Exists(static table => table.Vector.IsSome)));
    }

    internal Fin<SqliteTable> Table(Type entity) => Tables.TryGetValue(entity, out SqliteTable? table) ? table : Fault.Of(DataReason.Unsupported, (typeof(SqliteSchema), entity));

    // --- [PLAN]

    private (Seq<(Phase Phase, SchemaStep Step)> Steps, Seq<SqliteObject> Recorded) Plan(Seq<SqliteObject> recorded, HashMap<string, HashSet<string>> live) {
        Seq<SqliteTable> tables = toSeq(Tables.Values);
        HashSet<string> declared = toHashSet(tables.Map(static table => table.Name));
        Seq<(string Former, string Next)> renames = tables.Choose(table => table.Former
            .Filter(former => live.ContainsKey(former) && !live.ContainsKey(table.Name))
            .Map(former => (Former: former, Next: table.Name)));
        Seq<SqliteObject> ledger = recorded.Map(row => renames.Fold(row, static (held, rename) => held.TableRenamed(rename.Former, rename.Next))).Strict();
        ILookup<string, SqliteObject> owned = ledger.ToLookup(static row => row.Owner, StringComparer.Ordinal);
        HashMap<string, HashSet<string>> columns = renames.Fold(live, static (held, rename) => held.Find(rename.Former).Map(names => held.Remove(rename.Former).Add(rename.Next, names)).IfNone(held));
        (Seq<SqliteObject> retired, Seq<SqliteObject> kept) = ledger.Filter(row => !declared.Contains(row.Owner)).Partition(row => Retired.Contains(row.Owner));
        Seq<(Seq<(Phase Phase, SchemaStep Step)> Steps, Seq<SqliteObject> Recorded)> changes = tables
            .Map(table => Changed(table, toSeq(owned[table.Name]), columns.Find(table.Name)))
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

    private (Seq<(Phase Phase, SchemaStep Step)> Steps, Seq<SqliteObject> Recorded) Changed(SqliteTable table, Seq<SqliteObject> ledger, Option<HashSet<string>> live) {
        Seq<(string Former, string Next)> renames = table.Columns.Choose(column => column.Former
            .Filter(former => live.Exists(names => names.Contains(former) && !names.Contains(column.Name)))
            .Map(former => (Former: former, Next: column.Name)));
        Option<HashSet<string>> columns = live.Map(names => renames.Fold(names, static (held, rename) => held.Remove(rename.Former).Add(rename.Next)));
        (Seq<SqliteObject> frozen, Seq<SqliteObject> recorded) = ledger
            .Map(row => renames.Fold(row, static (held, rename) => held.ColumnRenamed(rename.Former, rename.Next)))
            .Partition(row => row.Kind is SqliteObjectKind.Vector && Vec0.IsNone);
        return (
            (ledger.IsEmpty, columns.Map(names => names == toHashSet(recorded.Filter(static row => row.Kind is SqliteObjectKind.Column).Map(static row => row.Name))).ToNullable()) switch {
                (true, null) => (Phase.Create, (SchemaStep)new SchemaStep.Create(table.Name, table.Created(table.Name)))
                    .Cons(Edits([], table.Parts.Filter(static part => part.IsAttached)).Bind(static edit => Replaced(edit.Was, edit.Now))),
                (true, not null) => Seq(Halted(table.Name, "live table has no recorded schema")),
                (false, null) => Seq(Halted(table.Name, "recorded table is missing from the database")),
                (false, false) => Seq(Halted(table.Name, "live columns differ from recorded columns")),
                (false, true) => renames.Map(rename => Altered(
                        Phase.Rename,
                        $"{table.Name}.{rename.Next}",
                        $"ALTER TABLE {table.Name.Quoted()} RENAME COLUMN {rename.Former.Quoted()} TO {rename.Next.Quoted()}"))
                    + Edited(table, recorded, columns.IfNone([])),
            },
            table.Objects + frozen);
    }

    private static Seq<(Phase Phase, SchemaStep Step)> Edited(SqliteTable table, Seq<SqliteObject> recorded, HashSet<string> columns) {
        Seq<(SqliteChange Change, SqliteObject Row, Option<SqliteObject> Was, Option<SqliteObject> Now)> edits = Edits(
                recorded.Filter(row => row.Kind is not SqliteObjectKind.NotNull || table.Column(row.Name).IsSome),
                table.Objects)
            .Map(edit => (table.Change(edit.Row, edit.Was.IsSome), edit.Row, edit.Was, edit.Now))
            .Strict();
        Seq<(Phase Phase, SchemaStep Step)> rebuild = edits.Exists(static edit => edit.Change is SqliteChange.Rebuilt)
            ? Seq((Phase.Rebuild, (SchemaStep)new SchemaStep.Rebuild(table.Name, table.Rebuilt(columns))))
            : [];
        Seq<(SqliteObject Row, Option<SqliteObject> Was, Option<SqliteObject> Now)> applied = rebuild.IsEmpty
            ? edits.Filter(static edit => edit.Change is SqliteChange.Altered).Map(static edit => (edit.Row, edit.Was, edit.Now))
            : Edits(recorded.Filter(static row => row.Kind is SqliteObjectKind.Lexical or SqliteObjectKind.Vector), table.Parts.Filter(static part => part.IsAttached));
        return edits.Filter(static edit => edit.Change is SqliteChange.Refused).Map(static edit => Halted(edit.Row.Identity.Path, (edit.Was.IsSome, edit.Now.IsSome) switch {
            (true, true) => "column changed without a RetypedColumn retirement",
            (true, false) => "column left the declaration without a DroppedColumn retirement",
            (false, _) => "NOT NULL column has no DEFAULT for existing rows",
        }))
            + applied.Bind(static edit => Replaced(edit.Was, edit.Now))
            + rebuild
            + table.Refills
                .Filter(_ => applied.Exists(static edit => edit.Now.IsSome && edit.Row.Kind is SqliteObjectKind.Lexical or SqliteObjectKind.Vector or SqliteObjectKind.Trigger))
                .Map(static refill => Altered(Phase.Refill, refill.Name, refill.Sql));
    }

    private static Seq<(SqliteObject Row, Option<SqliteObject> Was, Option<SqliteObject> Now)> Edits(Seq<SqliteObject> recorded, Seq<SqliteObject> declared)
        => recorded.Filter(row => !declared.Exists(held => held.Identity == row.Identity)).Map(static row => (Row: row, Was: Some(row), Now: Option<SqliteObject>.None))
            + declared.Map(row => (Row: row, Was: recorded.Find(held => held.Identity == row.Identity), Now: Some(row))).Filter(static edit => edit.Was != edit.Now);

    private static Seq<(Phase Phase, SchemaStep Step)> Replaced(Option<SqliteObject> was, Option<SqliteObject> now)
        => was.Map(static row => Altered(Departure(row.Kind), row.Identity.Path, row.Dropped)).ToSeq()
            + now.Map(row => row.IsAttached && was.IsNone
                ? (Phase.Create, new SchemaStep.Create(row.Identity.Path, row.Added))
                : Altered(row.IsAttached ? Phase.Create : Phase.Alter, row.Identity.Path, row.Added)).ToSeq();

    private static Phase Departure(SqliteObjectKind kind)
        => kind switch {
            SqliteObjectKind.Index or SqliteObjectKind.Trigger => Phase.Detach,
            SqliteObjectKind.Check => Phase.Loosen,
            SqliteObjectKind.Column or SqliteObjectKind.NotNull => Phase.Alter,
            SqliteObjectKind.Table => Phase.Retire,
            SqliteObjectKind.Lexical or SqliteObjectKind.Vector => Phase.Drop,
        };

    private static (Phase Phase, SchemaStep Step) Altered(Phase phase, string name, string sql) => (phase, new SchemaStep.Alter(name, sql));

    private static (Phase Phase, SchemaStep Step) Halted(string name, string reason) => (Phase.Detach, new SchemaStep.Hazard(name, reason));

    // --- [APPLICATION]

    internal IO<Seq<SchemaStep>> Reconcile(DataConnection db, SchemaMode mode)
        => Planned(db).Bind(plan => (mode, plan.Steps.IsEmpty) switch {
            (SchemaMode.PlanOnly, _) or (SchemaMode.ApplySafe or SchemaMode.ApplyAllowRebuild, true) => IO.pure(plan.Steps.Map(static row => row.Step)),
            (SchemaMode.ApplySafe or SchemaMode.ApplyAllowRebuild, false) => Applied(db, mode),
        });

    private IO<(Seq<(Phase Phase, SchemaStep Step)> Steps, Seq<SqliteObject> Recorded)> Planned(DataConnection db)
        => from created in IO.liftAsync(env => db.CreateTableAsync<SqliteObject>(tableOptions: TableOptions.CreateIfNotExists, token: env.Token))
           from recorded in IO.liftAsync(env => db.GetTable<SqliteObject>().ToArrayAsync(env.Token))
           from columns in IO.liftAsync(env => db.QueryToArrayAsync<LiveColumn>(
               """SELECT l.name AS "Table", x.name AS "Name" FROM pragma_table_list AS l, pragma_table_xinfo(l.name) AS x WHERE l.schema = 'main' AND l.type = 'table'""",
               env.Token))
           select Plan(
               toSeq(recorded),
               toHashMap(columns.ToLookup(static column => column.Table, static column => column.Name, StringComparer.Ordinal).Select(static table => (table.Key, toHashSet(table)))));

    private IO<Seq<SchemaStep>> Applied(DataConnection db, SchemaMode mode)
        => db.Executed("PRAGMA foreign_keys = OFF;")
            .Bind(_ => (
                from transaction in useAsync(IO.liftAsync(env => db.BeginTransactionAsync(env.Token)))
                from plan in Planned(db)
                let steps = plan.Steps.Map(static row => row.Step)
                from allowed in IO.lift(Fault.Unless(
                    !steps.Exists(step => step is SchemaStep.Hazard || (step is SchemaStep.Rebuild && mode is SchemaMode.ApplySafe)),
                    DataReason.SchemaBlocked,
                    steps))
                from ran in steps
                    .Bind(static step => step switch {
                        SchemaStep.Create { Sql: var sql } => Seq(sql),
                        SchemaStep.Alter { Sql: var sql } => Seq(sql),
                        SchemaStep.Rebuild { Sql: var statements } => statements,
                        SchemaStep.Hazard => [],
                    })
                    .MapM(db.Executed)
                from orphans in plan.Steps.Exists(static row => row.Phase is Phase.Rebuild or Phase.Retire)
                    ? IO.liftAsync(env => db.QueryToArrayAsync<string>("""SELECT "table" FROM pragma_foreign_key_check""", env.Token))
                    : IO.pure<string[]>([])
                from sound in IO.lift(Fault.Unless(orphans is [], DataReason.SchemaBlocked, toSeq(orphans)))
                from cleared in IO.liftAsync(env => db.GetTable<SqliteObject>().DeleteAsync(env.Token))
                from written in IO.liftAsync(env => db.BulkCopyAsync(plan.Recorded, env.Token))
                from committed in IO.liftAsync(env => db.CommitTransactionAsync(env.Token).ToUnit())
                select steps).Bracket())
            .Ensuring(db.Executed("PRAGMA foreign_keys = ON;"));

    // --- [MAINTENANCE]

    internal IO<Seq<MaintenanceStep>> Merged(DataConnection db, MaintenanceMode mode)
        => toSeq(Tables.Values)
            .Choose(static table => table.Lexical)
            .MapM(lexical =>
                from segments in IO.liftAsync(env => db.ExecuteAsync<long>($"SELECT count(DISTINCT segid) FROM {$"{lexical.Name}_idx".Quoted()}", env.Token))
                from merged in when(
                    segments > 1 && mode is MaintenanceMode.Apply,
                    IO.liftAsync(env => db.FTS5OptimizeAsync(db.GetTable<IndexRow>().TableName(lexical.Name), env.Token).ToUnit()))
                select segments > 1 ? Some<MaintenanceStep>(new MaintenanceStep.Rebuilt(lexical.Name)) : None)
            .Map(static rows => rows.Somes());

    internal IO<Seq<MaintenanceStep>> Damaged(DataConnection db)
        => from rows in IO.liftAsync(env => db.QueryToArrayAsync<Damage>(
               string.Join(
                   " UNION ALL ",
                   """
                   SELECT 'database' AS "Subject", integrity_check AS "Reason" FROM pragma_integrity_check WHERE integrity_check <> 'ok'
                   UNION ALL
                   SELECT "table", 'row ' || coalesce(rowid, '') || ' refers to no row of ' || parent FROM pragma_foreign_key_check
                   """.Cons(toSeq(Tables.Values).Choose(static table => table.Unindexed))),
               env.Token))
           from lexical in toSeq(Tables.Values)
               .Choose(static table => table.Lexical)
               .MapM(index => db.Executed($"INSERT INTO {index.Name.Quoted()}({index.Name.Quoted()}, rank) VALUES('integrity-check', 1)").Map(static _ => Option<Damage>.None) | @catch(
                   static error => error.Exception.Exists(static thrown => thrown is SqliteException { SqliteErrorCode: raw.SQLITE_CORRUPT }),
                   error => IO.pure(Some(new Damage(index.Name, error.Message)))))
           let refills = toSeq(Tables.Values).Bind(static table => table.Refills)
           select (toSeq(rows) + lexical.Somes()).Map<MaintenanceStep>(damage => new MaintenanceStep.Finding(
               damage.Subject,
               damage.Reason,
               Some(string.Join("; ", refills.Filter(refill => string.Equals(refill.Name, damage.Subject, StringComparison.Ordinal)).Map(static refill => refill.Sql))).Filter(static sql => sql is not "")));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file sealed record Lowered<T>(Seq<SqliteObject> Parts, Seq<(ColumnDescriptor Column, SchemaSpec<T> Spec, string Text)> Clauses = default, Seq<string> Constraints = default,
    Option<SqliteLexical> Lexical = default, Option<SqliteVector> Vector = default) where T : class;

file sealed class TableReader(MappingSchema mapping, Option<string> vec0) : EntityReader<Fin<SqliteTable>> {
    private static readonly Seq<string> s_reserved = ["rowid", "_rowid_", "oid"];
    private static readonly HashMap<string, string> s_configs = HashMap(("simple", "unicode61 remove_diacritics 2"), ("english", "porter unicode61 remove_diacritics 2"));
    private static readonly Seq<string> s_tokenizers = ["unicode61", "ascii", "porter", "trigram"];
    private static readonly HashMap<VectorMetric, string> s_distances = HashMap((VectorMetric.Cosine, "cosine"), (VectorMetric.L2, "l2"));
    private static readonly HashMap<CompareOp, string> s_relations = HashMap((CompareOp.Eq, "="), (CompareOp.Lt, "<"), (CompareOp.Le, "<="), (CompareOp.Gt, ">"), (CompareOp.Ge, ">="));

    // --- [TABLES]

    public override Fin<SqliteTable> Read<T>(Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements) {
        EntityDescriptor table = mapping.GetEntityDescriptor(typeof(T));
        Seq<ColumnDescriptor> keys = toSeq(table.Columns.Where(static column => column.IsPrimaryKey).OrderBy(static column => column.PrimaryKeyOrder));
        bool searched = specs.Exists(static spec => spec is SchemaSpec<T>.Bm25 or SchemaSpec<T>.Vector);
        return from typed in toSeq(table.Columns).Traverse(column => SqliteStorage.Declared(column).Map(type => (Column: column, Type: type))).As()
               from unreserved in Fault.Unless(
                   typed.ForAll(static row => !s_reserved.Exists(reserved => string.Equals(reserved, row.Column.ColumnName, StringComparison.OrdinalIgnoreCase))),
                   DataReason.Invalid,
                   (typeof(T), s_reserved))
               from single in Fault.Unless(
                   specs.Filter(static spec => spec is SchemaSpec<T>.Bm25).Count <= 1 && specs.Filter(static spec => spec is SchemaSpec<T>.Vector).Count <= 1,
                   DataReason.Invalid,
                   (typeof(T), specs))
               let alias = typed.Find(row => keys.Count is 1 && row.Column.IsPrimaryKey && row.Type == StrictType.Integer).Map(static row => row.Column)
               let rowId = alias.Map(static column => column.ColumnName).IfNone(searched ? SqliteTable.Synthetic : "rowid")
               from renamed in retirements
                   .Choose(static retirement => retirement is Retirement<T>.RenamedColumn { From: var former, To: var next } ? Some((Former: former, next.MemberName)) : None)
                   .Traverse(row => Named(table, row.MemberName).Map(column => (Column: column, row.Former)))
                   .As()
               from retyped in retirements
                   .Choose(static retirement => retirement is Retirement<T>.RetypedColumn { Column: var member } ? Some(member.MemberName) : None)
                   .Traverse(member => Named(table, member))
                   .As()
               from lowered in specs.Traverse(spec => Parts(spec, table, rowId)).As()
               let clauses = lowered.Bind(static part => part.Clauses)
               select new SqliteTable(
                   table,
                   table.Name.Name,
                   rowId,
                   (alias.IsNone && searched
                       ? Seq(new SqliteColumn(
                           SqliteTable.Synthetic,
                           $"{SqliteTable.Synthetic.Quoted()} INTEGER PRIMARY KEY",
                           Required: false,
                           SqliteTable.Synthetic.Quoted(),
                           Former: None,
                           Retyped: false,
                           SqliteChange.Rebuilt))
                       : [])
                       + typed.Map(row => Column(
                           row.Column,
                           row.Type,
                           alias.Exists(held => held == row.Column),
                           clauses.Filter(clause => clause.Column == row.Column),
                           renamed.Find(rename => rename.Column == row.Column).Map(static rename => rename.Former),
                           retyped.Exists(column => column == row.Column))),
                   (alias.IsSome || keys.IsEmpty
                       ? []
                       : Seq($"{(searched ? "UNIQUE" : "PRIMARY KEY")} ({string.Join(", ", keys.Map(static key => key.ColumnName.Quoted()))})"))
                       + lowered.Bind(static part => part.Constraints),
                   lowered.Bind(static part => part.Parts),
                   lowered.Choose(static part => part.Lexical).Head,
                   lowered.Choose(static part => part.Vector).Head,
                   retirements.Choose(static retirement => retirement is Retirement<T>.RenamedTable { From: var former } ? Some(former) : None).Last,
                   toHashSet(retirements.Choose(static retirement => retirement is Retirement<T>.DroppedColumn { Column: var gone } ? Some(gone) : None)));
    }

    private static SqliteColumn Column<T>(ColumnDescriptor column, StrictType type, bool isRowId, Seq<(ColumnDescriptor Column, SchemaSpec<T> Spec, string Text)> clauses, Option<string> former, bool retyped)
        where T : class {
        string quoted = column.ColumnName.Quoted();
        bool required = !column.CanBeNull && !column.IsPrimaryKey;
        bool generated = clauses.Exists(static clause => clause.Spec is SchemaSpec<T>.Computed or SchemaSpec<T>.Stored);
        bool filled = clauses.Exists(static clause => clause.Spec is SchemaSpec<T>.Default);
        return new SqliteColumn(
            column.ColumnName,
            (isRowId, column.IsIdentity) switch {
                (true, true) => $"{quoted} {type.Key} PRIMARY KEY AUTOINCREMENT",
                (true, false) => $"{quoted} {type.Key} PRIMARY KEY",
                (false, _) => $"{quoted} {type.Key}{string.Concat(clauses.Map(static clause => clause.Text))}",
            },
            required,
            generated ? None : Some(retyped ? $"CAST({quoted} AS {type.Key})" : quoted),
            former,
            retyped,
            (required, generated, filled) switch {
                (true, false, false) => SqliteChange.Refused,
                (false, _, false) when !column.IsPrimaryKey && !clauses.Exists(static clause => clause.Spec is SchemaSpec<T>.Stored) => SqliteChange.Altered,
                (_, _, _) => SqliteChange.Rebuilt,
            });
    }

    // --- [SPECS]

    private Fin<Lowered<T>> Parts<T>(SchemaSpec<T> spec, EntityDescriptor table, string rowId) where T : class
        => spec switch {
            SchemaSpec<T>.Index { Name: var index, Kind: var kind, Columns: var members, Where: var where, Descending: var descending, Include: var included } => (
                    (kind, included.IsEmpty) switch {
                        (IndexKind.BTree, _) => Fin.Succ("CREATE INDEX"),
                        (IndexKind.Unique, true) => "CREATE UNIQUE INDEX",
                        (IndexKind.Unique, false) or (IndexKind.UniqueNullsNotDistinct or IndexKind.Gin or IndexKind.Gist or IndexKind.Brin or IndexKind.Hash, _)
                            => Fault.Of(DataReason.Unsupported, (table.ObjectType, spec)),
                    },
                    (members + included).Traverse(member => Named(table, member.MemberName).Map(column => descending.Exists(held => held == member) ? $"{column.ColumnName.Quoted()} DESC" : column.ColumnName.Quoted())).As(),
                    where.Traverse(filter => Condition(filter, table)).As())
                .Apply((create, columns, condition) => new Lowered<T>([new SqliteObject(
                    SqliteObjectKind.Index,
                    table.Name.Name,
                    index,
                    $"{create} {index.Quoted()} ON {table.Name.Name.Quoted()}"
                    + $"({string.Join(", ", columns)}){string.Concat(condition.Map(static text => $" WHERE {text}").ToSeq())}")]))
                .As(),
            SchemaSpec<T>.Traffic => new Lowered<T>([]),
            SchemaSpec<T>.TemporalUnique or SchemaSpec<T>.Statistics or SchemaSpec<T>.Notices or SchemaSpec<T>.Partitioned or SchemaSpec<T>.ForeignKey { Period.IsSome: true }
                => Fault.Of(DataReason.Unsupported, (table.ObjectType, spec)),
            SchemaSpec<T>.Bm25 { Name: var index, Columns: var weighted, Config: var config } => (
                    weighted
                        .Traverse(entry => Named(table, entry.Column.MemberName).Bind(column => SqliteStorage.Declared(column)
                            .Bind(type => Fault.Unless(type == StrictType.Text, DataReason.Invalid, (table.ObjectType, column.MemberName, type)))
                            .Map(_ => (Column: column, entry.Weight))))
                        .As(),
                    (s_configs.Find(config) || s_tokenizers.Find(tokenizer => config.StartsWith(tokenizer, StringComparison.Ordinal)).Map(_ => config))
                        .ToFin(Fault.Of(DataReason.Invalid, (table.ObjectType, config))))
                .Apply((columns, tokenizer) => Lexical<T>(table.Name.Name, rowId, index, columns, tokenizer))
                .As(),
            SchemaSpec<T>.Vector { Name: var index, Column: var member, Dimensions: var dimensions, Metric: var metric, Kind: var kind, Quantization: var quantization } => (
                    Named(table, member.MemberName).Bind(column => SqliteStorage.Declared(column)
                        .Bind(type => Fault.Unless(type == StrictType.Blob && dimensions > 0, DataReason.Invalid, (table.ObjectType, column.MemberName, type, dimensions)))
                        .Map(_ => column)),
                    s_distances.Find(metric).ToFin(Fault.Of(DataReason.Unsupported, (table.ObjectType, metric))),
                    Indexed(kind, quantization, dimensions))
                .Apply((column, distance, indexed) => vec0.IsSome
                    ? new Lowered<T>(
                        new SqliteObject(SqliteObjectKind.Vector, table.Name.Name, index, string.Create(
                                CultureInfo.InvariantCulture,
                                $"CREATE VIRTUAL TABLE {index.Quoted()} USING vec0(embedding float[{dimensions}] distance_metric={distance}{string.Concat(indexed.Map(static by => $" INDEXED BY {by}").ToSeq())})"))
                            .Cons(Triggers(
                                table.Name.Name,
                                index,
                                column.ColumnName.Quoted(),
                                $"INSERT INTO {index.Quoted()}(rowid, embedding) SELECT new.{rowId.Quoted()}, new.{column.ColumnName.Quoted()} WHERE new.{column.ColumnName.Quoted()} IS NOT NULL",
                                $"DELETE FROM {index.Quoted()} WHERE rowid = old.{rowId.Quoted()}")),
                        Vector: new SqliteVector(index, column, dimensions, metric, distance, kind))
                    : new Lowered<T>([]))
                .As(),
            SchemaSpec<T>.Check { Name: var check, Condition: var condition } => Condition(condition, table)
                .Map(text => new Lowered<T>([new SqliteObject(SqliteObjectKind.Check, table.Name.Name, check, $"CONSTRAINT {check.Quoted()} CHECK ({text})")])),
            SchemaSpec<T>.Default { Column: var member, Expression: var expression } => Clause(spec, table, member, $" DEFAULT ({expression})"),
            SchemaSpec<T>.Computed { Column: var member, Expression: var expression } => Clause(spec, table, member, $" GENERATED ALWAYS AS ({expression}) VIRTUAL"),
            SchemaSpec<T>.Stored { Column: var member, Expression: var expression } => Clause(spec, table, member, $" GENERATED ALWAYS AS ({expression}) STORED"),
            SchemaSpec<T>.ForeignKey { Name: var constraint, Target: var target, Columns: var pairs, OnDelete: var action } => pairs
                .Traverse(pair => (Named(table, pair.From.MemberName), Named(mapping.GetEntityDescriptor(target), pair.To))
                    .Apply(static (local, remote) => (Local: local.ColumnName.Quoted(), Remote: remote.ColumnName.Quoted()))
                    .As())
                .As()
                .Map(columns => new Lowered<T>([], Constraints: [
                    $"CONSTRAINT {constraint.Quoted()} FOREIGN KEY ({string.Join(", ", columns.Map(static column => column.Local))}) "
                    + $"REFERENCES {mapping.GetEntityDescriptor(target).Name.Name.Quoted()}({string.Join(", ", columns.Map(static column => column.Remote))}) "
                    + $"ON DELETE {action switch { DeleteAction.NoAction => "NO ACTION", DeleteAction.Restrict => "RESTRICT", DeleteAction.Cascade => "CASCADE", DeleteAction.SetNull => "SET NULL" }}",
                ])),
        };

    private static Fin<Lowered<T>> Clause<T>(SchemaSpec<T> spec, EntityDescriptor table, ColumnRef<T> member, string text) where T : class
        => Named(table, member.MemberName).Map(column => new Lowered<T>([], [(column, spec, text)]));

    private static Lowered<T> Lexical<T>(string table, string rowId, string index, Seq<(ColumnDescriptor Column, double Weight)> columns, string tokenizer) where T : class {
        string listed = string.Join(", ", columns.Map(static entry => entry.Column.ColumnName.Quoted()));
        return new(
            new SqliteObject(
                    SqliteObjectKind.Lexical,
                    table,
                    index,
                    $"CREATE VIRTUAL TABLE {index.Quoted()} USING fts5({listed}, content={table.Quoted('\'')}, content_rowid={rowId.Quoted('\'')}, tokenize={tokenizer.Quoted('\'')})")
                .Cons(Triggers(
                    table,
                    index,
                    listed,
                    $"INSERT INTO {index.Quoted()}(rowid, {listed}) VALUES (new.{rowId.Quoted()}, {string.Join(", ", columns.Map(static entry => $"new.{entry.Column.ColumnName.Quoted()}"))})",
                    $"INSERT INTO {index.Quoted()}({index.Quoted()}, rowid, {listed}) "
                    + $"VALUES ('delete', old.{rowId.Quoted()}, {string.Join(", ", columns.Map(static entry => $"old.{entry.Column.ColumnName.Quoted()}"))})")),
            Lexical: new SqliteLexical(index, columns));
    }

    private static Seq<SqliteObject> Triggers(string table, string index, string columns, string insert, string delete)
        => Seq((Suffix: "ai", Event: "INSERT", Body: insert), (Suffix: "ad", Event: "DELETE", Body: delete), (Suffix: "au", Event: $"UPDATE OF {columns}", Body: $"{delete}; {insert}"))
            .Map(row => new SqliteObject(
                SqliteObjectKind.Trigger,
                table,
                $"{index}_{row.Suffix}",
                $"CREATE TRIGGER {$"{index}_{row.Suffix}".Quoted()} AFTER {row.Event} ON {table.Quoted()} BEGIN {row.Body}; END"));

    private static Fin<Option<string>> Indexed(VectorIndexKind kind, VectorQuantization quantization, int dimensions)
        => (kind, quantization) switch {
            (VectorIndexKind.Hnsw, VectorQuantization.Bit) => Some("diskann(neighbor_quantizer=binary)"),
            (VectorIndexKind.Hnsw, VectorQuantization.Int8 or VectorQuantization.Float32 or VectorQuantization.HalfVec) => Some("diskann(neighbor_quantizer=int8)"),
            (VectorIndexKind.IvfFlat, VectorQuantization.Bit) when dimensions % 8 is 0 => Some("rescore(quantizer=bit)"),
            (VectorIndexKind.IvfFlat, VectorQuantization.Bit) => Fault.Of(DataReason.Invalid, (kind, quantization, dimensions)),
            (VectorIndexKind.IvfFlat, VectorQuantization.Int8) => Some("rescore(quantizer=int8)"),
            (VectorIndexKind.IvfFlat, VectorQuantization.Float32 or VectorQuantization.HalfVec) => Option<string>.None,
        };

    private static Fin<ColumnDescriptor> Named(EntityDescriptor table, string member) => Optional(table[member]).ToFin(Fault.Of(DataReason.Invalid, (table.ObjectType, member)));

    // --- [CONDITIONS]

    private static Fin<string> Condition<T>(Filter<T> filter, EntityDescriptor table) where T : class
        => filter switch {
            Filter<T>.All { Terms: var terms } => Joined(terms, table, " AND ", "1"),
            Filter<T>.Any { Terms: var terms } => Joined(terms, table, " OR ", "0"),
            Filter<T>.Not { Term: var term } => Condition(term, table).Map(static text => $"NOT ({text})"),
            Filter<T>.Compare { Column: var member, Op: var op, Value: var value } => Named(table, member.MemberName)
                .Bind(column => SqliteStorage.Literal(value, column).Bind(literal => Compared(column.ColumnName.Quoted(), op, literal, value))),
            Filter<T>.In { Column: var member, Values: var values } => Named(table, member.MemberName)
                .Bind(column => values.Traverse(value => SqliteStorage.Literal(value, column)).As().Map(literals => literals.IsEmpty ? "0" : $"{column.ColumnName.Quoted()} IN ({string.Join(", ", literals)})")),
            Filter<T>.IsNull { Column: var member } => Named(table, member.MemberName).Map(static column => $"{column.ColumnName.Quoted()} IS NULL"),
        };

    private static Fin<string> Joined<T>(Seq<Filter<T>> terms, EntityDescriptor table, string separator, string empty) where T : class
        => terms.Traverse(term => Condition(term, table)).As().Map(texts => texts.IsEmpty ? empty : string.Join(separator, texts.Map(static text => $"({text})")));

    private static Fin<string> Compared(string column, CompareOp op, string literal, FilterValue value)
        => (op, value) switch {
            (CompareOp.Eq, _) or (CompareOp.Lt or CompareOp.Le or CompareOp.Gt or CompareOp.Ge, not FilterValue.Exact) => $"{column} {s_relations[op]} {literal}",
            (CompareOp.Contains, FilterValue.Text) => $"instr({column}, {literal}) > 0",
            (CompareOp.StartsWith, FilterValue.Text) => $"substr({column}, 1, length({literal})) = {literal}",
            (CompareOp.EndsWith, FilterValue.Text) => $"substr({column}, -length({literal})) = {literal}",
            (CompareOp.Lt or CompareOp.Le or CompareOp.Gt or CompareOp.Ge, FilterValue.Exact) or (CompareOp.Contains or CompareOp.StartsWith or CompareOp.EndsWith, _)
                => Fault.Of(DataReason.Invalid, (column, op, value)),
        };
}
