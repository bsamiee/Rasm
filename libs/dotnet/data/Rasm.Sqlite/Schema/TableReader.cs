using System.Globalization;
using LinqToDB;
using LinqToDB.Mapping;
using Rasm.Storage.Records;

namespace Rasm.Sqlite.Schema;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class TableReader(MappingSchema mapping, SqlDialect dialect, Option<string> vec0) : EntityReader<Fin<SqliteTable>> {
    private sealed record Definition<T>(
        Seq<SqliteObject> Parts, Seq<(ColumnDescriptor Column, SchemaSpec<T> Spec, string Text)> Clauses = default,
        Seq<SqliteForeignKey> ForeignKeys = default, Seq<SqliteIndex> Indexes = default, Option<SqliteLexical> Lexical = default, Option<SqliteVector> Vector = default)
        where T : class;

    private static readonly HashSet<string> s_reserved = ["rowid", "_rowid_", "oid"];
    private static readonly HashMap<string, string> s_configs = HashMap(("simple", "unicode61 remove_diacritics 2"), ("english", "porter unicode61 remove_diacritics 2"));
    private static readonly Seq<string> s_tokenizers = ["unicode61", "ascii", "porter", "trigram"];
    private static readonly HashMap<VectorMetric, string> s_distances = HashMap((VectorMetric.Cosine, "cosine"), (VectorMetric.L2, "l2"));

    private readonly DataOptions _options = new DataOptions().UseMappingSchema(mapping);

    // --- [TABLES]

    public override Fin<SqliteTable> Read<T>(Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements) {
        EntityDescriptor table = mapping.GetEntityDescriptor(typeof(T));
        Seq<ColumnDescriptor> keys = table.PrimaryKey;
        bool searched = specs.Exists(static spec => spec is SchemaSpec<T>.Bm25 or SchemaSpec<T>.Vector);
        return toSeq(table.Columns).Traverse(Declared).As().Bind(Prepared);

        Fin<SqliteTable> Prepared(Seq<(ColumnDescriptor Column, StrictType Type)> typed)
            => from unreserved in Fault.Unless(
                   !typed.IsEmpty
                       && typed.Map(static row => row.Column.ColumnName.IdentifierKey()).Distinct().Count == typed.Count
                       && typed.ForAll(static row => !s_reserved.Contains(row.Column.ColumnName.IdentifierKey())),
                   StorageReason.Invalid,
                   (typeof(T), s_reserved))
               from single in Fault.Unless(
                   specs.Filter(static spec => spec is SchemaSpec<T>.Bm25).Count <= 1 && specs.Filter(static spec => spec is SchemaSpec<T>.Vector).Count <= 1,
                   StorageReason.Invalid,
                   (typeof(T), specs))
               let alias = typed.Find(row => keys.Count is 1 && row.Column.IsPrimaryKey && row.Type is StrictType.Integer).Map(static row => row.Column)
               let rowId = alias.Map(static column => column.ColumnName).IfNone(searched ? "_rowid" : dialect.RowIdColumn)
               let unique = alias.IsNone && searched
               from valid in Fault.Unless(
                   typed.ForAll(row => !row.Column.IsIdentity || alias.Exists(key => key == row.Column))
                       && (!searched || alias.IsSome || !typed.Exists(row => string.Equals(row.Column.ColumnName.IdentifierKey(), rowId.IdentifierKey(), StringComparison.Ordinal))),
                   StorageReason.Invalid,
                   (Row: typeof(T), Keys: keys))
               from renamed in retirements
                   .Choose(static retirement => retirement is Retirement<T>.RenamedColumn { From: var former, To: var next } ? Some((Former: former, Next: next)) : None)
                   .Traverse(Renamed)
                   .As()
               from retyped in retirements
                   .Choose(static retirement => retirement is Retirement<T>.RetypedColumn { Column: var member } ? Some(member) : None)
                   .Traverse(member => table.Described(member))
                   .As()
               let types = toHashMap(typed)
               from lowered in specs.Traverse(spec => Parts(spec, table, rowId, types)).As()
               let clauses = lowered.Bind(static part => part.Clauses).ToLookup(static clause => clause.Column)
               select new SqliteTable(
                   table,
                   rowId,
                   (unique
                       ? Seq(new SqliteColumn(
                           SqliteObjectKind.RowId, table.Name.Name, rowId, $"{StrictType.Integer.Sql} PRIMARY KEY",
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

        Fin<(ColumnDescriptor Column, string Former)> Renamed((string Former, ColumnRef<T> Next) rename) => table.Described(rename.Next).Map(column => (Column: column, rename.Former));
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
        return new SqliteColumn(
            SqliteObjectKind.Column, owner, column.ColumnName, type.Sql + primary + string.Concat(clauses.Map(static clause => clause.Text)),
            generated ? None : Some(modification is SqliteChange.Rebuilt ? $"CAST({quoted} AS {type.Sql})" : quoted),
            former,
            (required, generated, filled) switch {
                (true, false, false) => SqliteChange.Refused,
                (false, _, false) when !column.IsPrimaryKey && !clauses.Exists(static clause => clause.Spec is SchemaSpec<T>.Stored) => SqliteChange.Altered,
                (_, _, _) => SqliteChange.Rebuilt,
            },
            modification,
            Required: required);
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
                        (IndexKind.BTree, _) => Fin.Succ(value: false),
                        (IndexKind.Unique, true) => true,
                        (IndexKind.Unique, false) or (IndexKind.UniqueNullsNotDistinct or IndexKind.Gin or IndexKind.Gist or IndexKind.Brin or IndexKind.Hash, _)
                            => Fault.Of(StorageReason.Unsupported, (table.ObjectType, spec)),
                    },
                    (members + included).Traverse(member => IndexedColumn(member, descending)).As(),
                    where.Traverse(filter => dialect.ToSql(mapping, _options, filter)).As())
                .Apply((_, unique, columns, condition) => new Definition<T>([], Indexes: [new SqliteIndex(index, unique, columns, condition)]))
                .As(),
            SchemaSpec<T>.Traffic or SchemaSpec<T>.Statistics or SchemaSpec<T>.Notices => new Definition<T>([]),
            SchemaSpec<T>.TemporalUnique or SchemaSpec<T>.Partitioned or SchemaSpec<T>.ForeignKey { Period.IsSome: true }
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
                .Apply((_, columns, tokenizer) => Lexical<T>(table.Name.Name, rowId, index, columns, tokenizer, dialect.Folded))
                .As(),
            SchemaSpec<T>.Vector { Name: var index, Column: var member, Dimensions: var dimensions, Metric: var metric, Kind: var kind, Quantization: var quantization } => (
                    from column in table.Described(member)
                    from type in types.Find(column).ToFin(Fault.Of(StorageReason.Invalid, (table.ObjectType, column.MemberName)))
                    from valid in Fault.Unless(type is StrictType.Blob && dimensions > 0, StorageReason.Invalid, (table.ObjectType, column.MemberName, type, dimensions))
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
            SchemaSpec<T>.Check { Name: var check, Condition: var condition } => dialect.ToSql(mapping, _options, condition)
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
                        action),
                ])),
        };

        Fin<(string Column, bool Descending)> IndexedColumn(ColumnRef<T> member, Seq<ColumnRef<T>> descending)
            => table.Described(member)
                .Map(column => (Column: column.ColumnName, Descending: descending.Exists(held => held == member)));

        Fin<(ColumnDescriptor Column, double Weight)> Weighted((ColumnRef<T> Column, double Weight) entry)
            => from column in table.Described(entry.Column)
               from type in types.Find(column).ToFin(Fault.Of(StorageReason.Invalid, (table.ObjectType, column.MemberName)))
               from valid in Fault.Unless(type is StrictType.Text, StorageReason.Invalid, (table.ObjectType, column.MemberName, type))
               select (Column: column, entry.Weight);
    }

    private static Fin<Seq<(string Local, string Remote)>> References<T>(EntityDescriptor table, EntityDescriptor target, Seq<(ColumnRef<T> From, string To)> pairs)
        where T : class
        => pairs.Traverse(pair => (table.Described(pair.From), target.Described(pair.To))
                .Apply(static (local, remote) => (Local: local.ColumnName, Remote: remote.ColumnName))
                .As())
            .As();

    private static Fin<Definition<T>> Clause<T>(SchemaSpec<T> spec, EntityDescriptor table, ColumnRef<T> member, string text) where T : class
        => table.Described(member).Map(column => new Definition<T>([], [(column, spec, text)]));

    private static Definition<T> Lexical<T>(string table, string rowId, string index, Seq<(ColumnDescriptor Column, double Weight)> columns, string tokenizer,
        Func<string, string> folded) where T : class {
        Seq<string> quoted = columns.Map(static entry => entry.Column.ColumnName.Quoted());
        string listed = string.Join(", ", quoted);
        string source = $"{index}_source";
        string Cells(string row) => string.Join(", ", quoted.Map(column => folded(row + column)));
        return new(
            new SqliteObject(
                SqliteObjectKind.View,
                table,
                source,
                $"CREATE VIEW {source.Quoted()}({rowId.Quoted()}, {listed}) AS SELECT {rowId.Quoted()}, {Cells("")} FROM {table.Quoted()}").Cons(new SqliteObject(
                    SqliteObjectKind.Lexical,
                    table,
                    index,
                    $"CREATE VIRTUAL TABLE {index.Quoted()} USING fts5({listed}, content={source.Quoted('\'')}, "
                    + $"content_rowid={rowId.Quoted('\'')}, tokenize={tokenizer.Quoted('\'')})")
                .Cons(Triggers(
                    table,
                    index,
                    quoted.Add(rowId.Quoted()),
                    $"INSERT INTO {index.Quoted()}(rowid, {listed}) "
                    + $"VALUES (new.{rowId.Quoted()}, {Cells("new.")})",
                    $"INSERT INTO {index.Quoted()}({index.Quoted()}, rowid, {listed}) "
                    + $"VALUES ('delete', old.{rowId.Quoted()}, {Cells("old.")})"))),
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

    private static Fin<Option<string>> Indexed(Option<VectorIndexKind> kind, Option<VectorQuantization> quantization, int dimensions) {
        VectorIndexKind method = kind.IfNone(VectorIndexKind.Flat);
        VectorQuantization preferred = (method, dimensions % 8, dimensions) switch {
            (VectorIndexKind.DiskAnn, 0, _) or (VectorIndexKind.Flat, 0, >= 256) => VectorQuantization.Bit,
            (VectorIndexKind.DiskAnn, _, _) => VectorQuantization.Int8,
            _ => VectorQuantization.Float32,
        };
        return (method, quantization.IfNone(preferred)) switch {
            (VectorIndexKind.DiskAnn or VectorIndexKind.Flat, VectorQuantization.Bit) when dimensions % 8 is not 0
                => Fault.Of(StorageReason.Invalid, (kind, quantization, dimensions)),
            (VectorIndexKind.DiskAnn, VectorQuantization.Bit) => Some("diskann(neighbor_quantizer=binary)"),
            (VectorIndexKind.DiskAnn, VectorQuantization.Int8) => Some("diskann(neighbor_quantizer=int8)"),
            (VectorIndexKind.Flat, VectorQuantization.Bit) => Some("rescore(quantizer=bit)"),
            (VectorIndexKind.Flat, VectorQuantization.Int8) => Some("rescore(quantizer=int8)"),
            (VectorIndexKind.Flat, VectorQuantization.Float32) => Option<string>.None,
            _ => Fault.Of(StorageReason.Unsupported, (kind, quantization)),
        };
    }
}
