using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.Text;
using JasperFx;
using LinqToDB;
using LinqToDB.Data;
using LinqToDB.Mapping;
using NodaTime;
using Npgsql;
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

// --- [TYPES] ---------------------------------------------------------------------------

internal enum CheckPhase {
    Retire,
    Partition,
    Define,
    Reference,
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record SqlCheck(CheckPhase Phase, DbObjectName Target, string Query) {
    internal static SqlCheck Unless(CheckPhase phase, DbObjectName target, string settled, Seq<string> sql, string rewrites = "false", string hazard = "NULL",
        string? subject = null)
        => new(phase, target, $"SELECT {Literal(subject ?? target.ToString())}, {Listed(sql)}, {rewrites}, {hazard}::text WHERE ({settled}) IS NOT TRUE");

    internal static string Literal(string value) => $"'{SchemaUtils.EscapeLiteral(value)}'";
    internal static string Regclass(string qualified) => $"to_regclass({Literal(qualified)})";
    internal static string Listed(Seq<string> values) => $"ARRAY[{string.Join(", ", values.Map(Literal))}]::text[]";
}

internal sealed record PlanRow(string Subject, [property: Column] string[] Sql, bool Rewrites, string? Hazard) {
    internal Seq<SchemaStep> ToSteps()
        => (Sql is [] ? Seq<SchemaStep>() : [Rewrites ? new SchemaStep.Rebuild(Subject, toSeq(Sql)) : new SchemaStep.Alter(Subject, string.Join(";\n", Sql))])
            + Optional(Hazard).Map<SchemaStep>(reason => new SchemaStep.Hazard(Subject, reason)).ToSeq();
}

internal sealed record MaintenanceCommand(string Subject, long Count, string Statement);

internal sealed record Finding(string Subject, string Reason, string? Remedy);

file sealed record CatalogSpec(string Catalog, string From, string TableCol, string NameCol, string Ready, string DropSql,
    Func<PostgresqlObjectName, string, string> CommentTarget) {
    internal static CatalogSpec Index { get; } = new(
        "pg_class", "pg_class JOIN pg_index ON indexrelid = pg_class.oid", "indrelid", "relname", "indisvalid",
        "format('DROP INDEX %s%s', CASE relkind WHEN 'i' THEN 'CONCURRENTLY ' ELSE '' END, indexrelid::regclass)",
        static (table, name) => $"INDEX {PostgresSources.Quote(table.Schema)}.{name}");
    internal static CatalogSpec Constraint { get; } = new(
        "pg_constraint", "pg_constraint", "conrelid", "conname", "convalidated",
        "format('ALTER TABLE %s DROP CONSTRAINT %I', conrelid::regclass, conname)", static (table, name) => $"CONSTRAINT {name} ON {table}");
    internal static CatalogSpec Trigger { get; } = new(
        "pg_trigger", "pg_trigger", "tgrelid", "tgname", "true",
        "format('DROP TRIGGER %I ON %s', tgname, tgrelid::regclass)", static (table, name) => $"TRIGGER {name} ON {table}");
    internal static CatalogSpec Statistics { get; } = new(
        "pg_statistic_ext", "pg_statistic_ext", "stxrelid", "stxname", "true",
        "format('DROP STATISTICS %s.%I', stxnamespace::regnamespace, stxname)", static (table, name) => $"STATISTICS {PostgresSources.Quote(table.Schema)}.{name}");
    internal static Seq<CatalogSpec> All { get; } = [Index, Constraint, Trigger, Statistics];

    internal string Marker => $"{Catalog}\n";

    internal string Settled(string oid, DbObjectName subject, string declared)
        => $"EXISTS (SELECT 1 FROM {From} WHERE {TableCol} = {oid} AND {NameCol} = {SqlCheck.Literal(subject.Name)}"
            + $" AND {Ready} AND obj_description({Catalog}.oid, '{Catalog}') = {SqlCheck.Literal(Marker + declared)})";

    internal string Comment(PostgresqlObjectName table, DbObjectName subject, string declared)
        => $"COMMENT ON {CommentTarget(table, PostgresSources.Quote(subject.Name))} IS {SqlCheck.Literal(Marker + declared)}";

    internal SqlCheck Commented(CheckPhase phase, PostgresqlObjectName table, DbObjectName subject, string oid, string declared, Seq<string> sql)
        => SqlCheck.Unless(phase, subject, Settled(oid, subject, declared), sql.Add(Comment(table, subject, declared)));

    internal static SqlCheck Stray(PostgresqlObjectName table, string oid, Seq<string> declared) {
        string names = SqlCheck.Listed(declared);
        string union = string.Join(" UNION ALL ", All.Map(kind
            => $"SELECT {kind.DropSql} FROM {kind.From} WHERE {kind.TableCol} = {oid} AND {kind.NameCol} <> ALL({names})"
                + $" AND starts_with(obj_description({kind.Catalog}.oid, '{kind.Catalog}'), {SqlCheck.Literal(kind.Marker)})"
                + (kind == Index ? " AND NOT EXISTS (SELECT 1 FROM pg_stat_progress_create_index WHERE index_relid = pg_class.oid)" : "")));
        return new(
            CheckPhase.Define,
            table,
            $"SELECT {SqlCheck.Literal(table.ToString())}, array_agg(statement), false, NULL::text FROM ({union}) AS stray(statement) HAVING count(*) > 0");
    }
}

file sealed record TimeWindow(string Column) : IPartitionStrategy {
    internal static HashMap<PeriodUnits, Func<int, int, RollingWindowPolicy>> Policies { get; } = [
        (PeriodUnits.Hours, RollingWindowPolicy.Hourly),
        (PeriodUnits.Days, RollingWindowPolicy.Daily),
        (PeriodUnits.Weeks, RollingWindowPolicy.Weekly),
        (PeriodUnits.Months, RollingWindowPolicy.Monthly),
        (PeriodUnits.Years, RollingWindowPolicy.Yearly),
    ];

    public string[] Columns => [Column];
    public void WritePartitionBy(TextWriter writer) => writer.WriteLine($") PARTITION BY RANGE ({PostgresSources.Quote(Column)});");
    public void WriteCreateStatement(TextWriter writer, Table parent) => writer.WriteDefaultPartition(parent);
    public IEnumerable<string> PartitionTableNames(Table parent) => [$"{parent.Identifier.Name}_default"];

    public PartitionDelta CreateDelta(Table parent, IPartitionStrategy actual, out IPartition[] missing) {
        missing = [];
        return actual is RangePartitioning { Columns: [var column], HasExistingDefault: true } && string.Equals(column, Column, StringComparison.Ordinal)
            ? PartitionDelta.None
            : PartitionDelta.Rebuild;
    }
}

internal sealed record TablePlan(Table Table, Func<Set<string>, Table> Live, Seq<string> Extensions, Seq<SqlCheck> Checks, Set<string> Excluded,
    Option<string> Analyze, Func<Instant, (Seq<SqlCheck> Ahead, Seq<string> Aged)> Periods) {
    internal PlanRow Repartition(Table expected, Table actual, Seq<TablePlan> tables, PostgresqlMigrator migrator) {
        using StringWriter writer = new(CultureInfo.InvariantCulture);
        Table.WriteCreateStatement(migrator, writer);
        Seq<string> carried = toSeq(Table.Columns.Zip(expected.Columns)
            .Where(pair => pair.First.ComputedExpression is null && actual.ColumnFor(pair.Second.Name) is not null)
            .Select(static pair => pair.First.QuotedName));
        string columns = string.Join(", ", carried);
        string subject = Table.Identifier.ToString();
        Seq<string> References(TablePlan owner)
            => owner.Checks.Filter(static check => check.Phase is CheckPhase.Reference)
                .Map(check => $"({SqlCheck.Regclass(owner.Table.Identifier.ToString())}, {SqlCheck.Literal(check.Target.Name)})");
        Seq<string> references = tables.Bind(References);
        string detach = references.IsEmpty ? "" : $"""
            FOR dependency IN SELECT conrelid, conname FROM pg_constraint
                WHERE contype = 'f' AND conparentid = 0 AND confrelid = {SqlCheck.Regclass(subject)}
                AND (conrelid, conname::text) IN (VALUES {string.Join(", ", references)})
                AND starts_with(obj_description(oid, 'pg_constraint'), {SqlCheck.Literal(CatalogSpec.Constraint.Marker)})
            LOOP
                EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', dependency.conrelid::regclass, dependency.conname);
            END LOOP;
            """;
        string reseed = string.Join("\n", Table.Columns.Where(static column => column.IsAutoNumber)
            .Select(column => $"PERFORM setval(pg_get_serial_sequence({SqlCheck.Literal(Table.Identifier.ToString())}, {SqlCheck.Literal(column.Name)}),"
                + $" max({column.QuotedName})) FROM {Table.Identifier} HAVING max({column.QuotedName}) > 0;"));
        string temporary = PostgresSources.Quote(PostgresSources.Bounded($"{Table.Identifier.Name}_copy"));
        string body = $"""
            DECLARE dependency record;
            BEGIN
                LOCK TABLE {subject} IN ACCESS EXCLUSIVE MODE;
                CREATE TEMP TABLE {temporary} ON COMMIT DROP AS SELECT {columns} FROM {subject};
                {detach}
                DROP TABLE {subject} RESTRICT;
                {writer}
                INSERT INTO {subject} ({columns}) OVERRIDING SYSTEM VALUE SELECT {columns} FROM pg_temp.{temporary};
                {reseed}
            END;
            """;
        return carried.IsEmpty
            ? new PlanRow(subject, [], false, "repartitioning would retain no writable column")
            : new PlanRow(subject, [$"DO {SqlCheck.Literal(body)}"], true, null);
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class TableReader(PostgresSources sources) : EntityReader<Fin<TablePlan>> {
    public override Fin<TablePlan> Read<T>(Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements)
        => new SpecReader<T>(sources, sources.Mapping.GetEntityDescriptor(typeof(T)), specs, retirements).Read();
}

file sealed class SpecReader<T>(PostgresSources sources, EntityDescriptor entity, Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements) where T : class {
    private readonly PostgresqlObjectName _name = PostgresSources.Named(entity);
    private readonly Seq<Retirement<T>> _retirements = toSeq(retirements.OrderBy(static retirement => retirement switch {
        Retirement<T>.RenamedTable => 0,
        Retirement<T>.RenamedColumn => 1,
        Retirement<T>.DroppedColumn or Retirement<T>.RetypedColumn => 2,
    })).Strict();
    private readonly Set<string> _virtual = toSet(specs.Choose(static spec => spec is SchemaSpec<T>.Computed { Column.MemberName: var member } ? Some(member) : None));
    private readonly Seq<SchemaSpec<T>.Partitioned> _partitions = toSeq(specs.OfType<SchemaSpec<T>.Partitioned>()).Strict();
    private readonly Seq<ColumnDescriptor> _keys = entity.PrimaryKey;
    private readonly ILookup<string, string> _defaults =
        specs.OfType<SchemaSpec<T>.Default>().ToLookup(static spec => spec.Column.MemberName, static spec => spec.Expression);
    private readonly ILookup<string, string> _stored =
        specs.OfType<SchemaSpec<T>.Stored>().ToLookup(static spec => spec.Column.MemberName, static spec => spec.Expression);
    private readonly ILookup<string, string> _previous =
        retirements.OfType<Retirement<T>.RenamedColumn>().ToLookup(static retired => retired.To.MemberName, static retired => retired.From);
    private readonly string _oid = $"COALESCE({string.Join(", ", entity.TableName
        .Cons(toSeq(retirements.OfType<Retirement<T>.RenamedTable>()).Map(static old => old.From))
        .Map(name => SqlCheck.Regclass(PostgresSources.Qualified(entity, name))))})";

    internal Fin<TablePlan> Read()
        => (toSeq(entity.Columns).Filter(column => !_virtual.Contains(column.MemberName)).Traverse(Described).As(),
                specs.Traverse(Lowered).As(),
                _retirements.Traverse(Retired).As(),
                _partitions.Head.Traverse(Partitioned).As())
            .Apply(Assembled)
            .As();

    private Fin<(ColumnDescriptor Column, string Type)> Described(ColumnDescriptor column) => Typed(column).Map(type => (Column: column, Type: type));

    private TablePlan Assembled(Seq<(ColumnDescriptor Column, string Type)> columns, Seq<Seq<SqlCheck>> adjustments, Seq<SqlCheck> retired,
        Option<(ColumnDescriptor Key, RollingWindowPolicy Policy)> window) {
        Seq<SqlCheck> changes = adjustments.Flatten();
        Seq<string> extensions = specs.Choose(static spec => spec switch {
            SchemaSpec<T>.Index { Kind: IndexKind.Gist } or SchemaSpec<T>.TemporalUnique => Some("btree_gist"),
            SchemaSpec<T>.Bm25 => Some("pg_textsearch"),
            SchemaSpec<T>.Vector => Some("vector"),
            SchemaSpec<T>.Traffic or SchemaSpec<T>.Notices or SchemaSpec<T>.Index or SchemaSpec<T>.Statistics or SchemaSpec<T>.Partitioned
                or SchemaSpec<T>.Default or SchemaSpec<T>.Stored or SchemaSpec<T>.Computed or SchemaSpec<T>.Check or SchemaSpec<T>.ForeignKey => None,
        }).Distinct();
        Set<string> excluded = toSet(_virtual.ToSeq().Choose(member => Optional(entity[member])).Map(static column => column.ColumnName)
            + toSeq(_retirements.OfType<Retirement<T>.DroppedColumn>()).Map(static old => old.Column));
        Table Build(Set<string> pending) {
            PostgresqlObjectName target = toSeq(_retirements.OfType<Retirement<T>.RenamedTable>())
                .Map(old => Sibling(old.From)).Find(previous => pending.Contains(previous.ToString())).IfNone(_name);
            string Name(ColumnDescriptor column) => toSeq(_previous[column.MemberName]).Find(name => pending.Contains(Former(name))).IfNone(column.ColumnName);
            Table table = new(target) { AddOnlyMigrations = true, PreserveIdentifierCase = true };
            _ = columns.Iter(row => table.AddColumn(new TableColumn(Name(row.Column), row.Type, preserveCase: true) {
                AllowNulls = row.Column.CanBeNull,
                IsAutoNumber = row.Column.IsIdentity,
                DefaultExpression = _defaults[row.Column.MemberName].LastOrDefault(),
                ComputedExpression = _stored[row.Column.MemberName].LastOrDefault(),
            }));
            Seq<string> keys = _keys.Map(Name);
            _ = keys.Iter(key => table.ModifyColumn(key).AsPrimaryKey());
            table.SetPrimaryKeyOrder(keys);
            _ = toSeq(specs.OfType<SchemaSpec<T>.Traffic>()).Iter(spec => ignore(spec.Workload switch {
                Workload.Hot => table.WithFillFactor(70).WithAutovacuum(vacuumThreshold: 1000, vacuumScaleFactor: 0d),
                Workload.AppendOnly => table.WithAutovacuum(insertThreshold: 100_000, insertScaleFactor: 0d),
            }));
            _ = window.Iter(range => table.Partitioning = new TimeWindow(Name(range.Key)));
            return table;
        }

        Table final = Build([]);
        string written = string.Join(", ", final.Columns.Where(static column => column.ComputedExpression is null).Select(static column => column.QuotedName));
        string storage = final.StorageParameters.Count is 0 ? "" : $" WITH ({string.Join(", ", toSeq(final.StorageParameters.Cast<DictionaryEntry>())
            .Map(static entry => string.Create(CultureInfo.InvariantCulture, $"{entry.Key} = {entry.Value}")))})";
        Set<string> retyped = toSet(toSeq(_retirements.OfType<Retirement<T>.RetypedColumn>()).Map(static old => old.Column.MemberName));
        Seq<SqlCheck> checks = retired
            + TypeHazards(columns.Filter(row => !retyped.Contains(row.Column.MemberName)))
            + columns.Filter(static row => !row.Column.IsPrimaryKey).Map(row => Required(row.Column))
            + columns.Filter(static row => row.Column.IsIdentity).Map(row => Numbered(row.Column))
            + columns
                .Filter(row => entity.ObjectType.Assembly == typeof(SqlInterpreter).Assembly && row.Column.GetDbDataType(completeDataType: true).DataType is DataType.Text)
                .Map(row => Altered(Has(Aliases(row.Column), "attcollation = '\"C\"'::regcollation"),
                    [$"ALTER COLUMN {Quoted(row.Column)} TYPE text COLLATE \"C\""], $"COALESCE(pg_relation_size({_oid}) > 0, false)"))
            + changes
            + [CatalogSpec.Stray(_name, _oid, changes.Map(static check => check.Target.Name))];
        return new TablePlan(
            final,
            pending => pending.IsEmpty ? final : Build(pending),
            extensions,
            checks,
            excluded,
            specs.Exists(static spec => spec is SchemaSpec<T>.Vector { Kind: VectorIndexKind.IvfFlat }) ? Some($"ANALYZE {_name}") : None,
            at => window.Match(
                Some: range => (toSeq(range.Policy.Window(at.ToDateTimeOffset())).Map(period => Windowed(written, storage, range.Key.ColumnName, period)),
                    Aged(range.Key.ColumnName, range.Policy.RetentionFloor(at.ToDateTimeOffset()).FormatSqlValue())),
                None: static () => ([], [])));
    }

    // --- [SPECS]

    private Fin<Seq<SqlCheck>> Lowered(SchemaSpec<T> spec)
        => spec switch {
            SchemaSpec<T>.Index { Name: var name, Kind: var kind, Columns: var columns, Where: var where, Descending: var descending, Include: var included } => (
                    Indexable(columns), Indexable(descending), Indexable(included), where.Traverse(filter => sources.Dialect.ToSql(entity, filter)).As())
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
                        kind is IndexKind.Unique or IndexKind.UniqueNullsNotDistinct ? "UNIQUE INDEX" : "INDEX")))
                .As(),
            SchemaSpec<T>.Statistics { Name: var name, Columns: var columns } => (
                    Fault.Unless(columns.Count >= 2, DataReason.Invalid, (entity.TableName, Statistics: name)), Indexable(columns))
                .Apply((_, held) => Seq(CatalogSpec.Statistics.Commented(CheckPhase.Define, _name, Sibling(name), _oid, $"ON {PostgresSources.Listed(held)}",
                    [$"DROP STATISTICS IF EXISTS {Sibling(name)}", $"CREATE STATISTICS {Sibling(name)} ON {PostgresSources.Listed(held)} FROM {_name}", $"ANALYZE {_name}"])))
                .As(),
            SchemaSpec<T>.Traffic or SchemaSpec<T>.Partitioned => Seq<SqlCheck>(),
            SchemaSpec<T>.Notices { Channel: var channel, Of: var watched } => (
                    channel.Match(static name => SqlCheck.Literal(name), field => Column(field).Map(static column => $"changed.{Quoted(column)}")),
                    watched.Traverse(Column).As(),
                    _keys.Last.ToFin(Fault.Of(DataReason.Invalid, (entity.TableName, Spec: spec.Name))))
                .Apply((raised, held, key) => {
                    string rows = $"SELECT {raised}::text, changed.{Quoted(key)}::text FROM changed";
                    string updated = held.IsEmpty
                        ? rows
                        : $"{rows} WHERE NOT EXISTS (SELECT 1 FROM former WHERE {string.Join(" AND ",
                            _keys.Map(static pk => $"former.{Quoted(pk)} = changed.{Quoted(pk)}")
                            + held.Map(static column => $"former.{Quoted(column)} IS NOT DISTINCT FROM changed.{Quoted(column)}"))})";
                    Seq<(string Event, string Tables, string Query)> triggers = [
                        ("insert", "NEW TABLE AS changed", rows), ("update", "OLD TABLE AS former NEW TABLE AS changed", updated), ("delete", "OLD TABLE AS changed", rows),
                    ];
                    return triggers
                        .Map(row => (
                            Name: $"{_name.Name}_notices_{row.Event}",
                            Body: $"AFTER {row.Event} ON {_name} REFERENCING {row.Tables} FOR EACH STATEMENT EXECUTE FUNCTION"
                                + $" {PostgresSchema.Raiser(sources.Address)}({SqlCheck.Literal(row.Query)})"))
                        .Map(trigger => CatalogSpec.Trigger.Commented(CheckPhase.Define, _name, Sibling(trigger.Name), _oid, trigger.Body,
                            [$"CREATE OR REPLACE TRIGGER {PostgresSources.Quote(trigger.Name)} {trigger.Body}"]));
                })
                .As(),
            SchemaSpec<T>.Bm25 { Name: var name, Columns: var columns, Config: var config } => Indexable(columns.Map(static column => column.Column))
                .Map(held => held.Map(column => Indexed(PostgresSchema.IndexName(name, column), $"bm25 ({Quoted(column)}) WITH (text_config = {SqlCheck.Literal(config)})"))),
            SchemaSpec<T>.Vector { Name: var name, Column: var column, Kind: var kind } vector => (Indexable([column]), PostgresSchema.OperatorClass(vector))
                .Apply((held, operators) => Seq(Indexed(
                    name,
                    $"{kind switch { VectorIndexKind.Hnsw => "hnsw", VectorIndexKind.IvfFlat => "ivfflat" }} ({PostgresSchema.Masked(vector, Quoted(held[0]))} {operators})",
                    lists: kind is VectorIndexKind.IvfFlat ? Some(PostgresSchema.Lists(_oid)) : None)))
                .As(),
            SchemaSpec<T>.Check { Name: var name, Condition: var condition } => sources.Dialect.ToSql(entity, condition)
                .Map(expression => Seq(Validated(CheckPhase.Define, name, $"CHECK ({expression})"))),
            SchemaSpec<T>.ForeignKey { Name: var name, Target: var target, Columns: var columns, OnDelete: var action, Period: var period } =>
                from held in Indexable(columns.Map(static pair => pair.From))
                from spanned in period.Traverse(pair => Column(pair.From)).As()
                let other = sources.Mapping.GetEntityDescriptor(target)
                from linked in (columns.Map(static pair => pair.To) + period.Map(static pair => pair.To).ToSeq()).Traverse(other.Described).As()
                from allowed in Fault.Unless(period.IsNone || action is DeleteAction.NoAction, DataReason.Invalid, (Key: name, Period: period, OnDelete: action))
                let indexed = specs.Exists(declared => declared is SchemaSpec<T>.Index {
                    Kind: IndexKind.BTree or IndexKind.Unique or IndexKind.UniqueNullsNotDistinct, Where.IsNone: true, Columns: var leading,
                } && leading.Take(held.Count).Map(static column => column.MemberName) == held.Map(static column => column.MemberName))
                let local = string.Join(", PERIOD ", PostgresSources.Listed(held).Cons(spanned.Map(Quoted).ToSeq()))
                let remote = string.Join(", PERIOD ", PostgresSources.Listed(linked.Take(held.Count)).Cons(linked.Skip(held.Count).Map(Quoted)))
                let fk = Validated(CheckPhase.Reference, name, $"FOREIGN KEY ({local}) REFERENCES {PostgresSources.Named(other)} ({remote}) ON DELETE {action switch {
                    DeleteAction.NoAction => "NO ACTION", DeleteAction.Restrict => "RESTRICT", DeleteAction.Cascade => "CASCADE", DeleteAction.SetNull => "SET NULL",
                }}")
                select indexed ? Seq(fk) : Seq(fk, Indexed($"ix_{name}", $"btree ({Names(held)})")),
            SchemaSpec<T>.TemporalUnique { Name: var name, Keys: var keys, Period: var period } => Indexable(keys.Add(period))
                .Map(held => $"UNIQUE ({PostgresSources.Listed(held)} WITHOUT OVERLAPS)")
                .Map(rule => Seq(Constrained(CheckPhase.Define, name, rule, $"ADD CONSTRAINT {PostgresSources.Quote(name)} {rule}"))),
            SchemaSpec<T>.Default { Column: var member, Expression: var expression } => Column(member).Map(column => Seq(
                Expressed(column, expression, $"SET DEFAULT {expression}",
                    $"{_oid} IS NOT NULL AND NOT {Has(Aliases(column))} AND EXISTS (SELECT 1 FROM pg_proc WHERE provolatile = 'v'"
                    + $" AND proname ~ '^\\w+$' AND {SqlCheck.Literal(expression)} ~* ('\\m' || proname || '\\s*\\('))"))),
            SchemaSpec<T>.Stored { Column: var member } => Column(member).Map(static _ => Seq<SqlCheck>()),
            SchemaSpec<T>.Computed { Column: var member, Expression: var expression } =>
                from column in Column(member)
                from type in Typed(column)
                select Seq(
                    Altered(Has(Aliases(column)), [$"ADD COLUMN {Quoted(column)} {type} GENERATED ALWAYS AS ({expression}) VIRTUAL"]),
                    Expressed(column, expression, $"SET EXPRESSION AS ({expression})")),
        };

    private string Former(string column) => $"{_name}.{PostgresSources.Quote(column)}";

    private Fin<SqlCheck> Retired(Retirement<T> retirement)
        => retirement switch {
            Retirement<T>.RenamedTable { From: var from } => SqlCheck.Unless(CheckPhase.Retire, Sibling(from), $"{Located(from)} IS NULL",
                [$"ALTER TABLE {Sibling(from)} RENAME TO {PostgresSources.Quote(_name.Name)}"],
                hazard: $"CASE WHEN {Located(_name.Name)} IS NOT NULL THEN 'rename would replace an existing table' END"),
            Retirement<T>.RenamedColumn { From: var from, To: var to } => Column(to).Map(column => SqlCheck.Unless(CheckPhase.Retire, _name, $"NOT {Has([from])}",
                [$"ALTER TABLE {_name} RENAME COLUMN {PostgresSources.Quote(from)} TO {Quoted(column)}"],
                hazard: $"CASE WHEN {Has([column.ColumnName])} THEN 'rename would replace an existing column' END",
                subject: Former(from))),
            Retirement<T>.DroppedColumn { Column: var name } => SqlCheck.Unless(CheckPhase.Retire, _name, $"NOT {Has([name])}",
                [$"ALTER TABLE {_name} DROP COLUMN {PostgresSources.Quote(name)}"]),
            Retirement<T>.RetypedColumn { Column: var member } =>
                from column in Column(member)
                from type in Typed(column)
                let target = SqlCheck.Literal(type)
                select SqlCheck.Unless(CheckPhase.Retire, _name,
                    $"NOT {Has(Aliases(column), $"(atttypid, atttypmod) IS DISTINCT FROM (to_regtype({target}), to_regtypemod({target}))")}",
                    [$"ALTER TABLE {_name} ALTER COLUMN {Quoted(column)} TYPE {type} USING {Quoted(column)}::{type}"], rewrites: "true"),
        };

    // --- [PARTITIONS]

    private Fin<(ColumnDescriptor Key, RollingWindowPolicy Policy)> Partitioned(SchemaSpec<T>.Partitioned partition)
        => from column in Column(partition.Column)
           from policy in TimeWindow.Policies.Find(partition.Period).ToFin(Fault.Of(DataReason.Invalid, (entity.TableName, partition.Period)))
           from bounded in Fault.Unless(_partitions.Count == 1 && partition.Ahead >= 0 && partition.Keep >= 0, DataReason.Invalid, (entity.TableName, partition))
           from fitting in Fault.Unless(
               column.IsPrimaryKey && !specs.Exists(other => other is SchemaSpec<T>.Bm25 or SchemaSpec<T>.Vector
                   || (other is SchemaSpec<T>.Index { Kind: IndexKind.Unique or IndexKind.UniqueNullsNotDistinct, Columns: var unique }
                       && !unique.Exists(held => held.MemberName == partition.Column.MemberName))),
               DataReason.Unsupported,
               (entity.TableName, Partitioned: partition.Column.MemberName))
           select (Key: column, Policy: policy(partition.Ahead, partition.Keep));

    private SqlCheck Windowed(string listed, string storage, string column, TimeWindowPartition period) {
        PostgresqlObjectName partition = Sibling(PostgresSources.Bounded($"{_name.Name}_{period.Suffix}"));
        (string from, string to) = (period.From.FormatSqlValue(), period.To.FormatSqlValue());
        string overflow = $"{Sibling($"{_name.Name}_default")}";
        string col = PostgresSources.Quote(column);
        return SqlCheck.Unless(CheckPhase.Partition, partition,
            $"EXISTS (SELECT 1 FROM pg_inherits WHERE inhrelid = {Located(partition.Name)} AND inhparent = {_oid})", [
                $"CREATE TABLE {partition} (LIKE {_name} INCLUDING DEFAULTS INCLUDING CONSTRAINTS INCLUDING GENERATED INCLUDING STORAGE){storage};"
                + $" WITH moved AS (DELETE FROM {overflow} WHERE {col} >= {from} AND {col} < {to} RETURNING {listed})"
                + $" INSERT INTO {partition} ({listed}) SELECT {listed} FROM moved;"
                + $" ALTER TABLE {_name} ATTACH PARTITION {partition} FOR VALUES FROM ({from}) TO ({to})",
            ],
            hazard: $"CASE WHEN {Located(partition.Name)} IS NOT NULL THEN 'partition name is in use by another relation' END");
    }

    private Seq<string> Aged(string column, string floor) {
        string overflow = $"{Sibling($"{_name.Name}_default")}";
        string col = PostgresSources.Quote(column);
        string expired = $"SELECT ctid FROM {overflow} WHERE {col} < {floor} FOR UPDATE SKIP LOCKED";
        return [
            $"SELECT inhrelid::regclass::text, greatest(reltuples, pg_stat_get_live_tuples(inhrelid), 0)::bigint, format('DROP TABLE %s', inhrelid::regclass)"
            + " FROM pg_inherits JOIN pg_class ON oid = inhrelid"
            + $" WHERE inhparent = {_oid} AND substring(pg_get_expr(relpartbound, inhrelid) FROM 'TO \\(''([^'']+)''\\)')::timestamptz <= {floor}",
            $"SELECT {SqlCheck.Literal(overflow)}, count(*), {SqlCheck.Literal($"DELETE FROM {overflow} WHERE ctid IN ({expired})")}"
            + $" FROM {overflow} WHERE {col} < {floor} HAVING count(*) > 0",
        ];
    }

    // --- [CHECKS]

    private PostgresqlObjectName Sibling(string name) => new(_name.Schema, name, SchemaUtils.IdentifierUsage.General);

    private string Located(string table) => SqlCheck.Regclass(PostgresSources.Qualified(entity, table));

    private static string Quoted(ColumnDescriptor column) => PostgresSources.Quote(column.ColumnName);

    private Seq<string> Aliases(ColumnDescriptor column) => column.ColumnName.Cons(toSeq(_previous[column.MemberName]));

    private string Has(Seq<string> columns, string condition = "true")
        => $"EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = {_oid} AND attname = ANY({SqlCheck.Listed(columns)}) AND NOT attisdropped AND {condition})";

    private SqlCheck Altered(string settled, Seq<string> actions, string rewrites = "false", string hazard = "NULL")
        => SqlCheck.Unless(CheckPhase.Define, _name, settled, actions.Map(action => $"ALTER TABLE {_name} {action}"), rewrites, hazard);

    private SqlCheck Expressed(ColumnDescriptor column, string expression, string action, string rewrites = "false")
        => SqlCheck.Unless(CheckPhase.Define, _name, Has(Aliases(column), $"col_description(attrelid, attnum) = {SqlCheck.Literal(expression)}"),
            [$"ALTER TABLE {_name} ALTER COLUMN {Quoted(column)} {action}", $"COMMENT ON COLUMN {_name}.{Quoted(column)} IS {SqlCheck.Literal(expression)}"], rewrites);

    private Seq<SqlCheck> TypeHazards(Seq<(ColumnDescriptor Column, string Type)> columns) {
        string rows = string.Join(", ", columns.Map(row
            => $"({SqlCheck.Literal(row.Column.ColumnName)}, {SqlCheck.Listed(Aliases(row.Column))}, {SqlCheck.Literal(row.Type)})"));
        return columns.IsEmpty ? [] : [
            new SqlCheck(CheckPhase.Define, _name,
                $"SELECT {SqlCheck.Literal(_name.ToString())}, ARRAY[]::text[], false, format('type of %I', expected.name)"
                + $" FROM (VALUES {rows}) AS expected(name, aliases, type) JOIN pg_attribute ON attname = ANY(expected.aliases)"
                + $" WHERE attrelid = {_oid} AND NOT attisdropped AND (atttypid, atttypmod) IS DISTINCT FROM (to_regtype(expected.type), to_regtypemod(expected.type))"),
        ];
    }

    private SqlCheck Numbered(ColumnDescriptor column) {
        string sequence = $"pg_get_serial_sequence({SqlCheck.Literal(_name.ToString())}, {SqlCheck.Literal(column.ColumnName)})";
        return SqlCheck.Unless(CheckPhase.Define, _name, Has(Aliases(column), "attidentity <> ''"), [
            $"ALTER TABLE {_name} ALTER COLUMN {Quoted(column)} ADD GENERATED BY DEFAULT AS IDENTITY;"
            + $" SELECT setval({sequence}, max({Quoted(column)})) FROM {_name} HAVING max({Quoted(column)}) > 0",
        ]);
    }

    private SqlCheck Required(ColumnDescriptor column) {
        string constraint = PostgresSources.Quote(PostgresSources.Bounded($"{entity.TableName}_{column.ColumnName}_not_null"));
        Seq<string> names = Aliases(column);
        string aliases = SqlCheck.Listed(names);
        string live = Has(names, "attnotnull");
        string missing = column.IsIdentity || _defaults.Contains(column.MemberName) || _stored.Contains(column.MemberName) ? "false" : "true";
        return Altered(
            column.CanBeNull ? $"NOT {live}" : live,
            column.CanBeNull
                ? [$"ALTER COLUMN {Quoted(column)} DROP NOT NULL"]
                : [$"ADD CONSTRAINT {constraint} NOT NULL {Quoted(column)} NOT VALID", $"VALIDATE CONSTRAINT {constraint}"],
            hazard: column.CanBeNull
                ? "NULL"
                : $"CASE WHEN {_oid} IS NULL THEN NULL WHEN (xpath('/row/held/text()', query_to_xml(format('SELECT EXISTS (SELECT 1 FROM %s WHERE %s) AS held', {_oid},"
                + $" COALESCE((SELECT format('%I IS NULL', attname) FROM pg_attribute WHERE attrelid = {_oid}"
                + $" AND attname = ANY({aliases}) AND NOT attisdropped LIMIT 1), '{missing}')),"
                + $" false, true, '')))[1]::text = 'true' THEN 'required column {SchemaUtils.EscapeLiteral(column.ColumnName)} holds no value on existing rows' END");
    }

    private SqlCheck Validated(CheckPhase phase, string name, string rule)
        => Constrained(phase, name, rule, $"ADD CONSTRAINT {PostgresSources.Quote(name)} {rule} NOT VALID", $"VALIDATE CONSTRAINT {PostgresSources.Quote(name)}");

    private SqlCheck Constrained(CheckPhase phase, string name, string rule, string create, params Seq<string> actions)
        => CatalogSpec.Constraint.Commented(phase, _name, Sibling(name), _oid, rule,
            $"ALTER TABLE {_name} DROP CONSTRAINT IF EXISTS {PostgresSources.Quote(name)}, {create}".Cons(actions.Map(action => $"ALTER TABLE {_name} {action}")));

    private SqlCheck Indexed(string name, string shape, string kind = "INDEX", Option<string> lists = default) {
        string declared = $"{kind} USING {shape}";
        PostgresqlObjectName subject = Sibling(name);
        PostgresqlObjectName next = Sibling(PostgresSources.Bounded($"{name}_next"));
        string create = PostgresSources.Quote(next.Name);
        string concurrent = _partitions.IsEmpty ? "CONCURRENTLY " : "";
        string build = _partitions.IsEmpty
            ? SqlCheck.Literal($"CREATE {kind} CONCURRENTLY {create} ON {_name} USING {shape}")
                + lists.Map(static fitting => $" || ' WITH (lists = ' || {fitting}::text || ')'").IfNone("")
            : SqlCheck.Literal($"CREATE {kind} {create} ON ONLY {_name} USING {shape}");
        string leaves = _partitions.IsEmpty ? ""
            : $" || ARRAY(SELECT step FROM pg_partition_tree({_oid}) AS leaf"
            + " JOIN pg_class AS lc ON lc.oid = leaf.relid JOIN pg_namespace AS ln ON ln.oid = lc.relnamespace"
            + $" CROSS JOIN LATERAL (SELECT md5(concat_ws(':', {SqlCheck.Literal(name)}, leaf.relid::oid,"
            + $" COALESCE({SqlCheck.Regclass(subject.ToString())}::oid, 0))) AS idx) AS part"
            + " CROSS JOIN LATERAL (VALUES (1, format('DROP INDEX CONCURRENTLY IF EXISTS %I.%I', ln.nspname, idx)),"
            + $" (2, format('CREATE %s CONCURRENTLY %I ON %s USING %s', {SqlCheck.Literal(kind)}, idx, leaf.relid, {SqlCheck.Literal(shape)})),"
            + $" (3, format('ALTER INDEX %s ATTACH PARTITION %I.%I', {SqlCheck.Literal(next.ToString())}, ln.nspname, idx))"
            + " ) AS build(ord, step) WHERE leaf.isleaf ORDER BY leaf.relid, ord)";
        Seq<string> replace = [
            $"DROP INDEX {concurrent}IF EXISTS {subject}",
            $"ALTER INDEX {next} RENAME TO {PostgresSources.Quote(name)}",
            CatalogSpec.Index.Comment(_name, subject, declared),
        ];
        string conflict = $"SELECT 1 FROM pg_index WHERE indexrelid IN ({SqlCheck.Regclass(subject.ToString())}, {SqlCheck.Regclass(next.ToString())})"
            + $" AND indrelid IS DISTINCT FROM {_oid}";
        return new(CheckPhase.Define, subject,
            $"SELECT {SqlCheck.Literal(subject.ToString())}, ARRAY[{SqlCheck.Literal($"DROP INDEX {concurrent}IF EXISTS {next}")}, {build}]"
            + $"{leaves} || {SqlCheck.Listed(replace)}, false, CASE WHEN EXISTS ({conflict}) THEN 'index name belongs to another table' END"
            + $" WHERE ({CatalogSpec.Index.Settled(_oid, subject, declared)}) IS NOT TRUE");
    }

    // --- [COLUMNS]

    private static string Names(Seq<ColumnDescriptor> columns, Seq<ColumnDescriptor> descending = default)
        => string.Join(", ", columns.Map(column => descending.Exists(reversed => ReferenceEquals(reversed, column)) ? $"{Quoted(column)} DESC" : Quoted(column)));

    private Fin<ColumnDescriptor> Column(ColumnRef<T> column) => entity.Described(column.MemberName);

    private Fin<Seq<ColumnDescriptor>> Indexable(Seq<ColumnRef<T>> columns)
        => Fault.Unless(!columns.Exists(column => _virtual.Contains(column.MemberName)), DataReason.Unsupported, (entity.TableName, Virtual: _virtual))
            .Bind(_ => columns.Traverse(Column).As());

    private Fin<string> Typed(ColumnDescriptor column)
        => (specs.Choose(spec => spec is SchemaSpec<T>.Vector { Column.MemberName: var member, Dimensions: var dimensions }
                    && string.Equals(member, column.MemberName, StringComparison.Ordinal)
                ? Some(string.Create(CultureInfo.InvariantCulture, $"vector({dimensions})")) : None).Head
            || Some(column.GetDbDataType(completeDataType: true))
                .Filter(static type => type.DataType is not DataType.Undefined || type.DbType is { Length: > 0 })
                .Map(type => PostgresSources.Provider.CreateSqlBuilder(sources.Mapping, sources.Options).BuildDataType(new StringBuilder(), type).ToString()))
            .ToFin(Fault.Of(DataReason.Invalid, (entity.TableName, column.ColumnName, column.DataType)));
}

file sealed class PostgresMaintenance(PostgresSources sources, Seq<TablePlan> tables, MaintenanceMode mode, Retention retention,
    Func<SqlAccess, Func<DataConnection, IO<Seq<Finding>>>, IO<Seq<Finding>>> read) {
    private const long MinimumBytes = 1 << 20;

    internal IO<Seq<MaintenanceStep>> Run(DataConnection db, Instant at) {
        Seq<string> relations = tables.Map(static plan => plan.Table.Identifier.ToString())
            + toSeq(sources.Events.Storage.AllObjects().OfType<Table>()).Map(static table => table.Identifier.ToString());
        string kept = "SELECT unnest(to_regclass(root) || ARRAY(SELECT relid FROM pg_partition_tree(to_regclass(root))))"
            + $" FROM unnest({SqlCheck.Listed(relations)}) AS root";
        string silent = retention.SilentSubscribers.Match(
            Some: span => $"(database = current_database() AND starts_with(slot_name, {SqlCheck.Literal(PostgresSources.Slot(sources.Address, ""))})"
                + $" AND inactive_since <= {(at - span).ToDateTimeOffset().FormatSqlValue()})",
            None: static () => "false");
        return from probe in IO.liftAsync(env => db.QueryToArrayAsync(
                   static row => (StatTuple: row.GetBoolean(0), TextSearch: row.GetBoolean(1)),
                   "SELECT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pgstattuple')"
                   + " AND COALESCE(has_function_privilege(to_regprocedure('pgstatindex(regclass)'), 'EXECUTE'), false)"
                   + " AND COALESCE(has_function_privilege(to_regprocedure('pgstattuple_approx(regclass)'), 'EXECUTE'), false),"
                   + " EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_textsearch')"
                   + " AND COALESCE(has_function_privilege(to_regprocedure('bm25_needs_compaction(regclass)'), 'EXECUTE'), false)"
                   + " AND COALESCE(has_function_privilege(to_regprocedure('bm25_compact(regclass)'), 'EXECUTE'), false)",
                   env.Token))
               from done in Changes(at, kept, silent, probe[0]).MapM(change => Apply(db, change))
               from found in Findings(kept, silent, probe[0]).MapM(finding => Observe(db, finding))
               select done.Flatten() + found.Flatten();
    }

    private IO<Seq<MaintenanceStep>> Apply(DataConnection db, (Func<MaintenanceCommand, MaintenanceStep> Step, Seq<string> Queries) change) {
        IO<MaintenanceStep> Execute(MaintenanceCommand row)
            => mode switch {
                MaintenanceMode.Inspect => IO.pure(change.Step(row)),
                MaintenanceMode.Apply => PostgresInterpreter.Run(db, row.Statement).Map(count => change.Step(count < 0 ? row : row with { Count = count })) | @catch(
                    static error => error.HasException<PostgresException>(),
                    error => IO.pure<MaintenanceStep>(new MaintenanceStep.Finding(row.Subject, error.Message, row.Statement))),
            };
        return PostgresInterpreter.QueryUnion<MaintenanceCommand>(db, change.Queries).Bind(rows => rows.MapM(Execute));
    }

    private IO<Seq<MaintenanceStep>> Observe(DataConnection db, (Seq<SqlAccess> Observers, Seq<string> Queries) finding) {
        IO<Seq<Finding>> Query(DataConnection connection) => PostgresInterpreter.QueryUnion<Finding>(connection, finding.Queries);
        IO<Seq<Finding>> Inspect(SqlAccess access) => access is SqlAccess.Direct ? Query(db) : read(access, Query);
        return finding.Observers.MapM(Inspect).Map(static seen => seen.Tail
            .Map(static rows => toSet(rows.Map(static row => row.Subject)))
            .Fold(seen[0], static (held, subjects) => held.Filter(row => subjects.Contains(row.Subject)))
            .Map<MaintenanceStep>(static row => new MaintenanceStep.Finding(row.Subject, row.Reason, Optional(row.Remedy))));
    }

    private Seq<(Func<MaintenanceCommand, MaintenanceStep> Step, Seq<string> Queries)> Changes(Instant at, string kept, string silent,
        (bool StatTuple, bool TextSearch) features) {
        Seq<string> extensions = tables.Bind(static table => table.Extensions).Distinct();
        Seq<(Seq<SqlCheck> Ahead, Seq<string> Aged)> windows = tables.Map(table => table.Periods(at)).Strict();
        string drop = SqlCheck.Literal($"SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE NOT active AND {silent} AND slot_name = ");
        return [
            (static row => new MaintenanceStep.Created(row.Subject), windows
                .Bind(static window => window.Ahead)
                .Map(static check => $"SELECT subject, 1::bigint, array_to_string(sql, ';') FROM ({check.Query}) AS missing(subject, sql, rewrites, hazard)")),
            (static row => new MaintenanceStep.Removed(row.Subject, row.Count), [
                .. windows.Bind(static window => window.Aged),
                $"SELECT slot_name, 1::bigint, {drop} || quote_literal(slot_name) FROM pg_replication_slots WHERE NOT active AND {silent}",
                "SELECT indexrelid::regclass::text, 1::bigint, format('DROP INDEX CONCURRENTLY %s', indexrelid::regclass)"
                + $" FROM pg_index JOIN pg_class ON oid = indexrelid WHERE indrelid IN ({kept}) AND NOT indisvalid AND relname ~ '_cc(new|old)[0-9]*$'"
                + " AND NOT EXISTS (SELECT 1 FROM pg_stat_progress_create_index WHERE index_relid = oid)",
            ]),
            (static row => new MaintenanceStep.Rebuilt(row.Subject), [
                "SELECT name, 1::bigint, format('ALTER EXTENSION %I UPDATE', name) FROM pg_available_extensions"
                + $" WHERE name = ANY({SqlCheck.Listed(extensions)}) AND installed_version <> default_version",
                "SELECT indexrelid::regclass::text, 1::bigint, format('REINDEX INDEX CONCURRENTLY %s', indexrelid::regclass)"
                + " FROM pg_index JOIN pg_class ON oid = indexrelid JOIN pg_am ON pg_am.oid = relam"
                + $" WHERE indrelid IN ({kept}) AND relkind = 'i'"
                + " AND NOT EXISTS (SELECT 1 FROM pg_stat_progress_create_index WHERE index_relid = indexrelid)"
                + " AND ((NOT indisvalid AND relname !~ '_cc(new|old)[0-9]*$')"
                + (features.StatTuple
                    ? $" OR CASE WHEN indisvalid AND amname = 'btree' AND pg_relation_size(indexrelid) > {MinimumBytes}"
                        + " THEN (pgstatindex(indexrelid)).avg_leaf_density < 50 ELSE false END)"
                    : ")"),
                .. features.TextSearch
                    ? Seq("SELECT indexrelid::regclass::text, 1::bigint, format('SELECT bm25_compact(%L::regclass)', indexrelid::regclass)"
                        + " FROM pg_index JOIN pg_class ON oid = indexrelid JOIN pg_am ON pg_am.oid = relam"
                        + $" WHERE indrelid IN ({kept}) AND CASE WHEN amname = 'bm25' THEN bm25_needs_compaction(indexrelid) ELSE false END")
                    : [],
            ]),
        ];
    }

    private Seq<(Seq<SqlAccess> Observers, Seq<string> Queries)> Findings(string kept, string silent, (bool StatTuple, bool TextSearch) features) {
        string limit = PostgresInterpreter.Milliseconds(sources.Address.Limits.Transaction);
        string prefixMatch = string.Join(" AND ", Seq("indkey::int2[]", "indoption::int2[]", "indclass::oid[]", "indcollation::oid[]")
            .Map(static col => $"(wide.{col})[0:narrow.indnatts - 1] = (narrow.{col})[0:narrow.indnatts - 1]"));
        return [
            ([SqlAccess.Direct], [
                "SELECT db.datname, issue.reason, issue.remedy FROM pg_database AS db CROSS JOIN LATERAL (VALUES"
                + " (greatest(age(db.datfrozenxid), mxid_age(db.datminmxid)) > 2 * current_setting('autovacuum_freeze_max_age')::bigint,"
                + " format('oldest transaction id is %s transactions old, past twice autovacuum_freeze_max_age', greatest(age(db.datfrozenxid), mxid_age(db.datminmxid))),"
                + " 'VACUUM (FREEZE)'),"
                + " (db.datname = current_database() AND db.datcollversion <> pg_database_collation_actual_version(db.oid),"
                + " format('text was sorted by collation version %s and is now sorted by %s', db.datcollversion, pg_database_collation_actual_version(db.oid)),"
                + " format('REINDEX DATABASE CONCURRENTLY %1$I; ALTER DATABASE %1$I REFRESH COLLATION VERSION', db.datname)),"
                + " (db.datname = current_database() AND db.datlocprovider <> 'b' AND db.datcollate NOT IN ('C', 'POSIX'),"
                + " format('collation %s is not in C order, so no index serves a prefix scan of an entity column', db.datcollate),"
                + " format('CREATE DATABASE %I LOCALE_PROVIDER builtin BUILTIN_LOCALE ''C.UTF-8'' TEMPLATE template0', db.datname || '_c'))"
                + " ) AS issue(hit, reason, remedy) WHERE issue.hit",
                "SELECT collname, format('text was sorted by version %s and is now sorted by %s', collversion, pg_collation_actual_version(oid)),"
                + " format('REINDEX DATABASE CONCURRENTLY %I; ALTER COLLATION %s REFRESH VERSION', current_database(), oid::regcollation)"
                + $" FROM pg_collation WHERE collversion <> pg_collation_actual_version(oid) AND oid IN (SELECT attcollation FROM pg_attribute WHERE attrelid IN ({kept}))",
                "WITH slots AS (SELECT * FROM pg_replication_slots)"
                + " SELECT slot_name, coalesce('lost its place: ' || invalidation_reason,"
                + " format('read by nobody since %s and keeps %s of WAL', inactive_since, pg_size_pretty(pg_current_wal_lsn() - restart_lsn))),"
                + " format('SELECT pg_drop_replication_slot(%L)', slot_name) FROM slots"
                + $" WHERE NOT active AND (database IS NULL OR database = current_database()) AND NOT {silent}"
                + " UNION ALL SELECT 'max_replication_slots', format('%s of %s slots are taken, so a new subscriber or standby is refused',"
                + " count(*), current_setting('max_replication_slots')), format('ALTER SYSTEM SET max_replication_slots = %s', 2 * count(*))"
                + " FROM slots HAVING count(*) >= current_setting('max_replication_slots')::bigint"
                + " UNION ALL SELECT 'synchronized_standby_slots', 'a feed can confirm changes that a standby has yet to receive, and lose them in a failover',"
                + " format('ALTER SYSTEM SET synchronized_standby_slots = %L', string_agg(slot_name, ', '))"
                + " FROM slots WHERE slot_type = 'physical' AND active AND current_setting('synchronized_standby_slots') = ''"
                + " AND EXISTS (SELECT 1 FROM slots WHERE failover) HAVING count(*) > 0",
                $"SELECT format('%s %s', application_name, pid), format('in one transaction since %s, past a limit of {limit}, and now %s', xact_start, state),"
                + " format('SELECT pg_terminate_backend(%s)', pid) FROM pg_stat_activity"
                + $" WHERE datname = current_database() AND backend_type = 'client backend' AND pid <> pg_backend_pid() AND xact_start < now() - interval '{limit}'",
                "SELECT gid, format('prepared since %s and holds its locks', prepared), format('ROLLBACK PREPARED %L', gid)"
                + " FROM pg_prepared_xacts WHERE database = current_database()",
                "SELECT 'pg_notify', format('%s%% of its queue is full, as a listener sits in an open transaction', round(100 * pg_notification_queue_usage())), NULL"
                + " WHERE pg_notification_queue_usage() > 0.5",
                "SELECT narrow.indexrelid::regclass::text, format('its columns also open %s', string_agg(wide.indexrelid::regclass::text, ', ')),"
                + " format('DROP INDEX %s%s', CASE held.relkind WHEN 'i' THEN 'CONCURRENTLY ' ELSE '' END, narrow.indexrelid::regclass)"
                + " FROM pg_index AS narrow JOIN pg_index AS wide ON wide.indrelid = narrow.indrelid AND wide.indexrelid <> narrow.indexrelid"
                + " JOIN pg_class AS held ON held.oid = narrow.indexrelid JOIN pg_class AS other ON other.oid = wide.indexrelid AND other.relam = held.relam"
                + $" WHERE narrow.indrelid IN ({kept}) AND NOT held.relispartition AND NOT narrow.indisunique AND narrow.indisvalid AND wide.indisvalid"
                + " AND narrow.indnatts <= wide.indnkeyatts AND coalesce(narrow.indpred, narrow.indexprs, wide.indpred, wide.indexprs) IS NULL"
                + $" AND (narrow.indnatts < wide.indnatts OR wide.indisunique OR narrow.indexrelid > wide.indexrelid) AND {prefixMatch}"
                + " GROUP BY narrow.indexrelid, held.relkind",
                "SELECT DISTINCT CASE WHEN stats.empty THEN indrelid::regclass::text ELSE indexrelid::regclass::text END,"
                + " CASE WHEN stats.empty THEN format('no row statistics for %s, so ivfflat lists cannot be sized', indrelid::regclass)"
                + " ELSE format('trained for %s lists, and %s fit its rows', held.lists, fit.lists) END,"
                + " CASE WHEN stats.empty THEN format('ANALYZE %s', indrelid::regclass)"
                + " ELSE format('ALTER INDEX %1$s SET (lists = %2$s); REINDEX INDEX CONCURRENTLY %1$s', indexrelid::regclass, fit.lists) END"
                + " FROM pg_index JOIN pg_class AS idx ON idx.oid = indexrelid JOIN pg_class AS tbl ON tbl.oid = indrelid JOIN pg_am ON pg_am.oid = idx.relam,"
                + " LATERAL (SELECT tbl.reltuples <= 0 AND pg_relation_size(indrelid) > 0 AS empty) AS stats,"
                + $" LATERAL (SELECT {PostgresSchema.Trained("indexrelid")} AS lists) AS held, LATERAL (SELECT {PostgresSchema.Lists("indrelid")} AS lists) AS fit"
                + $" WHERE indrelid IN ({kept}) AND amname = 'ivfflat'"
                + " AND (stats.empty OR (tbl.reltuples > 0 AND fit.lists NOT BETWEEN held.lists / 2 AND held.lists * 2))",
                Misset(
                    ("autovacuum", "off", "dead rows and old transaction ids are never reclaimed", "on"),
                    ("track_counts", "off", "autovacuum sees no change and never runs", "on"),
                    ("fsync", "off", "a crash loses committed writes", "on"),
                    ("full_page_writes", "off", "a crash leaves torn pages", "on"),
                    ("wal_level", "minimal", "no standby and no subscriber can follow this server", "replica"),
                    ("max_slot_wal_keep_size", "-1", "one silent subscriber keeps WAL until the disk is full", "64GB"),
                    ("idle_replication_slot_timeout", "0", "an abandoned subscriber is kept forever", "30d")),
                features.StatTuple
                    ? $"WITH heaps AS MATERIALIZED (SELECT oid FROM pg_class WHERE oid IN ({kept}) AND relkind = 'r' AND pg_relation_size(oid) > {MinimumBytes})"
                        + " SELECT oid::regclass::text, format('%s%% dead or free space in %s', round(dead_tuple_percent + approx_free_percent),"
                        + " pg_size_pretty(pg_relation_size(oid))), format('REPACK (CONCURRENTLY, ANALYZE) %s', oid::regclass)"
                        + " FROM heaps, LATERAL pgstattuple_approx(oid) WHERE dead_tuple_percent + approx_free_percent > 50"
                    : "SELECT 'pgstattuple', 'pgstattuple is absent or inaccessible, so heap and b-tree bloat cannot be measured',"
                        + " 'CREATE EXTENSION pgstattuple; GRANT pg_stat_scan_tables TO ' || quote_ident(current_user)",
            ]),
            ([SqlAccess.Direct, SqlAccess.Read], [
                "SELECT root::text, format('%s written on every change and never read since %s', pg_size_pretty(sum(pg_relation_size(indexrelid))),"
                + " coalesce(max(stats_reset)::text, 'it was made')), format('DROP INDEX %s%s', CASE relkind WHEN 'i' THEN 'CONCURRENTLY ' ELSE '' END, root)"
                + " FROM pg_index JOIN pg_stat_user_indexes USING (indexrelid)"
                + " CROSS JOIN LATERAL (SELECT coalesce(pg_partition_root(indexrelid), indexrelid::regclass) AS root) AS tree"
                + " JOIN pg_class ON oid = tree.root"
                + $" WHERE indrelid IN ({kept}) AND NOT indisunique AND indisvalid"
                + " AND NOT EXISTS (SELECT 1 FROM pg_constraint WHERE contype = 'f' AND conrelid = indrelid AND conkey[1] = indkey[0])"
                + $" GROUP BY root, relkind HAVING sum(idx_scan) = 0 AND sum(pg_relation_size(indexrelid)) > {MinimumBytes}",
            ]),
            ([SqlAccess.Write], [
                "SELECT current_user::text, 'no limit ends an idle or endless transaction of this role, which then holds its locks and stops vacuum',"
                + $" {string.Join(" || '; ' || ", PostgresSchema.Limits(sources.Address.Limits)
                    .Map(static row => $"format('ALTER ROLE %I SET {row.Name} = %L', current_user, '{row.Value}')"))}"
                + " WHERE '0' IN (current_setting('idle_in_transaction_session_timeout'), current_setting('transaction_timeout'))",
            ]),
            ([SqlAccess.Read], [
                $"SELECT * FROM ({Misset(
                    ("sync_replication_slots", "off", "a subscriber loses its place in a failover to this standby", "on"),
                    ("hot_standby_feedback", "off", "vacuum on its primary cancels long reads here, and subscribers are never carried over", "on"))})"
                + " AS misset WHERE pg_is_in_recovery()",
            ]),
        ];
    }

    private static string Misset(params Seq<(string Name, string Setting, string Reason, string Value)> rules) {
        string rows = string.Join(", ", rules.Map(static rule => $"({string.Join(", ", Seq(rule.Name, rule.Setting, rule.Reason, rule.Value).Map(SqlCheck.Literal))})"));
        return $"SELECT pg_settings.name, rule.reason, format('ALTER SYSTEM SET %s = %L', pg_settings.name, rule.value)"
            + $" FROM pg_settings JOIN (VALUES {rows}) AS rule(name, setting, reason, value) ON rule.name = pg_settings.name AND rule.setting = pg_settings.setting";
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PostgresSchema {
    private static readonly PostgresqlMigrator s_migrator = new() { BuildIndexesConcurrentlyOnAlter = true };
    private static readonly DefaultMigrationLogger s_silent = new(TextWriter.Null);

    // --- [SEARCH]

    internal static string IndexName(string spec, ColumnDescriptor column) => $"{spec}_{column.ColumnName}";

    internal static (string Class, string Exact) Operators(VectorMetric metric)
        => metric switch { VectorMetric.Cosine => ("cosine", "<=>"), VectorMetric.L2 => ("l2", "<->"), VectorMetric.InnerProduct => ("ip", "<#>") };

    internal static string Lists(string table)
        => $"COALESCE((SELECT greatest(1, least(32768, CASE WHEN held <= 1000000 THEN held / 1000 ELSE sqrt(held) END))::bigint FROM ({Rows(table)}) AS stored(held)), 1)";

    internal static string Probes(string index, string table, int depth)
        => string.Create(CultureInfo.InvariantCulture,
            $"SELECT ceil(least(lists, greatest(sqrt(lists), {depth} * lists / greatest(held, 1))))::bigint"
            + $" FROM (SELECT {Trained(index)}::float8, held FROM ({Rows(table)}) AS stored(held)) AS trained(lists, held)");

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

    internal static string Trained(string index)
        => $"COALESCE((SELECT option_value::bigint FROM pg_class, pg_options_to_table(reloptions) WHERE oid = {index} AND option_name = 'lists'), 100)";

    private static string Rows(string table) => $"SELECT greatest(reltuples, pg_stat_get_live_tuples(oid), 0)::float8 FROM pg_class WHERE oid = {table}";

    // --- [NOTICES]

    internal static PostgresqlObjectName Raiser(PostgresAddress address) => new(address.DatabaseSchema, "raise_notices", SchemaUtils.IdentifierUsage.Function);

    private static Function Raising(PostgresAddress address) {
        string channel = SqlCheck.Literal(PostgresSources.Channel(address));
        string body = $$"""
            CREATE OR REPLACE FUNCTION {{Raiser(address)}}() RETURNS trigger LANGUAGE plpgsql AS $function$
            DECLARE scope text; body text;
            BEGIN
                FOR scope, body IN EXECUTE format($query$
                    SELECT to_json(channel)::text || E'\n', CASE count(*) WHEN 1 THEN json_build_object('k', min(key), 'o', %L)::text ELSE '' END
                    FROM (%s) AS changed(channel, key) GROUP BY channel
                    $query$, CASE TG_OP WHEN 'DELETE' THEN '{{nameof(ChangeKind.Deleted)}}' ELSE '{{nameof(ChangeKind.Upserted)}}' END, TG_ARGV[0])
                LOOP
                    PERFORM pg_notify({{channel}}, CASE
                        WHEN octet_length(scope || body) < 8000 THEN scope || body
                        WHEN octet_length(scope) < 8000 THEN scope
                        ELSE ''
                    END);
                    IF current_setting('effective_wal_level') = 'logical' THEN PERFORM pg_logical_emit_message(true, {{channel}}, scope || body); END IF;
                END LOOP;
                RETURN NULL;
            END
            $function$;
            """;
        return new(Raiser(address), body);
    }

    // --- [RECONCILIATION]

    internal static Fin<Func<DataConnection, Instant, IO<Seq<SchemaStep>>>> Reconcile(PostgresSources sources, SchemaMode mode)
        => Read(sources).Map(Func<DataConnection, Instant, IO<Seq<SchemaStep>>> (tables) => (db, at) => {
            NpgsqlConnection connection = (NpgsqlConnection)db.OpenDbConnection();
            Seq<ISchemaObject> extensions = tables.Bind(static table => table.Extensions).Distinct().Map(static ISchemaObject (name) => new Extension(name));
            Seq<ISchemaObject> events = [Raising(sources.Address), .. sources.Events.Storage.AllObjects()];
            Seq<Table> final = tables.Map(static plan => plan.Table);
            Seq<ISchemaObject> Objects(Seq<Table> declared) => [.. extensions, .. declared, .. events];
            Seq<ISchemaObject> objects = Objects(final);
            string feed = PostgresSources.Channel(sources.Address);
            Seq<SqlCheck> checks = [
                .. tables.Bind(table => table.Periods(at).Ahead),
                .. tables.Bind(static table => table.Checks),
                .. sources.Schema.RetiredTables.Map(name => {
                    PostgresqlObjectName target = PostgresqlIdentifierRules.General.SplitQualifiedName(name) is [var schema, var table]
                        ? new(schema, table, SchemaUtils.IdentifierUsage.General)
                        : new(sources.Address.DatabaseSchema, name, SchemaUtils.IdentifierUsage.General);
                    return SqlCheck.Unless(CheckPhase.Retire, target, $"{SqlCheck.Regclass(target.ToString())} IS NULL", [$"DROP TABLE {target}"]);
                }),
                SqlCheck.Unless(CheckPhase.Reference, new PostgresqlObjectName(sources.Address.DatabaseSchema, feed, SchemaUtils.IdentifierUsage.General),
                    $"EXISTS (SELECT 1 FROM pg_publication WHERE pubname = {SqlCheck.Literal(feed)})", [$"CREATE PUBLICATION {PostgresSources.Quote(feed)}"]),
                .. sources.Address.ApplicationRole.Map(role => Granted(sources.Address, role, objects)).ToSeq(),
            ];
            ILookup<CheckPhase, string> phases = checks.ToLookup(static check => check.Phase, static check => check.Query);
            Seq<string> partitions = toSeq(phases[CheckPhase.Partition]);
            Seq<string> definitions = toSeq(phases[CheckPhase.Define]);
            Seq<string> references = toSeq(phases[CheckPhase.Reference]);

            IO<SchemaMigration> Determine(Seq<ISchemaObject> schema) => IO.liftAsync(env => SchemaMigration.DetermineAsync(connection, s_migrator, env.Token, [.. schema]));

            IO<Seq<SchemaStep>> RunRows(Seq<PlanRow> rows)
                => from ready in IO.lift(StoreSchema.Gate(mode, rows.Bind(static row => row.ToSteps())))
                   from executed in rows.Bind(static row => toSeq(row.Sql)).MapM(sql => PostgresInterpreter.Run(db, sql))
                   select ready;

            IO<Seq<SchemaStep>> RunPhase(Seq<string> queries) => PostgresInterpreter.QueryUnion<PlanRow>(db, queries).Bind(RunRows);

            IO<Seq<SchemaStep>> Apply(Seq<PlanRow> before, SchemaMigration dry)
                => from changed in RunRows(before)
                   from migration in before.IsEmpty ? IO.pure(dry) : Determine(objects)
                   from migrated in IO.lift(StoreSchema.Gate(mode, Steps(migration, toHashMap(final.Zip(tables)))))
                   from applied in when(migration.Difference is not SchemaPatchDifference.None,
                       IO.liftAsync(env => s_migrator.ApplyAllAsync(connection, migration, AutoCreate.CreateOrUpdate, s_silent, env.Token).ToUnit()))
                   from created in RunPhase(partitions)
                   from analyzed in tables.Choose(static table => table.Analyze).MapM(sql => PostgresInterpreter.Run(db, sql))
                   from indexed in RunPhase(definitions)
                   from linked in RunPhase(references)
                   from reloaded in sources.Reloaded()
                   select changed + migrated + created + indexed + linked;

            return from retired in PostgresInterpreter.QueryUnion<PlanRow>(db, toSeq(phases[CheckPhase.Retire]))
                   let pending = toSet(retired.Map(static row => row.Subject))
                   let live = tables.Map(table => table.Live(pending)).Strict()
                   let plans = toHashMap(live.Zip(tables))
                   from dry in Determine(pending.IsEmpty ? objects : Objects(live))
                   let before = retired + toSeq(dry.Deltas.OfType<TableDelta>()).Choose(delta => Repartition(delta, plans))
                   from tail in PostgresInterpreter.QueryUnion<PlanRow>(db, partitions + definitions + references)
                   let planned = before.Bind(static row => row.ToSteps()) + Steps(dry, plans) + tail.Bind(static row => row.ToSteps())
                   from allowed in IO.lift(StoreSchema.Gate(mode, planned))
                   from result in mode is SchemaMode.PlanOnly || allowed.IsEmpty ? IO.pure(allowed) : Apply(before, dry)
                   select result;
        });

    private static Fin<Seq<TablePlan>> Read(PostgresSources sources) => sources.Schema.Entities(new TableReader(sources)).Traverse(identity).As();

    private static Option<PlanRow> Repartition(TableDelta delta, HashMap<Table, TablePlan> plans)
        => delta is { PartitionDelta: PartitionDelta.Rebuild, Actual: { } actual }
            ? plans.Find(delta.Expected).Map(plan => plan.Repartition(delta.Expected, actual, toSeq(plans.Values), s_migrator))
            : None;

    private static Seq<SchemaStep> Steps(SchemaMigration migration, HashMap<Table, TablePlan> plans)
        => toSeq(migration.Deltas).Bind(delta => Changes(delta, plans));

    private static Seq<SchemaStep> Changes(ISchemaObjectDelta delta, HashMap<Table, TablePlan> plans) {
        string name = delta.SchemaObject.Identifier.ToString();
        Option<TablePlan> plan = delta.SchemaObject is Table declared ? plans.Find(declared) : None;
        Seq<SchemaStep> missing = delta is TableDelta { Actual: { } live } table && plan.IsSome
            ? toSeq(live.Columns).Filter(column => table.Expected.ColumnFor(column.Name) is null && !plan.Exists(held => held.Excluded.Contains(column.Name)))
                .Map<SchemaStep>(column => new SchemaStep.Hazard(name, $"column {column.Name} is no longer declared"))
            : [];
        using StringWriter writer = new(CultureInfo.InvariantCulture);
        bool partitioned = delta is TableDelta { PartitionDelta: PartitionDelta.Rebuild } && plan.IsSome;
        _ = delta.Difference is SchemaPatchDifference.Invalid or SchemaPatchDifference.None || partitioned ? unit : ignore(s_migrator.WriteUpdate(writer, delta));
        bool rewritten = delta is TableDelta { Actual: { } existing } changed && changed.Expected.Columns.Any(column => column.ComputedExpression is { Length: > 0 } stored
            && !(existing.ColumnFor(column.Name)?.ComputedExpression is { } held
                && string.Equals(TableCheckConstraint.Canonicalize(stored), TableCheckConstraint.Canonicalize(held), StringComparison.Ordinal)));
        return delta.Difference switch {
            SchemaPatchDifference.Invalid => Seq<SchemaStep>(new SchemaStep.Hazard(name, (delta as ISchemaObjectDeltaWithReason)?.InvalidReason ?? "invalid schema change")),
            SchemaPatchDifference.Create => Seq<SchemaStep>(new SchemaStep.Create(name, writer.ToString())),
            SchemaPatchDifference.Update when partitioned => [],
            SchemaPatchDifference.Update when rewritten => Seq<SchemaStep>(new SchemaStep.Rebuild(name, [writer.ToString()])),
            SchemaPatchDifference.Update => Seq<SchemaStep>(new SchemaStep.Alter(name, writer.ToString())),
            SchemaPatchDifference.None => [],
        } + missing;
    }

    internal static Seq<(string Name, string Value)> Limits(PostgresLimits limits)
        => Seq(("statement_timeout", limits.Statement), ("lock_timeout", limits.Lock), ("idle_in_transaction_session_timeout", limits.IdleInTransaction),
                ("transaction_timeout", limits.Transaction))
            .Map(static row => (row.Item1, PostgresInterpreter.Milliseconds(row.Item2)));

    private static SqlCheck Granted(PostgresAddress address, string role, Seq<ISchemaObject> created) {
        (string literal, string to) = (SqlCheck.Literal(role), $"TO {PostgresSources.Quote(role)}");
        Seq<string> schemas = created.Map(static held => held.Identifier.Schema).Distinct();
        Seq<string> tables = created.Filter(static held => held is Table).Map(static held => held.Identifier.ToString());
        Seq<string> sequences = created.Filter(static held => held is Sequence).Map(static held => held.Identifier.ToString());
        Seq<(string Name, string Value)> settings = Limits(address.Limits);
        return SqlCheck.Unless(
            CheckPhase.Reference,
            new PostgresqlObjectName(address.DatabaseSchema, role, SchemaUtils.IdentifierUsage.General),
            $"EXISTS (SELECT 1 FROM pg_roles AS principal WHERE rolname = {literal}"
            + $" AND rolconfig @> {SqlCheck.Listed(settings.Map(static row => $"{row.Name}={row.Value}"))}"
            + " AND (SELECT bool_and(COALESCE(has_schema_privilege(principal.oid, to_regnamespace(name), 'USAGE'), false))"
            + $" FROM unnest({SqlCheck.Listed(schemas.Map(PostgresSources.Quote))}) AS name)"
            + " AND (SELECT bool_and(COALESCE(has_table_privilege(principal.oid, to_regclass(name), kind), false))"
            + $" FROM unnest({SqlCheck.Listed(tables)}) AS name, unnest(ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE']) AS kind)"
            + " AND (SELECT COALESCE(bool_and(COALESCE(has_sequence_privilege(principal.oid, to_regclass(name), 'USAGE'), false)), true)"
            + $" FROM unnest({SqlCheck.Listed(sequences)}) AS name))",
            settings.Map(row => $"ALTER ROLE {PostgresSources.Quote(role)} SET {row.Name} = '{row.Value}'")
                + Seq($"GRANT USAGE ON SCHEMA {string.Join(", ", schemas.Map(PostgresSources.Quote))} {to}",
                    $"GRANT SELECT, INSERT, UPDATE, DELETE ON {string.Join(", ", tables)} {to}")
                + sequences.Map(seq => $"GRANT USAGE ON SEQUENCE {seq} {to}"),
            hazard: $"CASE WHEN NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = {literal}) THEN 'application role does not exist' END");
    }

    internal static Fin<Func<DataConnection, Instant, IO<Seq<MaintenanceStep>>>> Maintain(PostgresSources sources, MaintenanceMode mode, Retention retention,
        Func<SqlAccess, Func<DataConnection, IO<Seq<Finding>>>, IO<Seq<Finding>>> read)
        => Read(sources).Map<Func<DataConnection, Instant, IO<Seq<MaintenanceStep>>>>(tables => new PostgresMaintenance(sources, tables, mode, retention, read).Run);
}
