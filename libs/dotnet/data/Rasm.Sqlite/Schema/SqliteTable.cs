using LinqToDB.Mapping;
using Rasm.Storage.Records;

namespace Rasm.Sqlite.Schema;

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
    Catalog,
    View,
}

internal enum SqliteChange {
    Altered,
    Rebuilt,
    Refused,
}

internal sealed record SqliteObject(SqliteObjectKind Kind, string Owner, string Name, string Sql) {
    internal bool IsAttached => Kind is SqliteObjectKind.View or SqliteObjectKind.Index or SqliteObjectKind.Lexical or SqliteObjectKind.Vector or SqliteObjectKind.Trigger;

    internal Option<(string Type, string Name)> CatalogKey => Kind switch {
        SqliteObjectKind.Table or SqliteObjectKind.Lexical or SqliteObjectKind.Vector => Some(("table", Name.IdentifierKey())),
        SqliteObjectKind.View => Some(("view", Name.IdentifierKey())),
        SqliteObjectKind.Index => Some(("index", Name.IdentifierKey())),
        SqliteObjectKind.Trigger => Some(("trigger", Name.IdentifierKey())),
        SqliteObjectKind.Catalog => Some((Owner, Name.IdentifierKey())),
        SqliteObjectKind.Column or SqliteObjectKind.NotNull or SqliteObjectKind.Check or SqliteObjectKind.RowId => None,
    };

    internal (SqliteObjectKind Space, string Owner, string Name) Identity
        => Kind switch {
            SqliteObjectKind.Catalog => (Kind, Owner.IdentifierKey(), Name.IdentifierKey()),
            SqliteObjectKind.RowId => (SqliteObjectKind.Column, Owner.IdentifierKey(), Name.IdentifierKey()),
            SqliteObjectKind.Column or SqliteObjectKind.NotNull or SqliteObjectKind.Check => (Kind, Owner.IdentifierKey(), Name.IdentifierKey()),
            SqliteObjectKind.Table or SqliteObjectKind.View or SqliteObjectKind.Index or SqliteObjectKind.Lexical or SqliteObjectKind.Vector or SqliteObjectKind.Trigger
                => (SqliteObjectKind.Table, "", Name.IdentifierKey()),
        };

    internal string Path => Identity.Owner.Length is 0 ? Name : $"{Owner}.{Name}";

    internal string Added
        => Kind switch {
            SqliteObjectKind.Table or SqliteObjectKind.View or SqliteObjectKind.Index or SqliteObjectKind.Lexical or SqliteObjectKind.Vector or SqliteObjectKind.Trigger => Sql,
            SqliteObjectKind.Column or SqliteObjectKind.RowId => $"ALTER TABLE {Owner.Quoted()} ADD COLUMN {Sql}",
            SqliteObjectKind.NotNull => $"ALTER TABLE {Owner.Quoted()} ALTER COLUMN {Name.Quoted()} SET NOT NULL",
            SqliteObjectKind.Check or SqliteObjectKind.Catalog => Sql,
        };

    internal string Dropped
        => Kind switch {
            SqliteObjectKind.Table or SqliteObjectKind.Lexical or SqliteObjectKind.Vector => $"DROP TABLE {Name.Quoted()}",
            SqliteObjectKind.View => $"DROP VIEW {Name.Quoted()}",
            SqliteObjectKind.Index => $"DROP INDEX {Name.Quoted()}",
            SqliteObjectKind.Trigger => $"DROP TRIGGER {Name.Quoted()}",
            SqliteObjectKind.Column or SqliteObjectKind.RowId => $"ALTER TABLE {Owner.Quoted()} DROP COLUMN {Name.Quoted()}",
            SqliteObjectKind.NotNull => $"ALTER TABLE {Owner.Quoted()} ALTER COLUMN {Name.Quoted()} DROP NOT NULL",
            SqliteObjectKind.Check or SqliteObjectKind.Catalog => "",
        };

    internal SqliteObject Reowned(string former, string next)
        => this with {
            Owner = string.Equals(Owner.IdentifierKey(), former.IdentifierKey(), StringComparison.Ordinal) ? next : Owner,
            Name = Kind is SqliteObjectKind.Table && string.Equals(Name.IdentifierKey(), former.IdentifierKey(), StringComparison.Ordinal) ? next : Name,
        };

    internal SqliteObject RekeyedColumn(string former, string next)
        => Kind is SqliteObjectKind.Column or SqliteObjectKind.NotNull && string.Equals(Name.IdentifierKey(), former.IdentifierKey(), StringComparison.Ordinal)
            ? this with { Name = next }
            : this;
}

internal sealed record SqliteForeignKey(string Name, Seq<string> LocalColumns, string TargetTable, Seq<string> RemoteColumns, DeleteAction OnDelete) {
    internal string Format(Func<string, string> tableName, Func<string, string, string> columnName, string ownerTable) {
        string action = OnDelete switch {
            DeleteAction.NoAction => "NO ACTION",
            DeleteAction.Restrict => "RESTRICT",
            DeleteAction.Cascade => "CASCADE",
            DeleteAction.SetNull => "SET NULL",
        };
        return $"CONSTRAINT {Name.Quoted()} FOREIGN KEY ({string.Join(", ", LocalColumns.Map(col => columnName(ownerTable, col).Quoted()))}) "
            + $"REFERENCES {tableName(TargetTable).Quoted()}({string.Join(", ", RemoteColumns.Map(col => columnName(TargetTable, col).Quoted()))}) ON DELETE {action}";
    }
}

internal sealed record SqliteIndex(string Name, bool Unique, Seq<(string Column, bool Descending)> Columns, Option<string> WhereSql) {
    internal string Format(string tableName, Func<string, string> columnName)
        => $"{(Unique ? "CREATE UNIQUE INDEX" : "CREATE INDEX")} {Name.Quoted()} ON {tableName.Quoted()}"
            + $"({string.Join(", ", Columns.Map(col => col.Descending ? $"{columnName(col.Column).Quoted()} DESC" : columnName(col.Column).Quoted()))})"
            + $"{string.Concat(WhereSql.Map(static text => $" WHERE {text}").ToSeq())}";
}

internal sealed record SqliteColumn(SqliteObjectKind Kind, string Owner, string Name, string Clauses, Option<string> Source, Option<string> Former,
    SqliteChange Arrival, SqliteChange Modification, bool Required = false) {
    internal SqliteObject Declaration => new(Kind, Owner, Name, DeclarationFor(Name));

    internal Option<SqliteObject> Constraint => Required ? Some(new SqliteObject(SqliteObjectKind.NotNull, Owner, Name, "NOT NULL")) : None;

    internal string Definition => Required ? $"{DeclarationFor(Name)} NOT NULL" : DeclarationFor(Name);

    internal string DeclarationFor(string columnName) => $"{columnName.Quoted()} {Clauses}";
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
        .. Indexes.Map(index => new SqliteObject(SqliteObjectKind.Index, Descriptor.Name.Name, index.Name, index.Format(Descriptor.Name.Name, s_identityTable))),
        .. Parts,
    ];

    internal Seq<(string Name, string Sql)> Refills(bool hasVec0)
        => Lexical.Map(static lexical => (lexical.Name, Sql: lexical.Command("rebuild"))).ToSeq()
            + (hasVec0 ? Vector.ToSeq().Bind(vector => vector.Refill(Descriptor.Name.Name, RowId).Map(sql => (vector.Name, Sql: sql))) : []);

    internal Option<SqliteColumn> Column(string name) => Columns.Find(column => string.Equals(column.Name, name, StringComparison.Ordinal));

    internal Fin<ColumnDescriptor> BlobColumn<TRow>(ColumnRef<TRow> column, bool writable) where TRow : class
        => from descriptor in Descriptor.Described(column)
           from type in SqliteStorage.Declared(descriptor)
           from valid in Fault.Unless(
               type is StrictType.Blob && (!writable || (!descriptor.SkipOnUpdate && !Vector.Exists(index => index.Column == descriptor))),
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
            SqliteObjectKind.RowId or SqliteObjectKind.NotNull or SqliteObjectKind.Check or SqliteObjectKind.View
                or SqliteObjectKind.Lexical or SqliteObjectKind.Vector or SqliteObjectKind.Trigger or SqliteObjectKind.Catalog => declared.Sql,
        };
    }

    internal SqliteChange Change(SqliteObject row, Option<SqliteObject> previous)
        => row.Kind switch {
            SqliteObjectKind.RowId when previous.Exists(static prior => prior.Kind is SqliteObjectKind.Column) => SqliteChange.Refused,
            SqliteObjectKind.Table or SqliteObjectKind.RowId or SqliteObjectKind.Check => SqliteChange.Rebuilt,
            SqliteObjectKind.Column => Column(row.Name).Match(
                Some: column => previous.IsSome ? column.Modification : column.Arrival,
                None: () => Dropped.Contains(row.Name) ? SqliteChange.Altered : SqliteChange.Refused),
            SqliteObjectKind.View or SqliteObjectKind.Index or SqliteObjectKind.Lexical or SqliteObjectKind.Vector or SqliteObjectKind.Trigger or SqliteObjectKind.NotNull
                => SqliteChange.Altered,
            SqliteObjectKind.Catalog => SqliteChange.Refused,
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
            .Filter(column => held.Contains(column.Name.IdentifierKey()))
            .Choose(static column => column.Source.Map(source => (Column: column.Name.Quoted(), Source: source)));
        string targetRowId = RowId.Quoted();
        Seq<(string Column, string Source)> transfer = copied.Exists(copy => string.Equals(copy.Column, targetRowId, StringComparison.Ordinal))
            ? copied
            : (Column: targetRowId, Source: "rowid").Cons(copied);
        return [
            Created(staged),
            .. toSeq(Descriptor.Columns).Exists(static column => column.IsIdentity)
                ? Seq($"INSERT INTO sqlite_sequence(name, seq) SELECT {staged.Quoted('\'')}, seq FROM sqlite_sequence WHERE name = {table.Quoted('\'')}")
                : [],
            $"INSERT INTO {staged.Quoted()}({string.Join(", ", transfer.Map(static copy => copy.Column))}) "
                + $"SELECT {string.Join(", ", transfer.Map(static copy => copy.Source))} FROM {table.Quoted()}",
            $"DROP TABLE {table.Quoted()}",
            $"ALTER TABLE {staged.Quoted()} RENAME TO {table.Quoted()}",
        ];
    }
}
