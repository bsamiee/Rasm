using System.Globalization;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.Mapping;
using NodaTime;
using Rasm.Data.Records;
using Rasm.Traversals;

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

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record SqliteObject(SqliteObjectKind Kind, string Owner, string Name, string Sql) {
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
            Owner = string.Equals(Owner, former, StringComparison.Ordinal) ? next : Owner,
            Name = Kind is SqliteObjectKind.Table && string.Equals(Name, former, StringComparison.Ordinal) ? next : Name,
            Sql = Sql
                .Replace($"REFERENCES {former.Quoted()}(", $"REFERENCES {next.Quoted()}(", StringComparison.Ordinal)
                .Replace($" ON {former.Quoted()}(", $" ON {next.Quoted()}(", StringComparison.Ordinal),
        };

    internal SqliteObject ColumnRenamed(string former, string next)
        => Kind switch {
            SqliteObjectKind.Lexical or SqliteObjectKind.Vector or SqliteObjectKind.Trigger => this,
            SqliteObjectKind.Table or SqliteObjectKind.Column or SqliteObjectKind.NotNull or SqliteObjectKind.Check or SqliteObjectKind.Index => this with {
                Name = Kind is SqliteObjectKind.Column or SqliteObjectKind.NotNull && string.Equals(Name, former, StringComparison.Ordinal) ? next : Name,
                Sql = Sql.Replace(former.Quoted(), next.Quoted(), StringComparison.Ordinal),
            },
        };
}

internal sealed record SqliteLexical(string Name, Seq<(ColumnDescriptor Column, double Weight)> Columns);

internal sealed record SqliteVector(string Name, ColumnDescriptor Column, int Dimensions, Func<double, double> Similarity, VectorIndexKind Kind);

internal sealed record SqliteTable(EntityDescriptor Descriptor, string Name, string RowId, Seq<SqliteObject> Objects, Option<SqliteLexical> Lexical, Option<SqliteVector> Vector,
    Option<string> FormerName, Seq<(string Next, string Former)> FormerColumns, Set<string> Dropped, Set<string> Retyped, Seq<(string Column, string Source)> Copied,
    Set<string> Addable, Set<string> Unfilled) {
    internal Seq<(string Name, string Sql)> Refills
        => Lexical.Map(static lexical => (lexical.Name, Sql: $"INSERT INTO {lexical.Name.Quoted()}({lexical.Name.Quoted()}) VALUES('rebuild')")).ToSeq()
            + Vector.ToSeq().Bind(vector => Seq(
                (vector.Name, Sql: $"DELETE FROM {vector.Name.Quoted()}"),
                (vector.Name, Sql: $"INSERT INTO {vector.Name.Quoted()}(rowid, embedding) SELECT {RowId.Quoted()}, {vector.Column.ColumnName.Quoted()} FROM {Name.Quoted()} "
                    + $"WHERE {vector.Column.ColumnName.Quoted()} IS NOT NULL")));

    internal string Created(string name)
        => $"CREATE TABLE {name.Quoted()}({string.Join(", ", Objects
            .Filter(static held => held.Kind is SqliteObjectKind.Column)
            .Map(column => Objects.Exists(held => held.Kind is SqliteObjectKind.NotNull && string.Equals(held.Name, column.Name, StringComparison.Ordinal)) ? $"{column.Sql} NOT NULL" : column.Sql)
            + Objects.Filter(static held => held.Kind is SqliteObjectKind.Check).Map(static held => held.Sql)
            + Objects.Filter(static held => held.Kind is SqliteObjectKind.Table && held.Sql.Length > 0).Map(static held => held.Sql))}) STRICT";
}

internal sealed record SqliteLive(Seq<SqliteObject> Recorded, HashMap<string, Set<string>> Columns) {
    internal SqliteLive TableRenamed(string former, string next)
        => new(
            Recorded.Map(row => row.TableRenamed(former, next)),
            Columns.Find(former).Map(names => Columns.Remove(former).Add(next, names)).IfNone(Columns));
}

internal sealed record SqliteSchema(MappingSchema Mapping, FrozenDictionary<Type, SqliteTable> Tables, Seq<string> Retired, Option<string> Vec0) {
    private enum Phase {
        Rename,
        Drop,
        Alter,
        Rebuild,
        Create,
        Refill,
    }

    private sealed record LiveColumn(string Table, string Name);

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
                   tables
                       .Bind(static table => toSeq(table.Descriptor.Columns))
                       .Filter(static column => column.ValueConverter is null)
                       .Map(static column => column.MemberType)
                       .Distinct()
                       .Fold(mapping, SqliteStorage.Converted),
                   tables.ToFrozenDictionary(static table => table.Descriptor.ObjectType),
                   declared.RetiredTables,
                   vec0.Filter(_ => tables.Exists(static table => table.Vector.IsSome)));
    }

    internal Fin<SqliteTable> Table(Type entity) => Tables.TryGetValue(entity, out SqliteTable? table) ? table : Fault.Of(DataReason.Unsupported, (typeof(SqliteSchema), entity));

    // --- [PLAN]

    internal (Seq<SchemaStep> Steps, Seq<SqliteObject> Recorded) Plan(SqliteLive live) {
        Seq<(string Former, string Next)> renames = toSeq(Tables.Values).Choose(table => table.FormerName
            .Filter(former => live.Columns.ContainsKey(former) && !live.Columns.ContainsKey(table.Name))
            .Map(former => (Former: former, Next: table.Name)));
        SqliteLive renamed = renames.Fold(live, static (held, rename) => held.TableRenamed(rename.Former, rename.Next));
        Set<string> declared = toSet(toSeq(Tables.Values).Map(static table => table.Name));
        (Seq<SqliteObject> retired, Seq<SqliteObject> kept) = renamed.Recorded
            .Filter(row => !declared.Contains(row.Owner))
            .Partition(row => Retired.Exists(name => string.Equals(name, row.Owner, StringComparison.Ordinal)));
        Seq<(Seq<(Phase Phase, SchemaStep Step)> Steps, Seq<SqliteObject> Recorded)> tables = toSeq(Tables.Values).Map(table => Changed(table, renamed)).Strict();
        Seq<(Phase Phase, SchemaStep Step)> steps = [
            .. renames.Map(static rename => (Phase.Rename, (SchemaStep)new SchemaStep.Alter(rename.Next, $"ALTER TABLE {rename.Former.Quoted()} RENAME TO {rename.Next.Quoted()}"))),
            .. tables.Bind(static table => table.Steps),
            .. retired
                .Filter(row => row.Kind is SqliteObjectKind.Lexical || (row.Kind is SqliteObjectKind.Vector && Vec0.IsSome))
                .Map(static row => (Phase.Drop, (SchemaStep)new SchemaStep.Alter(row.Name, row.Dropped))),
            .. Retired
                .Filter(name => renamed.Columns.ContainsKey(name) && !declared.Contains(name))
                .Map(static name => (Phase.Alter, (SchemaStep)new SchemaStep.Alter(name, $"DROP TABLE {name.Quoted()}"))),
        ];
        return (
            toSeq(steps.OrderBy(static row => row.Phase)).Map(static row => row.Step),
            tables.Bind(static table => table.Recorded) + kept + retired.Filter(row => row.Kind is SqliteObjectKind.Vector && Vec0.IsNone));
    }

    private (Seq<(Phase Phase, SchemaStep Step)> Steps, Seq<SqliteObject> Recorded) Changed(SqliteTable table, SqliteLive live) {
        Option<Set<string>> columns = live.Columns.Find(table.Name);
        Seq<SqliteObject> recorded = live.Recorded.Filter(row => string.Equals(row.Owner, table.Name, StringComparison.Ordinal));
        Seq<(string Next, string Former)> renames = table.FormerColumns.Filter(rename => columns.Exists(names => names.Contains(rename.Former) && !names.Contains(rename.Next)));
        (Seq<SqliteObject> frozen, Seq<SqliteObject> prior) = recorded
            .Map(row => renames.Fold(row, static (held, rename) => held.ColumnRenamed(rename.Former, rename.Next)))
            .Partition(row => row.Kind is SqliteObjectKind.Vector && Vec0.IsNone);
        Seq<(Option<SqliteObject> Was, Option<SqliteObject> Now)> edits =
            prior.Filter(row => !table.Objects.Exists(held => held.Identity == row.Identity)).Map(static row => (Was: Some(row), Now: Option<SqliteObject>.None))
            + table.Objects.Map(row => (Was: prior.Find(held => held.Identity == row.Identity), Now: Some(row))).Filter(static edit => edit.Was != edit.Now);
        bool fresh = recorded.IsEmpty;
        bool rebuilt = !fresh && edits.Exists(edit => edit.Now.Exists(row => row.Kind switch {
            SqliteObjectKind.Table => true,
            SqliteObjectKind.Column => edit.Was.IsSome ? table.Retyped.Contains(row.Name) : !table.Addable.Contains(row.Name) && !table.Unfilled.Contains(row.Name),
            SqliteObjectKind.NotNull or SqliteObjectKind.Check or SqliteObjectKind.Index or SqliteObjectKind.Lexical or SqliteObjectKind.Vector or SqliteObjectKind.Trigger => false,
        }));
        return (
            [
                .. Seq(
                        (When: fresh && columns.IsSome, Reason: "live table has no recorded schema"),
                        (When: !fresh && columns.IsNone, Reason: "recorded table is missing from the database"),
                        (When: !fresh && columns.Exists(names => names != toSet(recorded.Filter(static row => row.Kind is SqliteObjectKind.Column).Map(static row => row.Name))),
                            Reason: "live columns differ from recorded columns"))
                    .Filter(static hazard => hazard.When)
                    .Map(hazard => (Phase.Rename, (SchemaStep)new SchemaStep.Hazard(table.Name, hazard.Reason))),
                .. renames.Map(rename => (Phase.Rename, (SchemaStep)new SchemaStep.Alter(
                    $"{table.Name}.{rename.Next}",
                    $"ALTER TABLE {table.Name.Quoted()} RENAME COLUMN {rename.Former.Quoted()} TO {rename.Next.Quoted()}"))),
                .. edits.Bind(edit => Edited(table, edit.Was, edit.Now, fresh, rebuilt)),
                .. Seq(Rebuilt(table, columns.IfNone([]) + toSet(renames.Map(static rename => rename.Next)))).Filter(_ => rebuilt),
                .. table.Refills
                    .Filter(_ => rebuilt || edits.Exists(static edit => edit.Now.Exists(static row => row.Kind is SqliteObjectKind.Lexical or SqliteObjectKind.Vector or SqliteObjectKind.Trigger)))
                    .Map(static refill => (Phase.Refill, (SchemaStep)new SchemaStep.Alter(refill.Name, refill.Sql))),
            ],
            table.Objects + frozen);
    }

    private static Seq<(Phase Phase, SchemaStep Step)> Edited(SqliteTable table, Option<SqliteObject> was, Option<SqliteObject> now, bool fresh, bool rebuilt)
        => (was || now).ToSeq().Bind(row => (row.Kind, Was: was.IsSome, Now: now.IsSome) switch {
            (SqliteObjectKind.Table, _, _) => Seq((Phase.Create, (SchemaStep)new SchemaStep.Create(table.Name, table.Created(table.Name)))).Filter(_ => fresh),
            (SqliteObjectKind.Column, true, true) => Seq((Phase.Rename, (SchemaStep)new SchemaStep.Hazard(row.Identity.Path, "column changed without a RetypedColumn retirement")))
                .Filter(_ => !table.Retyped.Contains(row.Name)),
            (SqliteObjectKind.Column, true, false) when !table.Dropped.Contains(row.Name)
                => [(Phase.Rename, new SchemaStep.Hazard(row.Identity.Path, "column left the declaration without a DroppedColumn retirement"))],
            (SqliteObjectKind.Column, false, _) when !fresh && table.Unfilled.Contains(row.Name)
                => [(Phase.Rename, new SchemaStep.Hazard(row.Identity.Path, "NOT NULL column has no DEFAULT for existing rows"))],
            (SqliteObjectKind.NotNull, true, false) when !table.Objects.Exists(held => held.Kind is SqliteObjectKind.Column && string.Equals(held.Name, row.Name, StringComparison.Ordinal)) => [],
            (SqliteObjectKind.Column or SqliteObjectKind.NotNull or SqliteObjectKind.Check, _, _) => Replaced(was, now, Phase.Alter, Phase.Alter).Filter(_ => !fresh && !rebuilt),
            (SqliteObjectKind.Index or SqliteObjectKind.Trigger, _, _) => Replaced(was, now, Phase.Drop, Phase.Create).Filter(_ => !rebuilt),
            (SqliteObjectKind.Lexical or SqliteObjectKind.Vector, _, _) => Replaced(was, now, Phase.Drop, Phase.Create),
        });

    private static Seq<(Phase Phase, SchemaStep Step)> Replaced(Option<SqliteObject> was, Option<SqliteObject> now, Phase dropped, Phase added)
        => was.Map(row => (dropped, (SchemaStep)new SchemaStep.Alter(row.Identity.Path, row.Dropped))).ToSeq()
            + now.Map(row => (added, (SchemaStep)(was.IsNone && added is Phase.Create
                ? new SchemaStep.Create(row.Identity.Path, row.Added)
                : new SchemaStep.Alter(row.Identity.Path, row.Added)))).ToSeq();

    private static (Phase Phase, SchemaStep Step) Rebuilt(SqliteTable table, Set<string> held) {
        string staged = $"{table.Name}__new";
        Seq<(string Column, string Source)> copied = table.Copied.Filter(copy => held.Contains(copy.Column));
        return (Phase.Rebuild, new SchemaStep.Rebuild(table.Name, [
            table.Created(staged),
            .. Seq($"INSERT INTO {staged.Quoted()}({string.Join(", ", copied.Map(static copy => copy.Column.Quoted()))}) "
                + $"SELECT {string.Join(", ", copied.Map(static copy => copy.Source))} FROM {table.Name.Quoted()}").Filter(_ => !copied.IsEmpty),
            $"DROP TABLE {table.Name.Quoted()}",
            $"ALTER TABLE {staged.Quoted()} RENAME TO {table.Name.Quoted()}",
            .. table.Objects.Filter(static row => row.Kind is SqliteObjectKind.Index or SqliteObjectKind.Trigger).Map(static row => row.Sql),
        ]));
    }

    // --- [APPLICATION]

    internal Func<DataConnection, Instant, IO<Seq<SchemaStep>>> Reconcile(SchemaMode mode)
        => (db, _) =>
            from created in IO.liftAsync(env => db.CreateTableAsync<SqliteObject>(tableOptions: TableOptions.CreateIfNotExists, token: env.Token))
            from recorded in IO.liftAsync(env => db.GetTable<SqliteObject>().ToArrayAsync(env.Token))
            from columns in IO.liftAsync(env => db.QueryToArrayAsync<LiveColumn>(
                """SELECT m.name AS "Table", x.name AS "Name" FROM sqlite_schema AS m, pragma_table_xinfo(m.name) AS x WHERE m.type = 'table'""",
                env.Token))
            let plan = Plan(new SqliteLive(
                toSeq(recorded),
                toHashMap(columns.ToLookup(static column => column.Table, static column => column.Name, StringComparer.Ordinal).Select(static table => (table.Key, toSet(table))))))
            let rebuilds = plan.Steps.Exists(static step => step is SchemaStep.Rebuild)
            from applied in (mode, plan.Steps.IsEmpty, Blocked: plan.Steps.Exists(static step => step is SchemaStep.Hazard) || (mode is SchemaMode.ApplySafe && rebuilds)) switch {
                (SchemaMode.PlanOnly, _, _) or (SchemaMode.ApplySafe or SchemaMode.ApplyAllowRebuild, true, _) => IO.pure(unit),
                (SchemaMode.ApplySafe or SchemaMode.ApplyAllowRebuild, false, true) => IO.fail<Unit>(Fault.Of(DataReason.SchemaBlocked, plan.Steps)),
                (SchemaMode.ApplySafe or SchemaMode.ApplyAllowRebuild, false, false) => Applied(db, plan.Steps, plan.Recorded, rebuilds),
            }
            select plan.Steps;

    private static IO<Unit> Applied(DataConnection db, Seq<SchemaStep> steps, Seq<SqliteObject> recorded, bool rebuilds)
        => when(rebuilds, Executed(db, "PRAGMA foreign_keys = OFF;"))
            .As()
            .Bind(_ => (
                from transaction in useAsync(IO.liftAsync(env => db.BeginTransactionAsync(env.Token)))
                from ran in steps
                    .Bind(static step => step switch {
                        SchemaStep.Create { Sql: var sql } => Seq(sql),
                        SchemaStep.Alter { Sql: var sql } => Seq(sql),
                        SchemaStep.Rebuild { Sql: var statements } => statements,
                        SchemaStep.Hazard => [],
                    })
                    .MapM(sql => Executed(db, sql))
                from orphans in rebuilds
                    ? IO.liftAsync(env => db.QueryToArrayAsync<string>("""SELECT "table" FROM pragma_foreign_key_check""", env.Token))
                    : IO.pure<string[]>([])
                from sound in IO.lift(Fault.Unless(orphans is [], DataReason.SchemaBlocked, toSeq(orphans)))
                from cleared in IO.liftAsync(env => db.GetTable<SqliteObject>().DeleteAsync(env.Token))
                from written in IO.liftAsync(env => db.BulkCopyAsync(recorded, env.Token))
                from committed in IO.liftAsync(env => db.CommitTransactionAsync(env.Token).ToUnit())
                select committed).Bracket())
            .Ensuring(when(rebuilds, Executed(db, "PRAGMA foreign_keys = ON;")));

    private static IO<Unit> Executed(DataConnection db, string sql) => IO.liftAsync(env => db.ExecuteAsync(sql, env.Token)).Map(static _ => unit);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file sealed record Lowered<T>(Seq<SqliteObject> Objects, Seq<(string Column, SchemaSpec<T> Spec, string Clause)> Clauses = default, Seq<string> Constraints = default,
    Option<SqliteLexical> Lexical = default, Option<SqliteVector> Vector = default) where T : class;

file sealed class TableReader(MappingSchema mapping, Option<string> vec0) : EntityReader<Fin<SqliteTable>> {
    private const string Synthetic = "_rowid";

    private static readonly Seq<string> s_reserved = ["rowid", "_rowid_", "oid"];
    private static readonly HashMap<string, string> s_configs = HashMap(("simple", "unicode61 remove_diacritics 2"), ("english", "porter unicode61 remove_diacritics 2"));
    private static readonly Seq<string> s_tokenizers = ["unicode61", "ascii", "porter", "trigram"];
    private static readonly HashMap<VectorMetric, (string Name, Func<double, double> Similarity)> s_metrics = HashMap(
        (VectorMetric.Cosine, (Name: "cosine", Similarity: new Func<double, double>(static distance => 1d - distance))),
        (VectorMetric.L2, (Name: "l2", Similarity: new Func<double, double>(static distance => 1d / (1d + distance)))));
    private static readonly HashMap<CompareOp, string> s_relations = HashMap((CompareOp.Eq, "="), (CompareOp.Lt, "<"), (CompareOp.Le, "<="), (CompareOp.Gt, ">"), (CompareOp.Ge, ">="));

    // --- [TABLES]

    public override Fin<SqliteTable> Read<T>(Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements) {
        EntityDescriptor table = mapping.GetEntityDescriptor(typeof(T));
        string name = table.Name.Name;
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
               let rowId = alias.Map(static column => column.ColumnName).IfNone(searched ? Synthetic : "rowid")
               from retired in retirements
                   .FoldM(
                       (Former: Option<string>.None, Moves: Seq<(string Next, string Former)>(), Dropped: Set<string>(), Retyped: Set<string>()),
                       (state, retirement) => retirement switch {
                           Retirement<T>.RenamedTable { From: var former } => Fin.Succ(state with { Former = former }),
                           Retirement<T>.RenamedColumn { From: var former, To: var next } => Named(table, next.MemberName).Map(column => state with { Moves = state.Moves.Add((column.ColumnName, former)) }),
                           Retirement<T>.DroppedColumn { Column: var gone } => Fin.Succ(state with { Dropped = state.Dropped.Add(gone) }),
                           Retirement<T>.RetypedColumn { Column: var member } => Named(table, member.MemberName).Map(column => state with { Retyped = state.Retyped.Add(column.ColumnName) }),
                       })
                   .As()
               from lowered in specs.Traverse(spec => Parts(spec, table, rowId)).As()
               let clauses = lowered.Bind(static part => part.Clauses)
               let columns = from row in typed
                             let own = clauses.Filter(clause => string.Equals(clause.Column, row.Column.ColumnName, StringComparison.Ordinal))
                             let quoted = row.Column.ColumnName.Quoted()
                             let generated = own.Exists(static clause => clause.Spec is SchemaSpec<T>.Computed or SchemaSpec<T>.Stored)
                             let required = !row.Column.CanBeNull && !row.Column.IsPrimaryKey
                             let definition = (alias.Exists(held => ReferenceEquals(held, row.Column)), row.Column.IsIdentity) switch {
                                 (true, true) => $"{quoted} {row.Type.Key} PRIMARY KEY AUTOINCREMENT",
                                 (true, false) => $"{quoted} {row.Type.Key} PRIMARY KEY",
                                 (false, _) => $"{quoted} {row.Type.Key}{string.Concat(own.Map(static clause => clause.Clause))}",
                             }
                             select (
                                 Name: row.Column.ColumnName,
                                 Definition: definition,
                                 Required: required,
                                 Copy: generated ? None : Some((row.Column.ColumnName, retired.Retyped.Contains(row.Column.ColumnName) ? $"CAST({quoted} AS {row.Type.Key})" : quoted)),
                                 Addable: !required && !row.Column.IsPrimaryKey && !own.Exists(static clause => clause.Spec is SchemaSpec<T>.Default or SchemaSpec<T>.Stored),
                                 Unfilled: required && !generated && !own.Exists(static clause => clause.Spec is SchemaSpec<T>.Default))
               select new SqliteTable(
                   table,
                   name,
                   rowId,
                   [
                       new SqliteObject(SqliteObjectKind.Table, name, name, string.Join(", ", (alias.IsSome, keys.IsEmpty, searched) switch {
                           (true, _, _) or (false, true, _) => Seq<string>(),
                           (false, false, true) => Seq($"UNIQUE ({string.Join(", ", keys.Map(static key => key.ColumnName.Quoted()))})"),
                           (false, false, false) => Seq($"PRIMARY KEY ({string.Join(", ", keys.Map(static key => key.ColumnName.Quoted()))})"),
                       } + lowered.Bind(static part => part.Constraints))),
                       .. (alias.IsNone && searched ? Some(new SqliteObject(SqliteObjectKind.Column, name, Synthetic, $"{Synthetic.Quoted()} INTEGER PRIMARY KEY")) : None).ToSeq(),
                       .. columns.Map(column => new SqliteObject(SqliteObjectKind.Column, name, column.Name, column.Definition)),
                       .. columns.Filter(static column => column.Required).Map(column => new SqliteObject(SqliteObjectKind.NotNull, name, column.Name, "NOT NULL")),
                       .. lowered.Bind(static part => part.Objects),
                   ],
                   lowered.Choose(static part => part.Lexical).Head,
                   lowered.Choose(static part => part.Vector).Head,
                   retired.Former,
                   retired.Moves,
                   retired.Dropped,
                   retired.Retyped,
                   (alias.IsNone && searched ? Seq((Synthetic, Synthetic.Quoted())) : []) + columns.Choose(static column => column.Copy),
                   toSet(columns.Filter(static column => column.Addable).Map(static column => column.Name)),
                   toSet(columns.Filter(static column => column.Unfilled).Map(static column => column.Name)));
    }

    // --- [SPECS]

    private Fin<Lowered<T>> Parts<T>(SchemaSpec<T> spec, EntityDescriptor table, string rowId) where T : class
        => spec switch {
            SchemaSpec<T>.Index { Name: var index, Kind: (IndexKind.BTree or IndexKind.Unique) and var kind, Columns: var members, Where: var where } => (
                    members.Traverse(member => Named(table, member.MemberName)).As(),
                    where.Traverse(filter => Condition(filter, table)).As())
                .Apply((columns, condition) => new Lowered<T>([new SqliteObject(
                    SqliteObjectKind.Index,
                    table.Name.Name,
                    index,
                    $"{(kind is IndexKind.Unique ? "CREATE UNIQUE INDEX" : "CREATE INDEX")} {index.Quoted()} ON {table.Name.Name.Quoted()}"
                    + $"({string.Join(", ", columns.Map(static column => column.ColumnName.Quoted()))}){condition.Map(static text => $" WHERE {text}").IfNone("")}")]))
                .As(),
            SchemaSpec<T>.Index { Kind: IndexKind.Gin } or SchemaSpec<T>.TemporalUnique => Fault.Of(DataReason.Unsupported, (table.ObjectType, spec)),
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
                    s_metrics.Find(metric).ToFin(Fault.Of(DataReason.Unsupported, (table.ObjectType, metric))),
                    Indexed(kind, quantization, dimensions))
                .Apply((column, measure, indexed) => vec0.IsSome
                    ? new Lowered<T>(
                        Triggers(
                                table.Name.Name,
                                index,
                                column.ColumnName.Quoted(),
                                $"INSERT INTO {index.Quoted()}(rowid, embedding) SELECT new.{rowId.Quoted()}, new.{column.ColumnName.Quoted()} WHERE new.{column.ColumnName.Quoted()} IS NOT NULL",
                                $"DELETE FROM {index.Quoted()} WHERE rowid = old.{rowId.Quoted()}")
                            .Cons(new SqliteObject(SqliteObjectKind.Vector, table.Name.Name, index, string.Create(
                                CultureInfo.InvariantCulture,
                                $"CREATE VIRTUAL TABLE {index.Quoted()} USING vec0(embedding float[{dimensions}] distance_metric={measure.Name}{indexed.Map(static by => $" INDEXED BY {by}").IfNone("")})"))),
                        Vector: new SqliteVector(index, column, dimensions, measure.Similarity, kind))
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
                    + $"ON DELETE {(action switch { DeleteAction.Restrict => "RESTRICT", DeleteAction.Cascade => "CASCADE", DeleteAction.SetNull => "SET NULL" })}",
                ])),
        };

    private static Fin<Lowered<T>> Clause<T>(SchemaSpec<T> spec, EntityDescriptor table, ColumnRef<T> member, string clause) where T : class
        => Named(table, member.MemberName).Map(column => new Lowered<T>([], [(column.ColumnName, spec, clause)]));

    private static Lowered<T> Lexical<T>(string table, string rowId, string index, Seq<(ColumnDescriptor Column, double Weight)> columns, string tokenizer) where T : class {
        string listed = string.Join(", ", columns.Map(static entry => entry.Column.ColumnName.Quoted()));
        return new(
            Triggers(
                    table,
                    index,
                    listed,
                    $"INSERT INTO {index.Quoted()}(rowid, {listed}) VALUES (new.{rowId.Quoted()}, {string.Join(", ", columns.Map(static entry => $"new.{entry.Column.ColumnName.Quoted()}"))})",
                    $"INSERT INTO {index.Quoted()}({index.Quoted()}, rowid, {listed}) "
                    + $"VALUES ('delete', old.{rowId.Quoted()}, {string.Join(", ", columns.Map(static entry => $"old.{entry.Column.ColumnName.Quoted()}"))})")
                .Cons(new SqliteObject(
                    SqliteObjectKind.Lexical,
                    table,
                    index,
                    $"CREATE VIRTUAL TABLE {index.Quoted()} USING fts5({listed}, content={table.Quoted('\'')}, content_rowid={rowId.Quoted('\'')}, tokenize={tokenizer.Quoted('\'')})")),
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
