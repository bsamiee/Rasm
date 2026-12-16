using System.Collections;
using System.Collections.Generic;
using System.Data.Common;
using System.Globalization;
using System.Text;
using JasperFx;
using LinqToDB;
using LinqToDB.Data;
using LinqToDB.DataProvider;
using LinqToDB.DataProvider.PostgreSQL;
using LinqToDB.Internal.DataProvider.PostgreSQL;
using LinqToDB.Internal.SqlProvider;
using LinqToDB.Internal.SqlQuery;
using LinqToDB.Mapping;
using NodaTime;
using Npgsql;
using Rasm.Data.Documents;
using Rasm.Data.Records;
using Rasm.Traversals;
using Weasel.Core;
using Weasel.Core.Migrations;
using Weasel.Core.Partitioning;
using Weasel.Postgresql;
using Weasel.Postgresql.Functions;
using Weasel.Postgresql.Tables;
using Weasel.Postgresql.Tables.Partitioning;

namespace Rasm.Data.Server.Postgres;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Clause(DbObjectName Identifier, string Query) : ISchemaObject {
    private Seq<string> Sql { get; init; }

    internal bool Rewrites { get; private init; }

    internal Option<string> Hazard { get; private init; }

    internal static Clause Unless(DbObjectName name, string settled, Seq<string> sql, string rewrites = "false", string hazard = "NULL")
        => new(name, $"SELECT {Listed(sql)}, {rewrites}, {hazard}::text WHERE ({settled}) IS NOT TRUE");

    internal static string Literal(string value) => $"'{SchemaUtils.EscapeLiteral(value)}'";

    internal static string Regclass(string qualified) => $"to_regclass({Literal(qualified)})";

    internal static string Listed(Seq<string> values) => $"ARRAY[{string.Join(", ", values.Map(Literal))}]::text[]";

    public void ConfigureQueryCommand(Weasel.Core.DbCommandBuilder builder) => builder.Append($"{Query};");

    public async Task<ISchemaObjectDelta> CreateDeltaAsync(DbDataReader reader, CancellationToken ct = default)
        => await reader.ReadAsync(ct).ConfigureAwait(false)
            ? new SchemaObjectDelta(
                this with {
                    Sql = toSeq(await reader.GetFieldValueAsync<string[]>(0, ct).ConfigureAwait(false)),
                    Rewrites = await reader.GetFieldValueAsync<bool>(1, ct).ConfigureAwait(false),
                    Hazard = await reader.IsDBNullAsync(2, ct).ConfigureAwait(false) ? None : Some(await reader.GetFieldValueAsync<string>(2, ct).ConfigureAwait(false)),
                },
                SchemaPatchDifference.Update)
            : new SchemaObjectDelta(this, SchemaPatchDifference.None);

    public void WriteCreateStatement(Migrator migrator, TextWriter writer)
        => Sql.Iter(sql => writer.WriteLine($"{IndexDefinition.IndexCreationBeginComment}\n{sql};\n{IndexDefinition.IndexCreationEndComment}"));

    public void WriteDropStatement(Migrator rules, TextWriter writer) => writer.WriteLine();

    public IEnumerable<DbObjectName> AllNames() => [Identifier];
}

internal sealed record Part {
    internal Action<Table> Shape { get; init; } = static _ => { };

    internal Seq<string> Extensions { get; init; }

    internal Seq<Clause> Clauses { get; init; }

    internal Seq<Clause> References { get; init; }

    internal Option<(string Column, RollingWindowPolicy Policy)> Window { get; init; }
}

internal sealed record Declared(Table Table, Seq<Clause> Retired, Seq<Part> Parts, Set<string> Named, Func<Seq<bool>, Fin<Declared>> Before,
    Func<Instant, (Seq<Clause> Ahead, Seq<string> Aged)> Periods);

internal sealed record Chore(string Subject, long Count, string Statement);

internal sealed record Finding(string Subject, string Reason, string? Remedy);

file sealed record Recorded(string Catalog, string Table, string Name, string Dropped, Func<PostgresqlObjectName, string, string> Named) {
    internal static Recorded Index { get; } = new(
        "pg_class",
        "indrelid",
        "relname",
        "format('DROP INDEX %s%s', CASE relkind WHEN 'i' THEN 'CONCURRENTLY ' ELSE '' END, indexrelid::regclass)",
        static (table, name) => $"INDEX {PostgresSources.Quote(table.Schema)}.{name}") {
        From = "pg_class JOIN pg_index ON indexrelid = pg_class.oid",
        Ready = "indisvalid",
        Ours = "(NOT indisvalid OR obj_description(oid, 'pg_class') ~ '^(UNIQUE )?INDEX USING ') AND NOT EXISTS (SELECT 1 FROM pg_stat_progress_create_index WHERE index_relid = oid)",
    };
    internal static Recorded Constraint { get; } = new(
        "pg_constraint",
        "conrelid",
        "conname",
        "format('ALTER TABLE %s DROP CONSTRAINT %I', conrelid::regclass, conname)",
        static (table, name) => $"CONSTRAINT {name} ON {table}") { Ready = "convalidated" };
    internal static Recorded Trigger { get; } = new(
        "pg_trigger",
        "tgrelid",
        "tgname",
        "format('DROP TRIGGER %I ON %s', tgname, tgrelid::regclass)",
        static (table, name) => $"TRIGGER {name} ON {table}");
    internal static Recorded Statistics { get; } = new(
        "pg_statistic_ext",
        "stxrelid",
        "stxname",
        "format('DROP STATISTICS %s.%I', stxnamespace::regnamespace, stxname)",
        static (table, name) => $"STATISTICS {PostgresSources.Quote(table.Schema)}.{name}");

    internal static Seq<Recorded> All { get; } = [Index, Constraint, Trigger, Statistics];

    internal string From { get; init; } = Catalog;

    internal string Ready { get; init; } = "true";

    internal string Ours { get; init; } = $"obj_description(oid, '{Catalog}') IS NOT NULL";
}

file sealed record TimeWindow(string Column) : IPartitionStrategy {
    public string[] Columns => [Column];

    public void WritePartitionBy(TextWriter writer) => writer.WriteLine($") PARTITION BY RANGE ({PostgresSources.Quote(Column)});");

    public void WriteCreateStatement(TextWriter writer, Table parent) => writer.WriteDefaultPartition(parent);

    public PartitionDelta CreateDelta(Table parent, IPartitionStrategy actual, out IPartition[] missing) {
        missing = [];
        return actual is RangePartitioning { Columns: [var column] } && string.Equals(column, Column, StringComparison.Ordinal) ? PartitionDelta.None : PartitionDelta.Rebuild;
    }

    public IEnumerable<string> PartitionTableNames(Table parent) => [$"{parent.Identifier.Name}_default"];
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class ConditionProvider() : PostgreSQLDataProvider("PostgreSQL.Condition", PostgreSQLVersion.v19) {
    public override ISqlBuilder CreateSqlBuilder(MappingSchema mappingSchema, DataOptions dataOptions)
        => new ConditionBuilder(this, mappingSchema, dataOptions, GetSqlOptimizer(dataOptions), SqlProviderFlags);
}

file sealed class ConditionBuilder(IDataProvider provider, MappingSchema mapping, DataOptions options, ISqlOptimizer optimizer, SqlProviderFlags flags)
    : PostgreSQLSqlBuilder(provider, mapping, options, optimizer, flags) {
    protected override bool BuildFieldTableAlias(SqlField field) => false;

    protected override void BuildSelectQuery(SqlSelectStatement selectStatement) => BuildSearchCondition(selectStatement.SelectQuery.Where.SearchCondition, wrapCondition: false);
}

file sealed class TableReader(PostgresSources sources) : EntityReader<Fin<Declared>> {
    public override Fin<Declared> Read<T>(Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements)
        => new SpecReader<T>(sources, sources.Mapping.GetEntityDescriptor(typeof(T)), specs, retirements).Read();
}

file sealed class SpecReader<T>(PostgresSources sources, EntityDescriptor entity, Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements) where T : class {
    private static readonly ConditionProvider s_conditions = new();

    private readonly PostgresqlObjectName _name = PostgresSources.Named(entity);
    private readonly Seq<Retirement<T>> _retirements = toSeq(retirements.OrderBy(static retirement => retirement is not Retirement<T>.RenamedTable)).Strict();
    private readonly Set<string> _virtual = toSet(specs.Choose(static spec => spec is SchemaSpec<T>.Computed { Column.MemberName: var member } ? Some(member) : None));
    private readonly bool _partitioned = specs.Exists(static spec => spec is SchemaSpec<T>.Partitioned);

    internal Fin<Declared> Read(Seq<Retirement<T>> pending = default)
        => (toSeq(entity.Columns).Filter(column => !_virtual.Contains(column.MemberName)).Traverse(column => Typed(column).Map(type => (Column: column, Type: type))).As(),
                specs.Traverse(Lowered).As().Map(static parts => parts.Bind(identity)),
                _retirements.Traverse(Retired).As())
            .Apply((columns, parts, retired) => Assembled(columns, parts, retired, pending))
            .As();

    private Declared Assembled(Seq<(ColumnDescriptor Column, string Type)> columns, Seq<Part> parts, Seq<Clause> retired, Seq<Retirement<T>> pending) {
        HashMap<string, string> renamed = toHashMap(pending.Choose(retirement => retirement is Retirement<T>.RenamedColumn { From: var from, To.MemberName: var member }
            ? Optional(entity[member]).Map(column => (column.ColumnName, from))
            : None));
        Table table = new(pending
            .Choose(static retirement => retirement is Retirement<T>.RenamedTable { From: var from } ? Some(from) : None)
            .Head
            .Map(Sibling)
            .IfNone(_name)) { AddOnlyMigrations = true, PreserveIdentifierCase = true };
        _ = columns.Iter(row => table.AddColumn(new TableColumn(renamed.Find(row.Column.ColumnName).IfNone(row.Column.ColumnName), row.Type, preserveCase: true) {
            AllowNulls = row.Column.CanBeNull,
        }));
        Seq<string> keys = entity.PrimaryKey.Map(key => renamed.Find(key.ColumnName).IfNone(key.ColumnName));
        _ = keys.Iter(key => table.ModifyColumn(key).AsPrimaryKey());
        table.SetPrimaryKeyOrder(keys);
        _ = parts.Iter(part => part.Shape(table));
        Seq<string> written = columns.Filter(column => !specs.Exists(spec => spec is SchemaSpec<T>.Stored { Column.MemberName: var member } && string.Equals(member, column.Column.MemberName, StringComparison.Ordinal)))
            .Map(static row => row.Column.ColumnName);
        PostgresqlObjectName former = Sibling($"{_name.Name}_former");
        Set<string> named = toSet(specs.Map(static spec => spec.Name)
            + parts.Bind(static part => part.Clauses + part.References).Map(static clause => clause.Identifier.Name)
            + _virtual.ToSeq().Choose(member => Optional(entity[member])).Map(static column => column.ColumnName)
            + _retirements.Choose(retirement => retirement switch {
                Retirement<T>.RenamedColumn { From: var from } => Some(from),
                Retirement<T>.DroppedColumn { Column: var name } => Some(name),
                Retirement<T>.RetypedColumn { Column.MemberName: var member } => Optional(entity[member]).Map(static column => column.ColumnName),
                Retirement<T>.RenamedTable => None,
            }));
        return new Declared(
            table,
            retired.Add(Clause.Unless(
                _name,
                $"NOT EXISTS (SELECT 1 FROM pg_class WHERE oid = {Oid} AND relkind = '{(_partitioned ? 'r' : 'p')}')",
                [$"ALTER TABLE {_name} RENAME TO {PostgresSources.Quote(former.Name)}", $"ALTER TABLE {former} DROP CONSTRAINT IF EXISTS {PostgresSources.Quote(table.PrimaryKeyName)} CASCADE"],
                "true")),
            new Part {
                Clauses = [new(_name, $"""
                    SELECT ARRAY[format('INSERT INTO {_name} (%1$s) SELECT %1$s FROM {former}; DROP TABLE {former} CASCADE', string_agg(quote_ident(attname), ', '))], true, NULL::text
                    FROM pg_attribute WHERE attrelid = {Located(former.Name)} AND attname = ANY({Clause.Listed(written)}) HAVING count(*) > 0
                    """)],
            }
                .Cons(parts)
                .Add(new Part {
                    Clauses = Stray(named).Cons(columns.Filter(static row => !row.Column.IsPrimaryKey).Map(row => Required(row.Column))
                        + columns.Filter(static row => row.Column.IsIdentity).Map(row => Numbered(row.Column))
                        + columns
                            .Filter(row => entity.ObjectType.Assembly == typeof(SqlInterpreter).Assembly && row.Column.GetDbDataType(completeDataType: true).DataType is DataType.Text)
                            .Map(row => Altered(Has(row.Column.ColumnName, "attcollation = '\"C\"'::regcollation"), [$"ALTER COLUMN {Quoted(row.Column)} TYPE text COLLATE \"C\""], $"{Oid} IS NOT NULL"))),
                }),
            named,
            flags => Read(_retirements.Zip(flags).Filter(static pair => pair.Second).Map(static pair => pair.First)),
            at => parts.Choose(static part => part.Window).Head.Match(
                Some: window => (
                    toSeq(window.Policy.Window(at.ToDateTimeOffset())).Map(period => Windowed(table, written, window.Column, period)),
                    Aged(window.Column, window.Policy.RetentionFloor(at.ToDateTimeOffset()).FormatSqlValue())),
                None: static () => ([], [])));
    }

    // --- [SPECS]

    private Fin<Seq<Part>> Lowered(SchemaSpec<T> spec)
        => spec switch {
            SchemaSpec<T>.Index { Name: var name, Kind: var kind, Columns: var columns, Where: var where, Descending: var descending, Include: var included } => (
                    Indexable(columns),
                    Indexable(descending),
                    Indexable(included),
                    where.Traverse(Condition).As())
                .Apply((held, reversed, covered, predicate) => Seq(Indexed(
                    name,
                    $"{kind switch {
                        IndexKind.BTree or IndexKind.Unique or IndexKind.UniqueNullsNotDistinct => "btree",
                        IndexKind.Gin => "gin",
                        IndexKind.Gist => "gist",
                        IndexKind.Brin => "brin",
                        IndexKind.Hash => "hash",
                    }} ({Names(held, reversed)})"
                        + (covered.IsEmpty ? "" : $" INCLUDE ({PostgresSources.Listed(covered)})")
                        + (kind is IndexKind.UniqueNullsNotDistinct ? " NULLS NOT DISTINCT" : "")
                        + predicate.Map(static stated => $" WHERE ({stated})").IfNone(""),
                    unique: kind is IndexKind.Unique or IndexKind.UniqueNullsNotDistinct) with {
                    Extensions = kind is IndexKind.Gist ? ["btree_gist"] : [],
                }))
                .As(),
            SchemaSpec<T>.Statistics { Name: var name, Columns: var columns } => (Fault.Unless(columns.Count >= 2, DataReason.Invalid, (entity.TableName, Statistics: name)), Indexable(columns))
                .Apply((_, held) => Seq(new Part {
                    Clauses = [Commented(Recorded.Statistics, name, $"ON {PostgresSources.Listed(held)}", [
                        $"DROP STATISTICS IF EXISTS {Sibling(name)}",
                        $"CREATE STATISTICS {Sibling(name)} ON {PostgresSources.Listed(held)} FROM {_name}",
                        $"ANALYZE {_name}",
                    ])],
                }))
                .As(),
            SchemaSpec<T>.Traffic { Workload: var workload } => Seq(new Part {
                Shape = workload switch {
                    Workload.Hot => static table => ignore(table.WithFillFactor(70).WithAutovacuum(vacuumThreshold: 1000, vacuumScaleFactor: 0d)),
                    Workload.AppendOnly => static table => ignore(table.WithAutovacuum(insertThreshold: 100_000, insertScaleFactor: 0d)),
                },
            }),
            SchemaSpec<T>.Notices { Channel: var channel, Of: var watched } => (
                    channel.Match(static name => Clause.Literal(name), by => Column(by).Map(static column => $"changed.{Quoted(column)}")),
                    watched.Traverse(Column).As(),
                    entity.PrimaryKey.Last.ToFin(Fault.Of(DataReason.Invalid, (entity.TableName, Spec: spec.Name))))
                .Apply((raised, held, key) => Seq(new Part { Clauses = Raised($"SELECT {raised}::text, changed.{Quoted(key)}::text FROM changed", held) }))
                .As(),
            SchemaSpec<T>.Partitioned { Column: var member, Period: var period, Ahead: var ahead, Keep: var keep } =>
                from column in Column(member)
                from size in period switch {
                    PeriodUnits.Hours => Fin.Succ(PartitionPeriod.Hour),
                    PeriodUnits.Days => PartitionPeriod.Day,
                    PeriodUnits.Weeks => PartitionPeriod.Week,
                    PeriodUnits.Months => PartitionPeriod.Month,
                    PeriodUnits.Years => PartitionPeriod.Year,
                    _ => Fault.Of(DataReason.Invalid, (entity.TableName, Period: period)),
                }
                from bounded in Fault.Unless(ahead >= 0 && keep >= 0, DataReason.Invalid, (entity.TableName, Ahead: ahead, Keep: keep))
                from fitting in Fault.Unless(
                    column.IsPrimaryKey && !specs.Exists(other => other is SchemaSpec<T>.Bm25 or SchemaSpec<T>.Vector
                        || (other is SchemaSpec<T>.Index { Kind: IndexKind.Unique or IndexKind.UniqueNullsNotDistinct, Columns: var unique } && !unique.Exists(held => held == member))),
                    DataReason.Unsupported,
                    (entity.TableName, Partitioned: member.MemberName))
                select Seq(new Part {
                    Shape = table => table.Partitioning = new TimeWindow(column.ColumnName),
                    Window = Some((column.ColumnName, new RollingWindowPolicy(size, ahead, keep))),
                }),
            SchemaSpec<T>.Bm25 { Name: var name, Columns: var columns, Config: var config } => Indexable(columns.Map(static column => column.Column))
                .Map(held => held.Map(column => Indexed(PostgresSchema.IndexName(name, column), $"bm25 ({Quoted(column)}) WITH (text_config = {Clause.Literal(config)})") with { Extensions = ["pg_textsearch"] })),
            SchemaSpec<T>.Vector { Name: var name, Column: var column, Kind: var kind } vector => (Indexable([column]), PostgresSchema.OperatorClass(vector))
                .Apply((held, operators) => Seq(Indexed(
                        name,
                        $"{kind switch {
                            VectorIndexKind.Hnsw => "hnsw",
                            VectorIndexKind.IvfFlat => "ivfflat",
                        }} ({PostgresSchema.Masked(vector, Quoted(held[0]))} {operators})",
                        lists: kind is VectorIndexKind.IvfFlat ? Some(PostgresSchema.Lists(Oid)) : None) with {
                    Extensions = ["vector"],
                }))
                .As(),
            SchemaSpec<T>.Check { Name: var name, Condition: var condition } => Condition(condition).Map(expression => Seq(new Part { Clauses = [Validated(name, $"CHECK ({expression})")] })),
            SchemaSpec<T>.ForeignKey { Name: var name, Target: var target, Columns: var columns, OnDelete: var action, Period: var period } =>
                from held in Indexable(columns.Map(static pair => pair.From))
                from spanned in period.Traverse(pair => Column(pair.From)).As()
                let other = sources.Mapping.GetEntityDescriptor(target)
                from linked in (columns.Map(static pair => pair.To) + period.Map(static pair => pair.To).ToSeq())
                    .Traverse(other.Described)
                    .As()
                from allowed in Fault.Unless(period.IsNone || action is DeleteAction.NoAction, DataReason.Invalid, (Key: name, Period: period, OnDelete: action))
                let indexed = specs.Exists(declared => declared is SchemaSpec<T>.Index { Kind: IndexKind.BTree or IndexKind.Unique or IndexKind.UniqueNullsNotDistinct, Where.IsNone: true, Columns: var leading }
                    && leading.Take(held.Count).Map(static column => column.MemberName) == held.Map(static column => column.MemberName))
                let local = string.Join(", PERIOD ", PostgresSources.Listed(held).Cons(spanned.Map(Quoted).ToSeq()))
                let remote = string.Join(", PERIOD ", PostgresSources.Listed(linked.Take(held.Count)).Cons(linked.Skip(held.Count).Map(Quoted)))
                let key = new Part {
                    References = [Validated(name, $"FOREIGN KEY ({local}) REFERENCES {PostgresSources.Named(other)} ({remote}) ON DELETE {action switch {
                        DeleteAction.NoAction => "NO ACTION",
                        DeleteAction.Restrict => "RESTRICT",
                        DeleteAction.Cascade => "CASCADE",
                        DeleteAction.SetNull => "SET NULL",
                    }}")],
                }
                select indexed ? Seq(key) : Seq(key, Indexed($"ix_{name}", $"btree ({Names(held)})")),
            SchemaSpec<T>.TemporalUnique { Name: var name, Keys: var keys, Period: var period } => Indexable(keys.Add(period))
                .Map(held => $"UNIQUE ({PostgresSources.Listed(held)} WITHOUT OVERLAPS)")
                .Map(rule => Seq(new Part { Extensions = ["btree_gist"], Clauses = [Constrained(name, rule, $"ADD CONSTRAINT {PostgresSources.Quote(name)} {rule}")] })),
            SchemaSpec<T>.Default { Column: var member, Expression: var expression } => Column(member).Map(column => Seq(new Part {
                Shape = table => table.ModifyColumn(column.ColumnName).DefaultValueByExpression(expression),
                Clauses = [Expressed(column, expression, $"SET DEFAULT {expression}",
                    $"""
                    {Oid} IS NOT NULL AND NOT {Has(column.ColumnName)} AND EXISTS (
                        SELECT 1 FROM pg_proc WHERE provolatile = 'v' AND proname ~ '^\w+$' AND {Clause.Literal(expression)} ~* ('\m' || proname || '\s*\('))
                    """)],
            })),
            SchemaSpec<T>.Stored { Column: var member, Expression: var expression } => Column(member)
                .Map(column => Seq(new Part { Shape = table => table.ModifyColumn(column.ColumnName).GeneratedAs(expression) })),
            SchemaSpec<T>.Computed { Column: var member, Expression: var expression } =>
                from column in Column(member)
                from type in Typed(column)
                select Seq(new Part {
                    Clauses = [
                        Altered(Has(column.ColumnName), [$"ADD COLUMN {Quoted(column)} {type} GENERATED ALWAYS AS ({expression}) VIRTUAL"]),
                        Expressed(column, expression, $"SET EXPRESSION AS ({expression})"),
                    ],
                }),
        };

    private Fin<Clause> Retired(Retirement<T> retirement)
        => retirement switch {
            Retirement<T>.RenamedTable { From: var from } => Clause.Unless(_name, $"{Located(from)} IS NULL", [$"ALTER TABLE {Sibling(from)} RENAME TO {PostgresSources.Quote(_name.Name)}"]),
            Retirement<T>.RenamedColumn { From: var from, To: var to } => Column(to)
                .Map(column => Altered($"NOT {Has(from)}", [$"RENAME COLUMN {PostgresSources.Quote(from)} TO {Quoted(column)}"])),
            Retirement<T>.DroppedColumn { Column: var name } => Altered($"NOT {Has(name)}", [$"DROP COLUMN {PostgresSources.Quote(name)}"]),
            Retirement<T>.RetypedColumn { Column: var member } =>
                from column in Column(member)
                from type in Typed(column)
                let target = Clause.Literal(type)
                select Altered(
                    $"NOT {Has(column.ColumnName, $"(atttypid, atttypmod) <> (to_regtype({target}), to_regtypemod({target}))")}",
                    [$"ALTER COLUMN {Quoted(column)} TYPE {type} USING {Quoted(column)}::{type}"],
                    "true"),
        };

    // --- [PARTITIONS]

    private Clause Windowed(Table table, Seq<string> columns, string column, TimeWindowPartition period) {
        PostgresqlObjectName partition = Sibling($"{_name.Name}_{period.Suffix}");
        (string listed, string from, string to) = (string.Join(", ", columns.Map(PostgresSources.Quote)), period.From.FormatSqlValue(), period.To.FormatSqlValue());
        string storage = string.Join(", ", toSeq(table.StorageParameters.Cast<DictionaryEntry>()).Map(static entry => string.Create(CultureInfo.InvariantCulture, $"{entry.Key} = {entry.Value}")));
        return Clause.Unless(partition, $"{Located(partition.Name)} IS NOT NULL", [
            $"""
            CREATE TABLE {partition} (LIKE {_name} INCLUDING DEFAULTS INCLUDING CONSTRAINTS INCLUDING GENERATED INCLUDING STORAGE){(storage is "" ? "" : $" WITH ({storage})")};
            WITH moved AS (DELETE FROM {Sibling($"{_name.Name}_default")} WHERE {PostgresSources.Quote(column)} >= {from} AND {PostgresSources.Quote(column)} < {to} RETURNING {listed})
            INSERT INTO {partition} ({listed}) SELECT {listed} FROM moved;
            ALTER TABLE {_name} ATTACH PARTITION {partition} FOR VALUES FROM ({from}) TO ({to})
            """,
        ]);
    }

    private Seq<string> Aged(string column, string floor) {
        string overflow = $"{Sibling($"{_name.Name}_default")}";
        return [
            $"""
            SELECT inhrelid::regclass::text, greatest(reltuples, pg_stat_get_live_tuples(inhrelid), 0)::bigint, format('DROP TABLE %s', inhrelid::regclass)
            FROM pg_inherits JOIN pg_class ON oid = inhrelid
            WHERE inhparent = {Oid} AND substring(pg_get_expr(relpartbound, inhrelid) FROM 'TO \(''([^'']+)''\)')::timestamptz <= {floor}
            """,
            $"""
            SELECT {Clause.Literal(overflow)}, count(*), {Clause.Literal($"DELETE FROM {overflow} WHERE {PostgresSources.Quote(column)} < {floor}")}
            FROM {overflow} WHERE {PostgresSources.Quote(column)} < {floor} HAVING count(*) > 0
            """,
        ];
    }

    // --- [CLAUSES]

    private PostgresqlObjectName Sibling(string name) => new(_name.Schema, name, SchemaUtils.IdentifierUsage.General);

    private string Oid
        => $"COALESCE({string.Join(", ", _name.Name
            .Cons(retirements.Choose(static retirement => retirement is Retirement<T>.RenamedTable { From: var from } ? Some(from) : None))
            .Map(Located))})";

    private string Located(string table) => Clause.Regclass(PostgresSources.Qualified(entity, table));

    private static string Quoted(ColumnDescriptor column) => PostgresSources.Quote(column.ColumnName);

    private string Has(string column, string condition = "true")
        => $"EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = {Oid} AND attname = {Clause.Literal(column)} AND NOT attisdropped AND {condition})";

    private Clause Altered(string settled, Seq<string> actions, string rewrites = "false", string hazard = "NULL")
        => Clause.Unless(_name, settled, actions.Map(action => $"ALTER TABLE {_name} {action}"), rewrites, hazard);

    private Clause Expressed(ColumnDescriptor column, string expression, string action, string rewrites = "false")
        => Clause.Unless(
            _name,
            Has(column.ColumnName, $"col_description(attrelid, attnum) = {Clause.Literal(expression)}"),
            [$"ALTER TABLE {_name} ALTER COLUMN {Quoted(column)} {action}", $"COMMENT ON COLUMN {_name}.{Quoted(column)} IS {Clause.Literal(expression)}"],
            rewrites);

    private Clause Numbered(ColumnDescriptor column)
        => Clause.Unless(_name, Has(column.ColumnName, "attidentity <> ''"), [
            $"ALTER TABLE {_name} ALTER COLUMN {Quoted(column)} ADD GENERATED BY DEFAULT AS IDENTITY",
            $"SELECT setval(pg_get_serial_sequence({Clause.Literal($"{_name}")}, {Clause.Literal(column.ColumnName)}), max({Quoted(column)})) FROM {_name} HAVING max({Quoted(column)}) > 0",
        ]);

    private Clause Required(ColumnDescriptor column) {
        string constraint = PostgresSources.Quote($"{entity.TableName}_{column.ColumnName}_not_null");
        string literal = SchemaUtils.EscapeLiteral(column.ColumnName);
        return Altered(
            column.CanBeNull ? $"NOT {Has(column.ColumnName, "attnotnull")}" : Has(column.ColumnName, "attnotnull"),
            column.CanBeNull
                ? [$"ALTER COLUMN {Quoted(column)} DROP NOT NULL"]
                : [$"ADD CONSTRAINT {constraint} NOT NULL {Quoted(column)} NOT VALID", $"VALIDATE CONSTRAINT {constraint}"],
            hazard: column.CanBeNull || specs.Exists(spec => spec is SchemaSpec<T>.Default { Column.MemberName: var member } && string.Equals(member, column.MemberName, StringComparison.Ordinal))
                ? "NULL"
                : $"""
                    CASE WHEN {Oid} IS NULL THEN NULL WHEN (xpath('/row/held/text()', query_to_xml(format(
                        'SELECT EXISTS (SELECT 1 FROM %s WHERE %s) AS held', {Oid}, CASE WHEN {Has(column.ColumnName)} THEN format('%I IS NULL', '{literal}') ELSE 'true' END),
                        false, true, '')))[1]::text = 'true' THEN 'required column {literal} holds no value on existing rows' END
                    """);
    }

    private Clause Commented(Recorded kind, string name, string declared, Seq<string> sql, string rewrites = "false")
        => Clause.Unless(
            Sibling(name),
            $"""
            EXISTS (SELECT 1 FROM {kind.From} WHERE {kind.Table} = {Oid} AND {kind.Name} = {Clause.Literal(name)} AND {kind.Ready}
                AND obj_description({kind.Catalog}.oid, '{kind.Catalog}') = {Clause.Literal(declared)})
            """,
            sql.Add($"COMMENT ON {kind.Named(_name, PostgresSources.Quote(name))} IS {Clause.Literal(declared)}"),
            rewrites);

    private Clause Validated(string name, string rule)
        => Constrained(name, rule, $"ADD CONSTRAINT {PostgresSources.Quote(name)} {rule} NOT VALID", $"VALIDATE CONSTRAINT {PostgresSources.Quote(name)}");

    private Clause Constrained(string name, string rule, params Seq<string> actions)
        => Commented(Recorded.Constraint, name, rule, $"DROP CONSTRAINT IF EXISTS {PostgresSources.Quote(name)}".Cons(actions).Map(action => $"ALTER TABLE {_name} {action}"));

    private Part Indexed(string name, string shape, bool unique = false, Option<string> lists = default) {
        const string Fitting = "$lists";
        (PostgresqlObjectName next, string concurrently) = (Sibling(PostgresSources.Bounded($"{name}_next")), _partitioned ? "" : "CONCURRENTLY ");
        string kind = unique ? "UNIQUE INDEX" : "INDEX";
        Clause declared = Commented(
            Recorded.Index,
            name,
            $"{kind} USING {shape}",
            [
                $"DROP INDEX {concurrently}IF EXISTS {next}",
                $"CREATE {kind} {concurrently}{PostgresSources.Quote(next.Name)} ON {_name} USING {shape}{lists.Map(static _ => $" WITH (lists = {Fitting})").IfNone("")}",
                $"DROP INDEX {concurrently}IF EXISTS {Sibling(name)}",
                $"ALTER INDEX {next} RENAME TO {PostgresSources.Quote(name)}",
            ],
            $"EXISTS (SELECT 1 FROM pg_partition_tree({Oid}) JOIN pg_class ON oid = relid WHERE parentrelid IS NOT NULL AND relpages > 0)");
        return new Part {
            Clauses = [lists.Fold(declared, static (clause, fitting) => clause with {
                Query = clause.Query.Replace(Fitting, $"' || {fitting}::text || '", StringComparison.Ordinal),
            })],
        };
    }

    private Seq<Clause> Raised(string rows, Seq<ColumnDescriptor> watched)
        => Seq(
                (Event: "insert", Tables: "NEW TABLE AS changed", Rows: rows),
                (Event: "update", Tables: "OLD TABLE AS former NEW TABLE AS changed", Rows: watched.IsEmpty
                    ? rows
                    : $"{rows} WHERE NOT EXISTS (SELECT 1 FROM former WHERE {string.Join(" AND ", entity.PrimaryKey.Map(static key => $"former.{Quoted(key)} = changed.{Quoted(key)}")
                        + watched.Map(static column => $"former.{Quoted(column)} IS NOT DISTINCT FROM changed.{Quoted(column)}"))})"),
                (Event: "delete", Tables: "OLD TABLE AS changed", Rows: rows))
            .Map(row => (
                Name: $"{_name.Name}_notices_{row.Event}",
                Body: $"AFTER {row.Event} ON {_name} REFERENCING {row.Tables} FOR EACH STATEMENT EXECUTE FUNCTION {PostgresSchema.Raiser(sources.Address)}({Clause.Literal(row.Rows)})"))
            .Map(trigger => Commented(Recorded.Trigger, trigger.Name, trigger.Body, [$"CREATE OR REPLACE TRIGGER {PostgresSources.Quote(trigger.Name)} {trigger.Body}"]));

    private Clause Stray(Set<string> declared)
        => new(_name, $"""
            SELECT array_agg(statement), false, NULL::text FROM ({string.Join(" UNION ALL ", Recorded.All.Map(kind
                => $"SELECT {kind.Dropped} FROM {kind.From} WHERE {kind.Table} = {Oid} AND {kind.Name} <> ALL({Clause.Listed(declared.ToSeq())}) AND {kind.Ours}"))}) AS stray(statement)
            HAVING count(*) > 0
            """);

    // --- [COLUMNS]

    private static string Names(Seq<ColumnDescriptor> columns, Seq<ColumnDescriptor> descending = default)
        => string.Join(", ", columns.Map(column => descending.Exists(reversed => ReferenceEquals(reversed, column)) ? $"{Quoted(column)} DESC" : Quoted(column)));

    private Fin<ColumnDescriptor> Column(ColumnRef<T> column) => entity.Described(column.MemberName);

    private Fin<Seq<ColumnDescriptor>> Indexable(Seq<ColumnRef<T>> columns)
        => Fault.Unless(!columns.Exists(column => _virtual.Contains(column.MemberName)), DataReason.Unsupported, (entity.TableName, Virtual: _virtual))
            .Bind(_ => columns.Traverse(Column).As());

    private Fin<string> Typed(ColumnDescriptor column)
        => (specs.Choose(spec => spec is SchemaSpec<T>.Vector { Column.MemberName: var member, Dimensions: var dimensions } && string.Equals(member, column.MemberName, StringComparison.Ordinal)
                ? Some(string.Create(CultureInfo.InvariantCulture, $"vector({dimensions})"))
                : None).Head
            || Some(column.GetDbDataType(completeDataType: true))
                .Filter(static type => type.DataType is not DataType.Undefined || type.DbType is { Length: > 0 })
                .Map(type => PostgresSources.Provider.CreateSqlBuilder(sources.Mapping, new DataOptions()).BuildDataType(new StringBuilder(), type).ToString()))
            .ToFin(Fault.Of(DataReason.Invalid, (entity.TableName, column.ColumnName, column.DataType)));

    private Fin<string> Condition(Filter<T> filter)
        => filter.Predicate(sources.Mapping).Bind(predicate => Try.lift(() => {
            using DataConnection rows = new(new DataOptions().UseConnectionFactory(s_conditions, _ => sources.Direct.CreateConnection()).UseMappingSchema(sources.Mapping));
            return rows.GetTable<T>().Where(predicate).InlineParameters().ToSqlQuery().Sql.Trim();
        }).Run().MapFail(error => Fault.Of(DataReason.Invalid, (entity.TableName, Condition: predicate), inner: error)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PostgresSchema {
    private static readonly PostgresqlMigrator s_migrator = new() { BuildIndexesConcurrentlyOnAlter = true };
    private static readonly DefaultMigrationLogger s_silent = new(TextWriter.Null);

    // --- [SEARCH]

    internal static string IndexName(string spec, ColumnDescriptor column) => $"{spec}_{column.ColumnName}";

    internal static (string Class, string Exact) Operators(VectorMetric metric)
        => metric switch {
            VectorMetric.Cosine => ("cosine", "<=>"),
            VectorMetric.L2 => ("l2", "<->"),
            VectorMetric.InnerProduct => ("ip", "<#>"),
        };

    internal static string Lists(string table)
        => $"COALESCE((SELECT greatest(1, least(32768, CASE WHEN held <= 1000000 THEN held / 1000 ELSE sqrt(held) END))::bigint FROM ({Rows(table)}) AS stored(held)), 1)";

    internal static string Probes(string index, string table, int depth)
        => string.Create(CultureInfo.InvariantCulture, $"""
            (SELECT ceil(least(lists, greatest(sqrt(lists), {depth} * lists / greatest(held, 1))))::bigint
            FROM (SELECT {Trained(index)}::float8, held FROM ({Rows(table)}) AS stored(held)) AS trained(lists, held))
            """);

    private static string Trained(string index)
        => $"COALESCE((SELECT option_value::bigint FROM pg_class, pg_options_to_table(reloptions) WHERE oid = {index} AND option_name = 'lists'), 100)";

    private static string Rows(string table) => $"SELECT greatest(reltuples, pg_stat_get_live_tuples(oid), 0)::float8 FROM pg_class WHERE oid = {table}";

    internal static string Masked<TRow>(SchemaSpec<TRow>.Vector spec, string operand) where TRow : class
        => spec.Quantization switch {
            VectorQuantization.Float32 or VectorQuantization.Int8 => operand,
            VectorQuantization.HalfVec => string.Create(CultureInfo.InvariantCulture, $"({operand}::halfvec({spec.Dimensions}))"),
            VectorQuantization.Bit => string.Create(CultureInfo.InvariantCulture, $"(binary_quantize({operand})::bit({spec.Dimensions}))"),
        };

    internal static Fin<string> OperatorClass<TRow>(SchemaSpec<TRow>.Vector spec) where TRow : class
        => spec.Quantization switch {
            VectorQuantization.Float32 => $"vector_{Operators(spec.Metric).Class}_ops",
            VectorQuantization.HalfVec => $"halfvec_{Operators(spec.Metric).Class}_ops",
            VectorQuantization.Bit => "bit_hamming_ops",
            VectorQuantization.Int8 => Fault.Of(DataReason.Unsupported, (Index: spec.Name, spec.Quantization)),
        };

    // --- [NOTICES]

    internal static PostgresqlObjectName Raiser(PostgresAddress address) => new(address.DatabaseSchema, "raise_notices", SchemaUtils.IdentifierUsage.Function);

    private static Function Raising(PostgresAddress address)
        => new(Raiser(address), $$"""
            CREATE OR REPLACE FUNCTION {{Raiser(address)}}() RETURNS trigger LANGUAGE plpgsql AS $function$
            DECLARE
                scope text;
                body text;
            BEGIN
                FOR scope, body IN EXECUTE format($query$
                    SELECT to_json(channel)::text || E'\n', CASE count(*) WHEN 1 THEN json_build_object('k', min(key), 'o', %L)::text ELSE '' END
                    FROM (%s) AS changed(channel, key) GROUP BY channel
                    $query$, CASE TG_OP WHEN 'DELETE' THEN '{{nameof(ChangeKind.Deleted)}}' ELSE '{{nameof(ChangeKind.Upserted)}}' END, TG_ARGV[0])
                LOOP
                    PERFORM pg_notify({{Clause.Literal(PostgresSources.Channel(address))}}, CASE
                        WHEN octet_length(scope || body) < 8000 THEN scope || body
                        WHEN octet_length(scope) < 8000 THEN scope
                        ELSE ''
                    END);
                    IF current_setting('effective_wal_level') = 'logical' THEN
                        PERFORM pg_logical_emit_message(true, {{Clause.Literal(PostgresSources.Channel(address))}}, scope || body);
                    END IF;
                END LOOP;
                RETURN NULL;
            END
            $function$;
            """);

    // --- [RECONCILIATION]

    internal static Fin<Func<NpgsqlConnection, Instant, IO<Seq<SchemaStep>>>> Reconcile(PostgresSources sources, SchemaMode mode)
        => Read(sources).Map(Func<NpgsqlConnection, Instant, IO<Seq<SchemaStep>>> (tables) => (connection, at) => {
            Seq<ISchemaObject> retirements = [
                .. tables.Bind(static table => table.Retired),
                .. sources.Schema.RetiredTables
                    .Map(name => name.Split('.', 2) is [var schema, var table]
                        ? new PostgresqlObjectName(schema, table, SchemaUtils.IdentifierUsage.General)
                        : new PostgresqlObjectName(sources.Address.DatabaseSchema, name, SchemaUtils.IdentifierUsage.General))
                    .Map(static name => Clause.Unless(name, $"{Clause.Regclass(name.ToString())} IS NULL", [$"DROP TABLE {name}"])),
            ];
            return from before in tables.MapM(table => IO
                       .liftAsync(env => SchemaMigration.DetermineAsync(connection, s_migrator, env.Token, [.. table.Retired]))
                       .Bind(migration => IO.lift(table.Before(toSeq(migration.Deltas).Map(static delta => delta.Difference is not SchemaPatchDifference.None)))))
                   from planned in Settled(connection, SchemaMode.PlanOnly, before, retirements.Cons(Objects(sources, before, at)))
                   from allowed in guard<Error>(
                       mode is SchemaMode.PlanOnly || !planned.Exists(step => step is SchemaStep.Hazard || (mode is SchemaMode.ApplySafe && step is SchemaStep.Rebuild)),
                       () => Fault.Of(DataReason.SchemaBlocked, planned))
                   from applied in mode is SchemaMode.PlanOnly ? IO.pure(planned) : Settled(connection, mode, tables, retirements.Cons(Objects(sources, tables, at)))
                   from reloaded in when(mode is not SchemaMode.PlanOnly && !applied.IsEmpty, sources.Reloaded())
                   select applied;
        });

    private static Fin<Seq<Declared>> Read(PostgresSources sources) => sources.Schema.Entities(new TableReader(sources)).Traverse(identity).As();

    private static IO<Seq<SchemaStep>> Settled(NpgsqlConnection connection, SchemaMode mode, Seq<Declared> tables, Seq<Seq<ISchemaObject>> phases)
        => phases
            .MapM(objects =>
                from migration in IO.liftAsync(env => SchemaMigration.DetermineAsync(connection, s_migrator, env.Token, [.. objects]))
                let changes = toSeq(migration.Deltas).Map(delta => (Delta: delta, Steps: Steps(delta, tables))).Filter(static change => !change.Steps.IsEmpty).Strict()
                from applied in when(mode is not SchemaMode.PlanOnly, changes
                    .MapM(change => IO.liftAsync(env => s_migrator
                        .ApplyAllAsync(connection, new SchemaMigration(change.Delta), AutoCreate.CreateOrUpdate, s_silent, env.Token)
                        .ToUnit()))
                    .Map(static _ => unit))
                select changes.Bind(static change => change.Steps))
            .Map(static steps => steps.Flatten());

    private static Seq<SchemaStep> Steps(ISchemaObjectDelta delta, Seq<Declared> tables) {
        string name = delta.SchemaObject.Identifier.ToString();
        Set<string> named = tables.Find(table => ReferenceEquals(table.Table, delta.SchemaObject)).Map(static table => table.Named).IfNone(Set<string>());
        using StringWriter writer = new(CultureInfo.InvariantCulture);
        _ = (delta.Difference, delta) switch {
            (SchemaPatchDifference.Invalid, _) => unit,
            (_, TableDelta { PartitionDelta: PartitionDelta.Rebuild, Expected: var replaced }) => fun(() => replaced.WriteCreateStatement(s_migrator, writer))(),
            _ => ignore(s_migrator.WriteUpdate(writer, delta)),
        };
        Seq<string> reasons = Optional((delta as ISchemaObjectDeltaWithReason)?.InvalidReason).ToSeq() + delta switch {
            TableDelta { Actual: { } live } table => toSeq(live.Columns)
                    .Filter(column => table.Expected.ColumnFor(column.Name) is null && !named.Contains(column.Name))
                    .Map(static column => $"column {column.Name} is no longer declared")
                + toSeq(table.Expected.Columns)
                    .Filter(column => !named.Contains(column.Name) && live.ColumnFor(column.Name) is { } held && !column.Equals(held))
                    .Map(static column => $"type of {column.Name}"),
            { SchemaObject: Clause { Hazard: var hazard } } => hazard.ToSeq(),
            _ => [],
        };
        return delta.Difference switch {
            SchemaPatchDifference.Create => Seq<SchemaStep>(new SchemaStep.Create(name, writer.ToString())),
            SchemaPatchDifference.Update when delta is TableDelta { PartitionDelta: PartitionDelta.Rebuild } => Seq<SchemaStep>(new SchemaStep.Create(name, writer.ToString())),
            SchemaPatchDifference.Update when Rewrites(delta) => Seq<SchemaStep>(new SchemaStep.Rebuild(name, [writer.ToString()])),
            SchemaPatchDifference.Update => Seq<SchemaStep>(new SchemaStep.Alter(name, writer.ToString())),
            SchemaPatchDifference.Invalid or SchemaPatchDifference.None => [],
        } + reasons.Map(SchemaStep (reason) => new SchemaStep.Hazard(name, reason));
    }

    private static bool Rewrites(ISchemaObjectDelta delta)
        => delta switch {
            { SchemaObject: Clause clause } => clause.Rewrites,
            TableDelta { Actual: { } live } table => table.Expected.Columns.Any(column => column.ComputedExpression is { Length: > 0 } stored
                && !(live.ColumnFor(column.Name)?.ComputedExpression is { } held
                    && string.Equals(TableCheckConstraint.Canonicalize(stored), TableCheckConstraint.Canonicalize(held), StringComparison.Ordinal))),
            _ => false,
        };

    // --- [OBJECTS]

    private static Seq<ISchemaObject> Created(PostgresSources sources, Seq<Declared> tables)
        => [
            .. Extensions(tables).Map(static name => new Extension(name)),
            .. tables.Map(static table => table.Table),
            Raising(sources.Address),
            .. sources.Events.Storage.AllObjects(),
        ];

    private static Seq<Seq<ISchemaObject>> Objects(PostgresSources sources, Seq<Declared> tables, Instant at) {
        Seq<ISchemaObject> created = Created(sources, tables);
        string feed = PostgresSources.Channel(sources.Address);
        return [
            created,
            [
                .. tables.Bind(table => table.Periods(at).Ahead),
                .. tables.Bind(static table => table.Parts).Bind(static part => part.Clauses),
                .. tables.Bind(static table => table.Parts).Bind(static part => part.References),
                Clause.Unless(
                    new PostgresqlObjectName(sources.Address.DatabaseSchema, feed, SchemaUtils.IdentifierUsage.General),
                    $"EXISTS (SELECT 1 FROM pg_publication WHERE pubname = {Clause.Literal(feed)})",
                    [$"CREATE PUBLICATION {PostgresSources.Quote(feed)}"]),
                .. sources.Address.ApplicationRole.Map(role => Granted(sources.Address, role, created)).ToSeq(),
            ],
        ];
    }

    private static Seq<string> Extensions(Seq<Declared> tables) => tables.Bind(static table => table.Parts).Bind(static part => part.Extensions).Distinct();

    private static Seq<string> Relations(Seq<ISchemaObject> created) => created.Filter(static held => held is Table).Map(static held => held.Identifier.ToString());

    private static Seq<(string Name, string Value)> Limits(PostgresLimits limits)
        => Seq(
                ("statement_timeout", limits.Statement),
                ("lock_timeout", limits.Lock),
                ("idle_in_transaction_session_timeout", limits.IdleInTransaction),
                ("transaction_timeout", limits.Transaction))
            .Map(static row => (row.Item1, PostgresInterpreter.Milliseconds(row.Item2)));

    private static Clause Granted(PostgresAddress address, string role, Seq<ISchemaObject> created) {
        (string literal, string to) = (Clause.Literal(role), $"TO {PostgresSources.Quote(role)}");
        Seq<string> tables = Relations(created);
        Seq<(string Name, string Value)> settings = Limits(address.Limits);
        return Clause.Unless(
            new PostgresqlObjectName(address.DatabaseSchema, role, SchemaUtils.IdentifierUsage.General),
            $"""
            (SELECT rolconfig @> {Clause.Listed(settings.Map(static row => $"{row.Name}={row.Value}"))} FROM pg_roles WHERE rolname = {literal}) AND (
                SELECT bool_and(COALESCE(has_table_privilege({literal}, to_regclass(name), kind), false))
                FROM unnest({Clause.Listed(tables)}) AS name, unnest(ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE']) AS kind)
            """,
            settings.Map(row => $"ALTER ROLE {PostgresSources.Quote(role)} SET {row.Name} = '{row.Value}'")
                + Seq(
                    $"GRANT USAGE ON SCHEMA {string.Join(", ", created.Map(static held => PostgresSources.Quote(held.Identifier.Schema)).Distinct())} {to}",
                    $"GRANT SELECT, INSERT, UPDATE, DELETE ON {string.Join(", ", tables)} {to}")
                + created.Filter(static held => held is Sequence).Map(held => $"GRANT USAGE ON SEQUENCE {held.Identifier} {to}"));
    }

    // --- [MAINTENANCE]

    private const long Slack = 1 << 20;

    internal static Fin<Func<Instant, (Seq<(Func<Chore, MaintenanceStep> Step, Seq<string> Found)> Chores, Seq<(Seq<SqlAccess> Observers, Seq<string> Found)> Checks)>> Upkeep(PostgresSources sources, Retention retention)
        => Read(sources).Map(Func<Instant, (Seq<(Func<Chore, MaintenanceStep> Step, Seq<string> Found)> Chores, Seq<(Seq<SqlAccess> Observers, Seq<string> Found)> Checks)> (tables) => at => {
            string kept = $"SELECT unnest(to_regclass(root) || ARRAY(SELECT relid FROM pg_partition_tree(to_regclass(root)))) FROM unnest({Clause.Listed(Relations(Created(sources, tables)))}) AS root";
            string limit = PostgresInterpreter.Milliseconds(sources.Address.Limits.Transaction);
            string silent = retention.SilentSubscribers.Match(
                Some: span => $"(starts_with(slot_name, {Clause.Literal(PostgresSources.Slot(sources.Address, ""))}) AND inactive_since <= {(at - span).ToDateTimeOffset().FormatSqlValue()})",
                None: static () => "false");
            Seq<string> extensions = Extensions(tables);
            return (
                [
                    (static row => new MaintenanceStep.Created(row.Subject), tables
                        .Bind(table => table.Periods(at).Ahead)
                        .Map(static clause => $"SELECT {Clause.Literal(clause.Identifier.ToString())}, 1, array_to_string(sql, ';') FROM ({clause.Query}) AS missing(sql, rewrites, hazard)")),
                    (static row => new MaintenanceStep.Removed(row.Subject, row.Count), [
                        .. tables.Bind(table => table.Periods(at).Aged),
                        $"SELECT slot_name, 1, format('SELECT pg_drop_replication_slot(%L)', slot_name) FROM pg_replication_slots WHERE NOT active AND {silent}",
                        $"""
                        SELECT indexrelid::regclass::text, 1, format('DROP INDEX CONCURRENTLY %s', indexrelid::regclass) FROM pg_index JOIN pg_class ON oid = indexrelid
                        WHERE indrelid IN ({kept}) AND NOT indisvalid AND relname ~ '_cc(new|old)[0-9]*$' AND NOT EXISTS (SELECT 1 FROM pg_stat_progress_create_index WHERE index_relid = oid)
                        """,
                    ]),
                    (static row => new MaintenanceStep.Rebuilt(row.Subject), [
                        $"SELECT name, 1, format('ALTER EXTENSION %I UPDATE', name) FROM pg_available_extensions WHERE name = ANY({Clause.Listed(extensions)}) AND installed_version <> default_version",
                        $"""
                        SELECT indexrelid::regclass::text, 1, format('REINDEX INDEX CONCURRENTLY %s', indexrelid::regclass)
                        FROM pg_index JOIN pg_class ON oid = indexrelid JOIN pg_am ON pg_am.oid = relam, LATERAL (
                            SELECT 1.2 * greatest(reltuples, pg_stat_get_live_tuples(indrelid)) * (16 + sum(coalesce(avg_width, 8))) AS fitting FROM unnest(indkey) AS number
                            LEFT JOIN pg_attribute ON attrelid = indrelid AND attnum = number
                            LEFT JOIN pg_stats ON to_regclass(format('%I.%I', schemaname, tablename)) = indrelid AND pg_stats.attname = pg_attribute.attname) AS size
                        WHERE indrelid IN ({kept}) AND relkind = 'i' AND relname !~ '_cc(new|old)[0-9]*$'
                            AND (NOT indisvalid OR (amname = 'btree' AND reltuples >= 0 AND pg_relation_size(indexrelid) - fitting > greatest(fitting, {Slack})))
                        """,
                        .. extensions.Filter(static name => name is "pg_textsearch").Map(_ => $"""
                            SELECT indexrelid::regclass::text, 1, format('SELECT bm25_compact(%L::regclass)', indexrelid::regclass)
                            FROM pg_index JOIN pg_class ON oid = indexrelid JOIN pg_am ON pg_am.oid = relam
                            WHERE indrelid IN ({kept}) AND CASE amname WHEN 'bm25' THEN bm25_needs_compaction(indexrelid) ELSE false END
                            """),
                    ]),
                ],
                [
                    ([SqlAccess.Direct], [
                        """
                        SELECT datname, format('oldest transaction id is %s transactions old, past twice autovacuum_freeze_max_age', greatest(age(datfrozenxid), mxid_age(datminmxid))), 'VACUUM (FREEZE)'
                        FROM pg_database WHERE greatest(age(datfrozenxid), mxid_age(datminmxid)) > 2 * current_setting('autovacuum_freeze_max_age')::bigint
                        """,
                        $"""
                        SELECT slot_name, coalesce('lost its place: ' || invalidation_reason, format('read by nobody since %s and keeps %s of WAL', inactive_since, pg_size_pretty(pg_current_wal_lsn() - restart_lsn))),
                            format('SELECT pg_drop_replication_slot(%L)', slot_name)
                        FROM pg_replication_slots WHERE NOT active AND NOT {silent}
                        """,
                        $"""
                        SELECT format('%s %s', application_name, pid), format('in one transaction since %s, past a limit of {limit}, and now %s', xact_start, state), format('SELECT pg_terminate_backend(%s)', pid)
                        FROM pg_stat_activity
                        WHERE datname = current_database() AND backend_type = 'client backend' AND pid <> pg_backend_pid() AND xact_start < now() - interval '{limit}'
                        """,
                        "SELECT gid, format('prepared since %s and holds its locks', prepared), format('ROLLBACK PREPARED %L', gid) FROM pg_prepared_xacts WHERE database = current_database()",
                        """
                        SELECT 'pg_notify', format('%s%% of its queue is full, as a listener sits in an open transaction', round(100 * pg_notification_queue_usage())), NULL WHERE pg_notification_queue_usage() > 0.5
                        """,
                        $"""
                        SELECT narrow.indexrelid::regclass::text, format('its columns also open %s', string_agg(wide.indexrelid::regclass::text, ', ')),
                            format('DROP INDEX %s%s', CASE held.relkind WHEN 'i' THEN 'CONCURRENTLY ' ELSE '' END, narrow.indexrelid::regclass)
                        FROM pg_index AS narrow JOIN pg_index AS wide ON wide.indrelid = narrow.indrelid AND wide.indexrelid <> narrow.indexrelid
                            JOIN pg_class AS held ON held.oid = narrow.indexrelid JOIN pg_class AS other ON other.oid = wide.indexrelid AND other.relam = held.relam
                        WHERE narrow.indrelid IN ({kept}) AND NOT held.relispartition AND NOT narrow.indisunique AND narrow.indisvalid AND wide.indisvalid AND narrow.indnatts <= wide.indnkeyatts
                            AND coalesce(narrow.indpred, narrow.indexprs, wide.indpred, wide.indexprs) IS NULL AND (narrow.indnatts < wide.indnatts OR wide.indisunique OR narrow.indexrelid > wide.indexrelid)
                            AND (wide.indkey::int2[])[0:narrow.indnatts - 1] = (narrow.indkey::int2[])[0:narrow.indnatts - 1]
                            AND (wide.indoption::int2[])[0:narrow.indnatts - 1] = (narrow.indoption::int2[])[0:narrow.indnatts - 1]
                            AND (wide.indclass::oid[])[0:narrow.indnatts - 1] = (narrow.indclass::oid[])[0:narrow.indnatts - 1]
                            AND (wide.indcollation::oid[])[0:narrow.indnatts - 1] = (narrow.indcollation::oid[])[0:narrow.indnatts - 1]
                        GROUP BY narrow.indexrelid, held.relkind
                        """,
                        $"""
                        SELECT indexrelid::regclass::text, format('trained for %s lists, and %s fit its rows', held.lists, fit.lists),
                            format('ALTER INDEX %1$s SET (lists = %2$s); REINDEX INDEX CONCURRENTLY %1$s', indexrelid::regclass, fit.lists)
                        FROM pg_index JOIN pg_class ON oid = indexrelid JOIN pg_am ON pg_am.oid = relam,
                            LATERAL (SELECT {Trained("indexrelid")} AS lists) AS held, LATERAL (SELECT {Lists("indrelid")} AS lists) AS fit
                        WHERE indrelid IN ({kept}) AND amname = 'ivfflat' AND fit.lists NOT BETWEEN held.lists / 2 AND held.lists * 2
                        """,
                        """
                        SELECT datname, format('text was sorted by collation version %s and is now sorted by %s', datcollversion, pg_database_collation_actual_version(oid)),
                            format('REINDEX DATABASE CONCURRENTLY %1$I; ALTER DATABASE %1$I REFRESH COLLATION VERSION', datname)
                        FROM pg_database WHERE datname = current_database() AND datcollversion <> pg_database_collation_actual_version(oid)
                        """,
                        $"""
                        SELECT collname, format('text was sorted by version %s and is now sorted by %s', collversion, pg_collation_actual_version(oid)),
                            format('REINDEX DATABASE CONCURRENTLY %I; ALTER COLLATION %s REFRESH VERSION', current_database(), oid::regcollation)
                        FROM pg_collation WHERE collversion <> pg_collation_actual_version(oid) AND oid IN (SELECT attcollation FROM pg_attribute WHERE attrelid IN ({kept}))
                        """,
                        """
                        SELECT datname, format('collation %s is not in C order, so no index serves a prefix scan of an entity column', datcollate),
                            format('CREATE DATABASE %I LOCALE_PROVIDER builtin BUILTIN_LOCALE ''C.UTF-8'' TEMPLATE template0', datname || '_c')
                        FROM pg_database WHERE datname = current_database() AND datlocprovider <> 'b' AND datcollate NOT IN ('C', 'POSIX')
                        """,
                        """
                        SELECT 'max_replication_slots', format('%s of %s slots are taken, so a new subscriber or standby is refused', count(*), current_setting('max_replication_slots')),
                            format('ALTER SYSTEM SET max_replication_slots = %s', 2 * count(*))
                        FROM pg_replication_slots HAVING count(*) >= current_setting('max_replication_slots')::bigint
                        """,
                        """
                        SELECT 'synchronized_standby_slots', 'a feed can confirm changes that a standby has yet to receive, and lose them in a failover',
                            format('ALTER SYSTEM SET synchronized_standby_slots = %L', string_agg(slot_name, ', '))
                        FROM pg_replication_slots WHERE slot_type = 'physical' AND active AND current_setting('synchronized_standby_slots') = ''
                            AND EXISTS (SELECT 1 FROM pg_replication_slots WHERE failover) HAVING count(*) > 0
                        """,
                        Misset(
                            ("autovacuum", "off", "dead rows and old transaction ids are never reclaimed", "on"),
                            ("track_counts", "off", "autovacuum sees no change and never runs", "on"),
                            ("fsync", "off", "a crash loses committed writes", "on"),
                            ("full_page_writes", "off", "a crash leaves torn pages", "on"),
                            ("wal_level", "minimal", "no standby and no subscriber can follow this server", "replica"),
                            ("max_slot_wal_keep_size", "-1", "one silent subscriber keeps WAL until the disk is full", "64GB"),
                            ("idle_replication_slot_timeout", "0", "an abandoned subscriber is kept forever", "30d")),
                    ]),
                    ([SqlAccess.Direct, SqlAccess.Read], [$"""
                        SELECT root::text, format('%s written on every change and never read since %s', pg_size_pretty(sum(pg_relation_size(indexrelid))), coalesce(max(stats_reset)::text, 'it was made')),
                            format('DROP INDEX %s%s', CASE relkind WHEN 'i' THEN 'CONCURRENTLY ' ELSE '' END, root)
                        FROM pg_index JOIN pg_stat_user_indexes USING (indexrelid), coalesce(pg_partition_root(indexrelid), indexrelid::regclass) AS root JOIN pg_class ON oid = root
                        WHERE indrelid IN ({kept}) AND NOT indisunique AND indisvalid
                            AND NOT EXISTS (SELECT 1 FROM pg_constraint WHERE contype = 'f' AND conrelid = indrelid AND conkey[1] = indkey[0])
                        GROUP BY root, relkind HAVING sum(idx_scan) = 0 AND sum(pg_relation_size(indexrelid)) > {Slack}
                        """]),
                    ([SqlAccess.Write], [$"""
                        SELECT current_user::text, 'no limit ends an idle or endless transaction of this role, which then holds its locks and stops vacuum',
                            {string.Join(" || '; ' || ", Limits(sources.Address.Limits).Map(static row => $"format('ALTER ROLE %I SET {row.Name} = %L', current_user, '{row.Value}')"))}
                        WHERE '0' IN (current_setting('idle_in_transaction_session_timeout'), current_setting('transaction_timeout'))
                        """]),
                    ([SqlAccess.Read], [$"""
                        SELECT * FROM ({Misset(
                            ("sync_replication_slots", "off", "a subscriber loses its place in a failover to this standby", "on"),
                            ("hot_standby_feedback", "off", "vacuum on its primary cancels long reads here, and subscribers are never carried over", "on"))}) AS misset WHERE pg_is_in_recovery()
                        """]),
                ]);
        });

    private static string Misset(params Seq<(string Name, string Setting, string Reason, string Value)> rules)
        => $"""
            SELECT pg_settings.name, rule.reason, format('ALTER SYSTEM SET %s = %L', pg_settings.name, rule.value)
            FROM pg_settings JOIN (VALUES {string.Join(", ", rules.Map(static rule => $"({string.Join(", ", Seq(rule.Name, rule.Setting, rule.Reason, rule.Value).Map(Clause.Literal))})"))}) AS rule(name, setting, reason, value)
                ON rule.name = pg_settings.name AND rule.setting = pg_settings.setting
            """;
}
