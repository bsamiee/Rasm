using System.Globalization;
using System.Linq.Expressions;
using System.Reflection;
using System.Runtime.InteropServices;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.DataProvider.SQLite;
using LinqToDB.Mapping;
using LinqToDB.SqlQuery;
using Microsoft.Data.Sqlite;
using NodaTime;
using NodaTime.Text;
using Rasm.Storage.Records;
using Rasm.Traversals;
using SQLitePCL;

namespace Rasm.Sqlite;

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
    RowId,
}

internal enum SqliteChange {
    Altered,
    Rebuilt,
    Refused,
}

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class StrictType {
    public static readonly StrictType Int = new(nameof(Int).ToUpperInvariant(), DataType.Int64);
    public static readonly StrictType Integer = new(nameof(Integer).ToUpperInvariant(), DataType.Int64);
    public static readonly StrictType Real = new(nameof(Real).ToUpperInvariant(), DataType.Double);
    public static readonly StrictType Text = new(nameof(Text).ToUpperInvariant(), DataType.NVarChar);
    public static readonly StrictType Blob = new(nameof(Blob).ToUpperInvariant(), DataType.VarBinary);
    public static readonly StrictType Any = new(nameof(Any).ToUpperInvariant(), DataType.Undefined);

    public DataType Kind { get; }
}

internal sealed record EventRow(long Sequence, StreamKey Stream, long Version, string Type, ReadOnlyMemory<byte> Data, Instant At);

internal sealed record EventTagRow(string Kind, string Value, long Sequence);

internal sealed record IndexRow(long RowId);

internal sealed record VectorRow(long RowId, byte[] Embedding, double Distance, long K);

internal sealed record SqliteObject(SqliteObjectKind Kind, string Owner, string Name, string Sql) {
    internal bool IsAttached => Kind is SqliteObjectKind.Index or SqliteObjectKind.Lexical or SqliteObjectKind.Vector or SqliteObjectKind.Trigger;

    internal (SqliteObjectKind Space, string Owner, string Name) Identity
        => Kind switch {
            SqliteObjectKind.RowId => (SqliteObjectKind.Column, Owner, Name),
            SqliteObjectKind.Column or SqliteObjectKind.NotNull or SqliteObjectKind.Check => (Kind, Owner, Name),
            SqliteObjectKind.Table or SqliteObjectKind.Index or SqliteObjectKind.Lexical or SqliteObjectKind.Vector or SqliteObjectKind.Trigger
                => (SqliteObjectKind.Table, "", Name),
        };

    internal string Path => Identity.Owner.Length is 0 ? Name : $"{Owner}.{Name}";

    internal string Added
        => Kind switch {
            SqliteObjectKind.Table or SqliteObjectKind.Index or SqliteObjectKind.Lexical or SqliteObjectKind.Vector or SqliteObjectKind.Trigger => Sql,
            SqliteObjectKind.Column or SqliteObjectKind.RowId => $"ALTER TABLE {Owner.Quoted()} ADD COLUMN {Sql}",
            SqliteObjectKind.NotNull or SqliteObjectKind.Check => Sql,
        };

    internal string Dropped
        => Kind switch {
            SqliteObjectKind.Table or SqliteObjectKind.Lexical or SqliteObjectKind.Vector => $"DROP TABLE {Name.Quoted()}",
            SqliteObjectKind.Index => $"DROP INDEX {Name.Quoted()}",
            SqliteObjectKind.Trigger => $"DROP TRIGGER {Name.Quoted()}",
            SqliteObjectKind.Column or SqliteObjectKind.RowId => $"ALTER TABLE {Owner.Quoted()} DROP COLUMN {Name.Quoted()}",
            SqliteObjectKind.NotNull or SqliteObjectKind.Check => "",
        };

    internal SqliteObject Reowned(string former, string next)
        => this with {
            Owner = string.Equals(Owner, former, StringComparison.Ordinal) ? next : Owner,
            Name = Kind is SqliteObjectKind.Table && string.Equals(Name, former, StringComparison.Ordinal) ? next : Name,
        };

    internal SqliteObject RekeyedColumn(string former, string next)
        => Kind is SqliteObjectKind.Column or SqliteObjectKind.NotNull && string.Equals(Name, former, StringComparison.Ordinal)
            ? this with { Name = next }
            : this;
}

internal sealed record SqliteForeignKey(string Name, Seq<string> LocalColumns, string TargetTable, Seq<string> RemoteColumns, string OnDelete) {
    internal string Format(Func<string, string> tableName, Func<string, string, string> columnName, string ownerTable)
        => $"CONSTRAINT {Name.Quoted()} FOREIGN KEY ({string.Join(", ", LocalColumns.Map(col => columnName(ownerTable, col).Quoted()))}) "
            + $"REFERENCES {tableName(TargetTable).Quoted()}({string.Join(", ", RemoteColumns.Map(col => columnName(TargetTable, col).Quoted()))}) "
            + $"ON DELETE {OnDelete}";
}

internal sealed record SqliteIndex(string Name, string CreateClause, Seq<(string Column, bool Descending)> Columns, Option<string> WhereSql) {
    internal string Format(string tableName, Func<string, string> columnName)
        => $"{CreateClause} {Name.Quoted()} ON {tableName.Quoted()}"
            + $"({string.Join(", ", Columns.Map(col => col.Descending ? $"{columnName(col.Column).Quoted()} DESC" : columnName(col.Column).Quoted()))})"
            + $"{string.Concat(WhereSql.Map(static text => $" WHERE {text}").ToSeq())}";
}

internal sealed record SqliteColumn(SqliteObject Declaration, string TypeKey, string PrimaryClause, string ExtraClauses, Option<string> Source, Option<string> Former,
    SqliteChange Arrival, SqliteChange Modification) {
    internal string Name => Declaration.Name;

    internal Option<SqliteObject> Constraint { get; init; }

    internal string Definition => Constraint.Map(held => $"{Declaration.Sql} {held.Sql}").IfNone(Declaration.Sql);

    internal string DeclarationFor(string columnName) => $"{columnName.Quoted()} {TypeKey}{PrimaryClause}{ExtraClauses}";
}

internal sealed record SqliteLexical(string Name, Seq<(ColumnDescriptor Column, double Weight)> Columns) {
    private static readonly MethodInfo s_bm25 = ((Func<ISQLiteExtensions?, IndexRow, double[], double>)SQLiteExtensions.FTS5bm25).Method;

    internal Expression<Func<IndexRow, double>> Score { get; } = Scored(Columns);

    internal string Rebuild => $"INSERT INTO {Name.Quoted()}({Name.Quoted()}) VALUES('rebuild')";

    internal ITable<IndexRow> Rows(DataConnection db) => db.GetTable<IndexRow>().TableName(Name);

    private static Expression<Func<IndexRow, double>> Scored(Seq<(ColumnDescriptor Column, double Weight)> columns) {
        ParameterExpression row = Expression.Parameter(typeof(IndexRow), "row");
        Expression weights = Expression.NewArrayInit(typeof(double), columns.Map(static entry => Expression.Constant(entry.Weight)).AsEnumerable());
        return Expression.Lambda<Func<IndexRow, double>>(
            Expression.Negate(Expression.Call(s_bm25, Expression.Constant(value: null, typeof(ISQLiteExtensions)), row, weights)),
            row);
    }
}

internal sealed record SqliteVector(string Name, ColumnDescriptor Column, int Dimensions, VectorMetric Metric, string Distance) {
    internal Seq<string> Refill(string table, string rowId)
        => [
            $"DELETE FROM {Name.Quoted()}",
            $"INSERT INTO {Name.Quoted()}(rowid, embedding) SELECT {rowId.Quoted()}, {Column.ColumnName.Quoted()} "
            + $"FROM {table.Quoted()} WHERE {Column.ColumnName.Quoted()} IS NOT NULL",
        ];

    internal string MembershipFindings(string table, string rowId)
        => $"""
            SELECT {Name.Quoted('\'')}, 'row ' || rowid || ' of ' || {table.Quoted('\'')} || ' is not indexed'
            FROM (SELECT {rowId.Quoted()} AS rowid FROM {table.Quoted()} WHERE {Column.ColumnName.Quoted()} IS NOT NULL EXCEPT SELECT rowid FROM {Name.Quoted()})
            UNION ALL
            SELECT {Name.Quoted('\'')}, 'row ' || rowid || ' has no vector in ' || {table.Quoted('\'')}
            FROM (SELECT rowid FROM {Name.Quoted()} EXCEPT SELECT {rowId.Quoted()} FROM {table.Quoted()} WHERE {Column.ColumnName.Quoted()} IS NOT NULL)
            """;
}

internal sealed record SqliteTable(EntityDescriptor Descriptor, string RowId, Seq<SqliteColumn> Columns, Option<(bool Unique, Seq<string> Columns)> KeyConstraint,
    Seq<SqliteForeignKey> ForeignKeys, Seq<SqliteIndex> Indexes, Seq<SqliteObject> Parts, Option<SqliteLexical> Lexical, Option<SqliteVector> Vector, Option<string> Former,
    HashSet<string> Dropped) {
    private static readonly Func<string, string> s_identityTable = static name => name;
    private static readonly Func<string, string, string> s_identityColumn = static (_, column) => column;

    internal Seq<string> Constraints { get; } = FormatConstraints(Descriptor.Name.Name, KeyConstraint, ForeignKeys, s_identityTable, s_identityColumn);

    internal Seq<SqliteObject> Objects { get; } = [
        new SqliteObject(SqliteObjectKind.Table, Descriptor.Name.Name, Descriptor.Name.Name,
            string.Join(", ", FormatConstraints(Descriptor.Name.Name, KeyConstraint, ForeignKeys, s_identityTable, s_identityColumn))),
        .. Columns.Map(static column => column.Declaration),
        .. Columns.Choose(static column => column.Constraint),
        .. Parts,
    ];

    internal Seq<(string Name, string Sql)> Refills(bool hasVec0)
        => Lexical.Map(static lexical => (lexical.Name, Sql: lexical.Rebuild)).ToSeq()
            + (hasVec0 ? Vector.ToSeq().Bind(vector => vector.Refill(Descriptor.Name.Name, RowId).Map(sql => (vector.Name, Sql: sql))) : []);

    internal Option<SqliteColumn> Column(string name) => Columns.Find(column => string.Equals(column.Name, name, StringComparison.Ordinal));

    internal Fin<ColumnDescriptor> BlobColumn<TRow>(ColumnRef<TRow> column, bool writable) where TRow : class
        => from descriptor in Descriptor.Described(column.MemberName)
           from type in SqliteStorage.Declared(descriptor)
           from valid in Fault.Unless(
               type == StrictType.Blob && (!writable || !descriptor.SkipOnUpdate),
               StorageReason.Invalid,
               (Row: typeof(TRow), Column: descriptor.MemberName, Type: type, Writable: writable))
           select descriptor;

    internal string PreRenameSql(SqliteObject declared, Func<string, string> formerTable, Func<string, string, string> formerColumn) {
        string table = Descriptor.Name.Name;
        return declared.Kind switch {
            SqliteObjectKind.Table => string.Join(", ", FormatConstraints(table, KeyConstraint, ForeignKeys, formerTable, formerColumn)),
            SqliteObjectKind.Column => Column(declared.Name)
                .Map(column => column.DeclarationFor(formerColumn(table, column.Name)))
                .IfNone(declared.Sql),
            SqliteObjectKind.Index => Indexes
                .Find(index => string.Equals(index.Name, declared.Name, StringComparison.Ordinal))
                .Map(index => index.Format(formerTable(table), col => formerColumn(table, col)))
                .IfNone(declared.Sql),
            SqliteObjectKind.RowId or SqliteObjectKind.NotNull or SqliteObjectKind.Check
                or SqliteObjectKind.Lexical or SqliteObjectKind.Vector or SqliteObjectKind.Trigger => declared.Sql,
        };
    }

    internal SqliteChange Change(SqliteObject row, Option<SqliteObject> previous)
        => row.Kind switch {
            SqliteObjectKind.RowId when previous.Exists(static prior => prior.Kind is SqliteObjectKind.Column) => SqliteChange.Refused,
            SqliteObjectKind.Table or SqliteObjectKind.RowId or SqliteObjectKind.NotNull or SqliteObjectKind.Check => SqliteChange.Rebuilt,
            SqliteObjectKind.Column => Column(row.Name).Match(
                Some: column => previous.IsSome ? column.Modification : column.Arrival,
                None: () => Dropped.Contains(row.Name) ? SqliteChange.Altered : SqliteChange.Refused),
            SqliteObjectKind.Index or SqliteObjectKind.Lexical or SqliteObjectKind.Vector or SqliteObjectKind.Trigger => SqliteChange.Altered,
        };

    internal string Created(string name)
        => $"CREATE TABLE {name.Quoted()}({string.Join(", ", Columns.Map(static column => column.Definition)
            + Parts.Filter(static part => part.Kind is SqliteObjectKind.Check).Map(static part => part.Sql)
            + Constraints)}) STRICT";

    private static Seq<string> FormatConstraints(string ownerTable, Option<(bool Unique, Seq<string> Columns)> keyConstraint, Seq<SqliteForeignKey> foreignKeys,
        Func<string, string> tableName, Func<string, string, string> columnName)
        => keyConstraint.Map(key => $"{(key.Unique ? "UNIQUE" : "PRIMARY KEY")} ({string.Join(", ", key.Columns.Map(col => columnName(ownerTable, col).Quoted()))})").ToSeq()
            + foreignKeys.Map(fk => fk.Format(tableName, columnName, ownerTable));

    internal Seq<string> Rebuilt(HashSet<string> held) {
        string table = Descriptor.Name.Name;
        string staged = $"{table}__new";
        Seq<(string Column, string Source)> copied = Columns
            .Filter(column => held.Contains(column.Name))
            .Choose(static column => column.Source.Map(source => (Column: column.Name.Quoted(), Source: source)));
        return [
            Created(staged),
            .. toSeq(Descriptor.Columns).Exists(static column => column.IsIdentity)
                ? Seq($"INSERT INTO sqlite_sequence(name, seq) SELECT {staged.Quoted('\'')}, seq FROM sqlite_sequence WHERE name = {table.Quoted('\'')}")
                : [],
            .. copied.IsEmpty
                ? Seq($"INSERT INTO {staged.Quoted()}(rowid) SELECT rowid FROM {table.Quoted()}")
                : Seq(
                    $"INSERT INTO {staged.Quoted()}({string.Join(", ", copied.Map(static copy => copy.Column))}) "
                    + $"SELECT {string.Join(", ", copied.Map(static copy => copy.Source))} FROM {table.Quoted()}"),
            $"DROP TABLE {table.Quoted()}",
            $"ALTER TABLE {staged.Quoted()} RENAME TO {table.Quoted()}",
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
        HashMap<(string Table, string Next), string> formerColumns = toHashMap(tables.Bind(table => {
            string tableName = table.Descriptor.Name.Name;
            Option<HashSet<string>> liveCols = columns.Find(tableName);
            return table.Columns.Choose(column => column.Former
                .Filter(former => liveCols.Exists(names => names.Contains(former) && !names.Contains(column.Name)))
                .Map(former => ((tableName, column.Name), former)));
        }));
        string FormerTable(string next) => formerTables.Find(next).IfNone(next);
        string FormerColumn(string tableName, string next) => formerColumns.Find((tableName, next)).IfNone(next);
        (Seq<SqliteObject> retired, Seq<SqliteObject> kept) = ledger.Filter(row => !declared.Contains(row.Owner)).Partition(row => Retired.Contains(row.Owner));
        Seq<(Seq<(Phase Phase, SchemaStep Step)> Steps, Seq<SqliteObject> Recorded)> changes = tables
            .Map(table => Changed(table, toSeq(owned[table.Descriptor.Name.Name]), columns.Find(table.Descriptor.Name.Name), FormerTable, FormerColumn))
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

    private (Seq<(Phase Phase, SchemaStep Step)> Steps, Seq<SqliteObject> Recorded) Changed(SqliteTable table, Seq<SqliteObject> ledger, Option<HashSet<string>> live,
        Func<string, string> formerTable, Func<string, string, string> formerColumn) {
        string name = table.Descriptor.Name.Name;
        Seq<(string Former, string Next)> renames = table.Columns.Choose(column => column.Former
            .Filter(former => live.Exists(names => names.Contains(former) && !names.Contains(column.Name)))
            .Map(former => (Former: former, Next: column.Name)));
        Option<HashSet<string>> columns = live.Map(names => renames.Fold(names, static (held, rename) => held.Remove(rename.Former).Add(rename.Next)));
        (Seq<SqliteObject> frozen, Seq<SqliteObject> recorded) = ledger
            .Map(row => renames.Fold(row, static (held, rename) => held.RekeyedColumn(rename.Former, rename.Next)))
            .Partition(row => row.Kind is SqliteObjectKind.Vector && Vec0.IsNone);
        HashSet<string> expected = toHashSet(recorded.Filter(static row => row.Kind is SqliteObjectKind.Column or SqliteObjectKind.RowId).Map(static row => row.Name));
        return (
            (ledger.IsEmpty, columns.Map(names => names == expected).ToNullable()) switch {
                (true, null) => (Phase.Create, (SchemaStep)new SchemaStep.Create(name, table.Created(name)))
                    .Cons(Edits([], table.Parts.Filter(static part => part.IsAttached)).Bind(static edit => Replaced(edit.Was, edit.Now))),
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
            : Edits(recorded.Filter(static row => row.Kind is SqliteObjectKind.Lexical or SqliteObjectKind.Vector), table.Parts.Filter(static part => part.IsAttached));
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

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SqliteStorage {

    // --- [CONVERSIONS]

    private static readonly Seq<(Type Member, StrictType Type, Func<MappingSchema, MappingSchema> Registered)> s_columns = [
        .. Native(StrictType.Integer, typeof(bool), typeof(sbyte), typeof(byte), typeof(short), typeof(ushort), typeof(int), typeof(uint), typeof(long)),
        .. Native(StrictType.Real, typeof(float), typeof(double)),
        .. Native(StrictType.Text, typeof(string), typeof(char)),
        .. Native(StrictType.Blob, typeof(byte[])),
        Stored(StrictType.Blob, static id => id.ToByteArray(bigEndian: true), static (byte[] bytes) => new Guid(bytes, bigEndian: true)),
        Stored(StrictType.Blob, static bytes => bytes, static (byte[] bytes) => new ReadOnlyMemory<byte>(bytes)),
        Stored(StrictType.Blob, static bytes => bytes.AsMemory(), static (byte[] bytes) => ImmutableCollectionsMarshal.AsImmutableArray(bytes)),
        Stored(StrictType.Blob, Bytes, static (byte[] bytes) => new ReadOnlyMemory<float>(Coordinates(bytes))),
        Stored(StrictType.Blob, static vector => Bytes(vector), static (byte[] bytes) => Coordinates(bytes)),
        Stored(StrictType.Integer, static instant => instant.ToUnixTimeTicks(), static (long ticks) => Instant.FromUnixTimeTicks(ticks)),
        Stored(StrictType.Integer, static span => span.ToInt64Nanoseconds(), static (long nanoseconds) => NodaTime.Duration.FromNanoseconds(nanoseconds)),
        Stored(StrictType.Text, static date => LocalDatePattern.Iso.Format(date.WithCalendar(CalendarSystem.Iso)), static (string text) => LocalDatePattern.Iso.Parse(text).Value),
        Stored(StrictType.Text, static exact => exact.ToString("G29", CultureInfo.InvariantCulture),
            static (string text) => decimal.Parse(text, NumberStyles.Float, CultureInfo.InvariantCulture)),
        Stored(StrictType.Text, static whole => whole.ToString(CultureInfo.InvariantCulture), static (string text) => ulong.Parse(text, CultureInfo.InvariantCulture)),
    ];
    private static readonly FrozenDictionary<Type, StrictType> s_types = s_columns.ToFrozenDictionary(static row => row.Member, static row => row.Type);

    internal static MappingSchema Schema { get; } = new FluentMappingBuilder(s_columns
            .Fold(new MappingSchema(), static (schema, row) => row.Registered(schema))
            .SetConverter<Guid, Guid>(static id => new Guid(id.ToByteArray(), bigEndian: true), ConversionType.FromDatabase))
        .Entity<SqliteObject>()
        .HasTableName("_schema")
        .HasPrimaryKey(static held => held.Kind, 0)
        .HasPrimaryKey(static held => held.Owner, 1)
        .HasPrimaryKey(static held => held.Name, 2)
        .Build()
        .MappingSchema;

    internal static Fin<StrictType> Declared(ColumnDescriptor column)
        => Optional(column.DbType)
            .Match(
                Some: static stated => StrictType.TryGet(stated, out StrictType? type) ? Some(type) : None,
                None: () => Typed(column.ValueConverter?.ToProviderExpression.ReturnType ?? column.MemberType))
            .ToFin(Fault.Of(StorageReason.Invalid, (Entity: column.EntityDescriptor.ObjectType, Member: column.MemberName, column.DbType, column.MemberType)));

    internal static byte[] Bytes(ReadOnlyMemory<float> vector) => MemoryMarshal.AsBytes(vector.Span).ToArray();

    private static float[] Coordinates(byte[] bytes)
        => bytes.Length % sizeof(float) is 0
            ? MemoryMarshal.Cast<byte, float>(bytes).ToArray()
            : throw new FormatException($"Invalid vector byte length {bytes.Length}");

    private static Option<StrictType> Typed(Type stored)
        => (Nullable.GetUnderlyingType(stored) ?? stored) switch {
            { IsEnum: true } choice => Typed(choice.GetEnumUnderlyingType()),
            var leaf => s_types.TryGetValue(leaf, out StrictType? type) ? Some(type) : None,
        };

    private static Seq<(Type Member, StrictType Type, Func<MappingSchema, MappingSchema> Registered)> Native(StrictType type, params ReadOnlySpan<Type> members)
        => toSeq(members.ToArray()).Map(member => (Member: member, Type: type, Registered: new Func<MappingSchema, MappingSchema>(static schema => schema)));

    private static (Type Member, StrictType Type, Func<MappingSchema, MappingSchema> Registered) Stored<TValue, TBound, TRead>(StrictType type, Func<TValue, TBound> bind,
        Func<TRead, TValue> read) where TValue : notnull => (typeof(TValue), type, schema => schema.Stored(new SqlDataType(type.Kind, typeof(TValue)), bind, read));

    // --- [STATEMENTS]

    extension(DataConnection db) {
        internal IO<Unit> Executed(string sql) => IO.liftAsync(env => db.ExecuteAsync(sql, env.Token)).Map(static _ => unit);
    }

    // --- [LITERALS]

    extension(string text) {
        internal string Quoted(char mark = '"') => $"{mark}{text.Replace(new string(mark, 1), new string(mark, 2), StringComparison.Ordinal)}{mark}";
    }
}

file sealed record Definition<T>(Seq<SqliteObject> Parts, Seq<(ColumnDescriptor Column, SchemaSpec<T> Spec, string Text)> Clauses = default,
    Seq<SqliteForeignKey> ForeignKeys = default, Seq<SqliteIndex> Indexes = default, Option<SqliteLexical> Lexical = default, Option<SqliteVector> Vector = default) where T : class;

file sealed class TableReader(MappingSchema mapping, SqlDialect dialect, Option<string> vec0) : EntityReader<Fin<SqliteTable>> {
    private static readonly Seq<string> s_reserved = ["rowid", "_rowid_", "oid"];
    private static readonly HashMap<string, string> s_configs = HashMap(("simple", "unicode61 remove_diacritics 2"), ("english", "porter unicode61 remove_diacritics 2"));
    private static readonly Seq<string> s_tokenizers = ["unicode61", "ascii", "porter", "trigram"];
    private static readonly HashMap<VectorMetric, string> s_distances = HashMap((VectorMetric.Cosine, "cosine"), (VectorMetric.L2, "l2"));

    // --- [TABLES]

    public override Fin<SqliteTable> Read<T>(Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements) {
        EntityDescriptor table = mapping.GetEntityDescriptor(typeof(T));
        Seq<ColumnDescriptor> keys = table.PrimaryKey;
        bool searched = specs.Exists(static spec => spec is SchemaSpec<T>.Bm25 or SchemaSpec<T>.Vector);
        return from typed in toSeq(table.Columns).Traverse(Declared).As()
               let types = toHashMap(typed)
               from unreserved in Fault.Unless(
                   !typed.IsEmpty
                       && typed.Map(static row => row.Column.ColumnName).ToFrozenSet(StringComparer.OrdinalIgnoreCase).Count == typed.Count
                       && typed.ForAll(static row => !s_reserved.Exists(reserved => string.Equals(reserved, row.Column.ColumnName, StringComparison.OrdinalIgnoreCase))),
                   StorageReason.Invalid,
                   (typeof(T), s_reserved))
               from single in Fault.Unless(
                   specs.Filter(static spec => spec is SchemaSpec<T>.Bm25).Count <= 1 && specs.Filter(static spec => spec is SchemaSpec<T>.Vector).Count <= 1,
                   StorageReason.Invalid,
                   (typeof(T), specs))
               let alias = typed.Find(row => keys.Count is 1 && row.Column.IsPrimaryKey && row.Type == StrictType.Integer).Map(static row => row.Column)
               let rowId = alias.Map(static column => column.ColumnName).IfNone(searched ? "_rowid" : dialect.RowIdColumn)
               let unique = alias.IsNone && searched
               from valid in Fault.Unless(
                   typed.ForAll(row => !row.Column.IsIdentity || alias.Exists(key => key == row.Column))
                       && (!searched || alias.IsSome || !typed.Exists(row => string.Equals(row.Column.ColumnName, rowId, StringComparison.OrdinalIgnoreCase))),
                   StorageReason.Invalid,
                   (Row: typeof(T), Keys: keys))
               from renamed in retirements
                   .Choose(static retirement => retirement is Retirement<T>.RenamedColumn { From: var former, To: var next } ? Some((Former: former, next.MemberName)) : None)
                   .Traverse(Renamed)
                   .As()
               from retyped in retirements
                   .Choose(static retirement => retirement is Retirement<T>.RetypedColumn { Column: var member } ? Some(member.MemberName) : None)
                   .Traverse(table.Described)
                   .As()
               from lowered in specs.Traverse(spec => Parts(spec, table, rowId, types)).As()
               let clauses = lowered.Bind(static part => part.Clauses).ToLookup(static clause => clause.Column)
               select new SqliteTable(
                   table,
                   rowId,
                   (unique
                       ? Seq(new SqliteColumn(
                           new SqliteObject(SqliteObjectKind.RowId, table.Name.Name, rowId, $"{rowId.Quoted()} INTEGER PRIMARY KEY"),
                           "INTEGER",
                           " PRIMARY KEY",
                           "",
                           rowId.Quoted(),
                           Former: None,
                           SqliteChange.Rebuilt,
                           SqliteChange.Rebuilt))
                       : [])
                       + typed.Map(row => Column(
                           row.Column,
                           row.Type,
                           alias,
                           unique,
                           toSeq(clauses[row.Column]),
                           renamed.Find(rename => rename.Column == row.Column).Map(static rename => rename.Former),
                           retyped.Exists(column => column == row.Column) ? SqliteChange.Rebuilt : SqliteChange.Refused)),
                   alias.IsSome || keys.IsEmpty ? None : Some((Unique: unique, Columns: keys.Map(static key => key.ColumnName).Strict())),
                   lowered.Bind(static part => part.ForeignKeys),
                   lowered.Bind(static part => part.Indexes),
                   lowered.Bind(static part => part.Parts),
                   lowered.Choose(static part => part.Lexical).Head,
                   lowered.Choose(static part => part.Vector).Head,
                   retirements.Choose(static retirement => retirement is Retirement<T>.RenamedTable { From: var former } ? Some(former) : None).Last,
                   toHashSet(retirements.Choose(static retirement => retirement is Retirement<T>.DroppedColumn { Column: var gone } ? Some(gone) : None)));

        static Fin<(ColumnDescriptor Column, StrictType Type)> Declared(ColumnDescriptor column) => SqliteStorage.Declared(column).Map(type => (Column: column, Type: type));

        Fin<(ColumnDescriptor Column, string Former)> Renamed((string Former, string MemberName) rename) => table.Described(rename.MemberName).Map(column => (Column: column, rename.Former));
    }

    private static SqliteColumn Column<T>(ColumnDescriptor column, StrictType type, Option<ColumnDescriptor> alias, bool unique,
        Seq<(ColumnDescriptor Column, SchemaSpec<T> Spec, string Text)> clauses, Option<string> former, SqliteChange modification) where T : class {
        string owner = column.EntityDescriptor.Name.Name;
        string quoted = column.ColumnName.Quoted();
        bool required = column.IsPrimaryKey ? unique : !column.CanBeNull;
        bool generated = clauses.Exists(static clause => clause.Spec is SchemaSpec<T>.Computed or SchemaSpec<T>.Stored);
        bool filled = clauses.Exists(static clause => clause.Spec is SchemaSpec<T>.Default);
        string primary = (alias.Exists(held => held == column), column.IsIdentity) switch {
            (true, true) => " PRIMARY KEY AUTOINCREMENT",
            (true, false) => " PRIMARY KEY",
            (false, _) => "",
        };
        string extra = string.Concat(clauses.Map(static clause => clause.Text));
        string definition = $"{quoted} {type.Key}{primary}{extra}";
        return new SqliteColumn(
            new SqliteObject(SqliteObjectKind.Column, owner, column.ColumnName, definition),
            type.Key,
            primary,
            extra,
            generated ? None : Some(modification is SqliteChange.Rebuilt ? $"CAST({quoted} AS {type.Key})" : quoted),
            former,
            (required, generated, filled) switch {
                (true, false, false) => SqliteChange.Refused,
                (false, _, false) when !column.IsPrimaryKey && !clauses.Exists(static clause => clause.Spec is SchemaSpec<T>.Stored) => SqliteChange.Altered,
                (_, _, _) => SqliteChange.Rebuilt,
            },
            modification) {
            Constraint = required ? Some(new SqliteObject(SqliteObjectKind.NotNull, owner, column.ColumnName, "NOT NULL")) : None,
        };
    }

    // --- [SPECS]

    private Fin<Definition<T>> Parts<T>(SchemaSpec<T> spec, EntityDescriptor table, string rowId, HashMap<ColumnDescriptor, StrictType> types) where T : class {
        return spec switch {
            SchemaSpec<T>.Index { Name: var index, Kind: var kind, Columns: var members, Where: var where, Descending: var descending, Include: var included } => (
                    Fault.Unless(
                        !members.IsEmpty && descending.ForAll(member => members.Exists(key => key == member))
                            && (members + included).Distinct().Count == members.Count + included.Count,
                        StorageReason.Invalid,
                        (table.ObjectType, spec)),
                    (kind, included.IsEmpty) switch {
                        (IndexKind.BTree, _) => Fin.Succ("CREATE INDEX"),
                        (IndexKind.Unique, true) => "CREATE UNIQUE INDEX",
                        (IndexKind.Unique, false) or (IndexKind.UniqueNullsNotDistinct or IndexKind.Gin or IndexKind.Gist or IndexKind.Brin or IndexKind.Hash, _)
                            => Fault.Of(StorageReason.Unsupported, (table.ObjectType, spec)),
                    },
                    (members + included).Traverse(member => IndexedColumn(member, descending)).As(),
                    where.Traverse(filter => dialect.ToSql(table, filter)).As())
                .Apply((_, create, columns, condition) => {
                    SqliteIndex model = new(index, create, columns, condition);
                    return new Definition<T>(
                        [new SqliteObject(SqliteObjectKind.Index, table.Name.Name, index, model.Format(table.Name.Name, static col => col))],
                        Indexes: [model]);
                })
                .As(),
            SchemaSpec<T>.Traffic => new Definition<T>([]),
            SchemaSpec<T>.TemporalUnique or SchemaSpec<T>.Statistics or SchemaSpec<T>.Notices or SchemaSpec<T>.Partitioned or SchemaSpec<T>.ForeignKey { Period.IsSome: true }
                => Fault.Of(StorageReason.Unsupported, (table.ObjectType, spec)),
            SchemaSpec<T>.Bm25 { Name: var index, Columns: var weighted, Config: var config } => (
                    Fault.Unless(
                        !weighted.IsEmpty && weighted.Map(static entry => entry.Column).Distinct().Count == weighted.Count
                            && weighted.ForAll(static entry => double.IsFinite(entry.Weight) && entry.Weight >= 0d),
                        StorageReason.Invalid,
                        (table.ObjectType, spec)),
                    weighted.Traverse(Weighted).As(),
                    (s_configs.Find(config)
                            || s_tokenizers
                                .Find(tokenizer => string.Equals(config, tokenizer, StringComparison.Ordinal) || config.StartsWith($"{tokenizer} ", StringComparison.Ordinal))
                                .Map(_ => config))
                        .ToFin(Fault.Of(StorageReason.Invalid, (table.ObjectType, config))))
                .Apply((_, columns, tokenizer) => Lexical<T>(table.Name.Name, rowId, index, columns, tokenizer))
                .As(),
            SchemaSpec<T>.Vector { Name: var index, Column: var member, Dimensions: var dimensions, Metric: var metric, Kind: var kind, Quantization: var quantization } => (
                    from column in table.Described(member.MemberName)
                    from type in types.Find(column).ToFin(Fault.Of(StorageReason.Invalid, (table.ObjectType, column.MemberName)))
                    from valid in Fault.Unless(type == StrictType.Blob && dimensions > 0, StorageReason.Invalid, (table.ObjectType, column.MemberName, type, dimensions))
                    select column,
                    s_distances.Find(metric).ToFin(Fault.Of(StorageReason.Unsupported, (table.ObjectType, metric))),
                    Indexed(kind, quantization, dimensions))
                .Apply((column, distance, indexed) => {
                    SqliteVector vector = new(index, column, dimensions, metric, distance);
                    return vec0.IsSome
                        ? new Definition<T>(
                            new SqliteObject(SqliteObjectKind.Vector, table.Name.Name, index, string.Create(
                                    CultureInfo.InvariantCulture,
                                    $"CREATE VIRTUAL TABLE {index.Quoted()} USING vec0(embedding float[{dimensions}] distance_metric={distance}"
                                    + $"{string.Concat(indexed.Map(static method => $" INDEXED BY {method}").ToSeq())})"))
                                .Cons(Triggers(
                                    table.Name.Name,
                                    index,
                                    Seq(column.ColumnName.Quoted(), rowId.Quoted()),
                                    $"INSERT INTO {index.Quoted()}(rowid, embedding) SELECT new.{rowId.Quoted()}, new.{column.ColumnName.Quoted()} "
                                    + $"WHERE new.{column.ColumnName.Quoted()} IS NOT NULL",
                                    $"DELETE FROM {index.Quoted()} WHERE rowid = old.{rowId.Quoted()}")),
                            Vector: vector)
                        : new Definition<T>([], Vector: vector);
                })
                .As(),
            SchemaSpec<T>.Check { Name: var check, Condition: var condition } => dialect.ToSql(table, condition)
                .Map(text => new Definition<T>([new SqliteObject(SqliteObjectKind.Check, table.Name.Name, check, $"CONSTRAINT {check.Quoted()} CHECK ({text})")])),
            SchemaSpec<T>.Default { Column: var member, Expression: var expression } => Clause(spec, table, member, $" DEFAULT ({expression})"),
            SchemaSpec<T>.Computed { Column: var member, Expression: var expression } => Clause(spec, table, member, $" GENERATED ALWAYS AS ({expression}) VIRTUAL"),
            SchemaSpec<T>.Stored { Column: var member, Expression: var expression } => Clause(spec, table, member, $" GENERATED ALWAYS AS ({expression}) STORED"),
            SchemaSpec<T>.ForeignKey { Name: var constraint, Target: var target, Columns: var pairs, OnDelete: var action } => Fault
                .Unless(!pairs.IsEmpty, StorageReason.Invalid, (table.ObjectType, spec))
                .Bind(_ => References(table, mapping.GetEntityDescriptor(target), pairs))
                .Map(columns => new Definition<T>([], ForeignKeys: [
                    new SqliteForeignKey(
                        constraint,
                        columns.Map(static column => column.Local).Strict(),
                        mapping.GetEntityDescriptor(target).Name.Name,
                        columns.Map(static column => column.Remote).Strict(),
                        action switch {
                            DeleteAction.NoAction => "NO ACTION",
                            DeleteAction.Restrict => "RESTRICT",
                            DeleteAction.Cascade => "CASCADE",
                            DeleteAction.SetNull => "SET NULL",
                        }),
                ])),
        };

        Fin<(string Column, bool Descending)> IndexedColumn(ColumnRef<T> member, Seq<ColumnRef<T>> descending)
            => table.Described(member.MemberName)
                .Map(column => (Column: column.ColumnName, Descending: descending.Exists(held => held == member)));

        Fin<(ColumnDescriptor Column, double Weight)> Weighted((ColumnRef<T> Column, double Weight) entry)
            => from column in table.Described(entry.Column.MemberName)
               from type in types.Find(column).ToFin(Fault.Of(StorageReason.Invalid, (table.ObjectType, column.MemberName)))
               from valid in Fault.Unless(type == StrictType.Text, StorageReason.Invalid, (table.ObjectType, column.MemberName, type))
               select (Column: column, entry.Weight);
    }

    private static Fin<Seq<(string Local, string Remote)>> References<T>(EntityDescriptor table, EntityDescriptor target, Seq<(ColumnRef<T> From, string To)> pairs)
        where T : class
        => pairs.Traverse(pair => (table.Described(pair.From.MemberName), target.Described(pair.To))
                .Apply(static (local, remote) => (Local: local.ColumnName, Remote: remote.ColumnName))
                .As())
            .As();

    private static Fin<Definition<T>> Clause<T>(SchemaSpec<T> spec, EntityDescriptor table, ColumnRef<T> member, string text) where T : class
        => table.Described(member.MemberName).Map(column => new Definition<T>([], [(column, spec, text)]));

    private static Definition<T> Lexical<T>(string table, string rowId, string index, Seq<(ColumnDescriptor Column, double Weight)> columns, string tokenizer) where T : class {
        Seq<string> quoted = columns.Map(static entry => entry.Column.ColumnName.Quoted());
        string listed = string.Join(", ", quoted);
        return new(
            new SqliteObject(
                    SqliteObjectKind.Lexical,
                    table,
                    index,
                    $"CREATE VIRTUAL TABLE {index.Quoted()} USING fts5({listed}, content={table.Quoted('\'')}, "
                    + $"content_rowid={rowId.Quoted('\'')}, tokenize={tokenizer.Quoted('\'')})")
                .Cons(Triggers(
                    table,
                    index,
                    quoted.Add(rowId.Quoted()),
                    $"INSERT INTO {index.Quoted()}(rowid, {listed}) "
                    + $"VALUES (new.{rowId.Quoted()}, {string.Join(", ", columns.Map(static entry => $"new.{entry.Column.ColumnName.Quoted()}"))})",
                    $"INSERT INTO {index.Quoted()}({index.Quoted()}, rowid, {listed}) "
                    + $"VALUES ('delete', old.{rowId.Quoted()}, {string.Join(", ", columns.Map(static entry => $"old.{entry.Column.ColumnName.Quoted()}"))})")),
            Lexical: new SqliteLexical(index, columns));
    }

    private static Seq<SqliteObject> Triggers(string table, string index, Seq<string> watched, string insert, string delete)
        => Seq(
                (Suffix: "ai", Event: $"INSERT ON {table.Quoted()}", Body: insert),
                (Suffix: "ad", Event: $"DELETE ON {table.Quoted()}", Body: delete),
                (Suffix: "au", Event: $"UPDATE ON {table.Quoted()} WHEN {string.Join(" OR ", watched.Map(static column => $"old.{column} IS NOT new.{column}"))}",
                    Body: $"{delete}; {insert}"))
            .Map(row => new SqliteObject(
                SqliteObjectKind.Trigger,
                table,
                $"{index}_{row.Suffix}",
                $"CREATE TRIGGER {$"{index}_{row.Suffix}".Quoted()} AFTER {row.Event} BEGIN {row.Body}; END"));

    private static Fin<Option<string>> Indexed(VectorIndexKind kind, VectorQuantization quantization, int dimensions)
        => (kind, quantization) switch {
            (VectorIndexKind.Hnsw or VectorIndexKind.IvfFlat, VectorQuantization.Bit) when dimensions % 8 is not 0
                => Fault.Of(StorageReason.Invalid, (kind, quantization, dimensions)),
            (VectorIndexKind.Hnsw, VectorQuantization.Bit) => Some("diskann(neighbor_quantizer=binary)"),
            (VectorIndexKind.Hnsw, VectorQuantization.Int8 or VectorQuantization.Float32 or VectorQuantization.HalfVec) => Some("diskann(neighbor_quantizer=int8)"),
            (VectorIndexKind.IvfFlat, VectorQuantization.Bit) => Some("rescore(quantizer=bit)"),
            (VectorIndexKind.IvfFlat, VectorQuantization.Int8) => Some("rescore(quantizer=int8)"),
            (VectorIndexKind.IvfFlat, VectorQuantization.Float32 or VectorQuantization.HalfVec) => Option<string>.None,
        };
}
