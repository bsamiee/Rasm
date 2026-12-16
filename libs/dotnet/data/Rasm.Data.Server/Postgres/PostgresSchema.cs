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
using Npgsql;
using Rasm.Data.Documents;
using Rasm.Data.Records;
using Rasm.Traversals;
using Weasel.Core;
using Weasel.Core.Migrations;
using Weasel.Postgresql;
using Weasel.Postgresql.Functions;
using Weasel.Postgresql.Tables;

namespace Rasm.Data.Server.Postgres;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Clause(DbObjectName Identifier, string Query) : ISchemaObject {
    private Seq<string> Sql { get; init; }

    internal bool Rewrites { get; private init; }

    internal Option<string> Hazard { get; private init; }

    internal static Clause Unless(DbObjectName name, string settled, Seq<string> sql, string rewrites = "false", string hazard = "NULL")
        => new(name, $"SELECT ARRAY[{Literals(sql)}], {rewrites}, {hazard}::text WHERE ({settled}) IS NOT TRUE");

    internal static string Literals(Seq<string> values) => string.Join(", ", values.Map(static value => $"'{SchemaUtils.EscapeLiteral(value)}'"));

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
}

internal sealed record Declared(Table Table, Seq<ISchemaObject> Notices, Seq<Clause> Retired, Seq<Part> Parts, Set<string> Named, Func<Seq<bool>, Fin<Declared>> Before);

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
            .Map(from => new PostgresqlObjectName(_name.Schema, from, SchemaUtils.IdentifierUsage.General))
            .IfNone(_name)) { AddOnlyMigrations = true, PreserveIdentifierCase = true };
        _ = columns.Iter(row => table.AddColumn(new TableColumn(renamed.Find(row.Column.ColumnName).IfNone(row.Column.ColumnName), row.Type, preserveCase: true) {
            AllowNulls = row.Column.CanBeNull,
        }));
        Seq<string> keys = PostgresSources.Keys(entity).Map(key => renamed.Find(key.ColumnName).IfNone(key.ColumnName));
        _ = keys.Iter(key => table.ModifyColumn(key).AsPrimaryKey());
        table.SetPrimaryKeyOrder(keys);
        _ = parts.Iter(part => part.Shape(table));
        Set<string> named = toSet(specs.Map(static spec => spec.Name)
            + parts.Bind(static part => part.Clauses).Map(static clause => clause.Identifier.Name)
            + _virtual.ToSeq().Choose(member => Optional(entity[member])).Map(static column => column.ColumnName)
            + _retirements.Choose(retirement => retirement switch {
                Retirement<T>.RenamedColumn { From: var from } => Some(from),
                Retirement<T>.DroppedColumn { Column: var name } => Some(name),
                Retirement<T>.RetypedColumn { Column.MemberName: var member } => Optional(entity[member]).Map(static column => column.ColumnName),
                Retirement<T>.RenamedTable => None,
            }));
        return new Declared(
            table,
            PostgresSchema.Notices(sources, entity),
            retired,
            parts.Add(new Part {
                Clauses = Stray(named).Cons(columns.Filter(static row => !row.Column.IsPrimaryKey).Map(row => Required(row.Column))
                    + columns
                        .Filter(row => entity.ObjectType.Assembly == typeof(SqlInterpreter).Assembly && row.Column.GetDbDataType(completeDataType: true).DataType is DataType.Text)
                        .Map(row => Altered(Has(row.Column.ColumnName, "attcollation = '\"C\"'::regcollation"), [$"ALTER COLUMN {Quoted(row.Column)} TYPE text COLLATE \"C\""], $"{Oid} IS NOT NULL"))),
            }),
            named,
            flags => Read(_retirements.Zip(flags).Filter(static pair => pair.Second).Map(static pair => pair.First)));
    }

    // --- [SPECS]

    private Fin<Seq<Part>> Lowered(SchemaSpec<T> spec)
        => spec switch {
            SchemaSpec<T>.Index { Name: var name, Kind: var kind, Columns: var columns, Where: var where, Descending: var descending } => (
                    Indexable(columns),
                    Indexable(descending),
                    where.Traverse(Condition).As())
                .Apply((held, reversed, predicate) => Seq(Indexed(
                    name,
                    kind is IndexKind.Gin ? "gin" : "btree",
                    Names(held, reversed),
                    unique: kind is IndexKind.Unique,
                    where: predicate)))
                .As(),
            SchemaSpec<T>.Traffic { Workload: var workload } => Seq(new Part {
                Shape = workload switch {
                    Workload.Hot => static table => ignore(table.WithFillFactor(70).WithAutovacuum(vacuumThreshold: 1000, vacuumScaleFactor: 0d)),
                    Workload.AppendOnly => static table => ignore(table.WithAutovacuum(insertThreshold: 100_000, insertScaleFactor: 0d)),
                },
            }),
            SchemaSpec<T>.Bm25 { Name: var name, Columns: var columns, Config: var config } => Indexable(columns.Map(static column => column.Column))
                .Map(held => held.Map(column => Indexed(PostgresSchema.IndexName(name, column), "bm25", [Quoted(column)], with: $"text_config = '{SchemaUtils.EscapeLiteral(config)}'") with {
                    Extensions = ["pg_textsearch"],
                })),
            SchemaSpec<T>.Vector { Name: var name, Column: var column, Kind: var kind } vector => (Indexable([column]), PostgresSchema.OperatorClass(vector))
                .Apply((held, operators) => Seq(Indexed(
                        name,
                        kind switch {
                            VectorIndexKind.Hnsw => "hnsw",
                            VectorIndexKind.IvfFlat => "ivfflat",
                        },
                        [$"{PostgresSchema.Masked(vector, Quoted(held[0]))} {operators}"]) with {
                    Extensions = ["vector"],
                }))
                .As(),
            SchemaSpec<T>.Check { Name: var name, Condition: var condition } => Condition(condition).Map(expression => Seq(Validated(name, $"CHECK ({expression})"))),
            SchemaSpec<T>.ForeignKey { Name: var name, Target: var target, Columns: var columns, OnDelete: var action } =>
                from held in Indexable(columns.Map(static pair => pair.From))
                let other = sources.Mapping.GetEntityDescriptor(target)
                from linked in columns.Traverse(pair => Optional(other[pair.To]).ToFin(Fault.Of(DataReason.Invalid, (Key: name, Column: pair.To)))).As()
                let indexed = specs.Exists(declared => declared is SchemaSpec<T>.Index { Kind: not IndexKind.Gin, Where.IsNone: true, Columns: var leading }
                    && leading.Take(held.Count).Map(static column => column.MemberName) == held.Map(static column => column.MemberName))
                let reference = $"{PostgresSources.Named(other)} ({PostgresSources.Listed(linked)}) ON DELETE {action switch {
                    DeleteAction.Restrict => "RESTRICT",
                    DeleteAction.Cascade => "CASCADE",
                    DeleteAction.SetNull => "SET NULL",
                }}"
                let key = Validated(name, $"FOREIGN KEY ({PostgresSources.Listed(held)}) REFERENCES {reference}")
                select indexed ? Seq(key) : Seq(key, Indexed($"ix_{name}", "btree", Names(held))),
            SchemaSpec<T>.TemporalUnique { Name: var name, Keys: var keys, Period: var period } => Indexable(keys.Add(period))
                .Map(held => $"UNIQUE ({PostgresSources.Listed(held)} WITHOUT OVERLAPS)")
                .Map(rule => Seq(Constrained(name, rule, $"ADD CONSTRAINT {PostgresSources.Quote(name)} {rule}") with { Extensions = ["btree_gist"] })),
            SchemaSpec<T>.Default { Column: var member, Expression: var expression } => Column(member).Map(column => Seq(new Part {
                Shape = table => table.ModifyColumn(column.ColumnName).DefaultValueByExpression(expression),
                Clauses = [Expressed(column, expression, $"SET DEFAULT {expression}",
                    $"""
                    {Oid} IS NOT NULL AND NOT {Has(column.ColumnName)} AND EXISTS (
                        SELECT 1 FROM pg_proc WHERE provolatile = 'v' AND proname ~ '^\w+$' AND '{SchemaUtils.EscapeLiteral(expression)}' ~* ('\m' || proname || '\s*\('))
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
            Retirement<T>.RenamedTable { From: var from } => Clause.Unless(
                _name,
                $"{Located(from)} IS NULL",
                [
                    $"ALTER TABLE {PostgresSources.Quote(_name.Schema)}.{PostgresSources.Quote(from)} RENAME TO {PostgresSources.Quote(_name.Name)}",
                    $"DROP TRIGGER IF EXISTS {PostgresSources.Quote($"{from}_notify")} ON {_name}",
                    $"DROP FUNCTION IF EXISTS {PostgresSources.Quote(sources.Address.DatabaseSchema)}.{PostgresSources.Quote($"{from}_notify")}()",
                ]),
            Retirement<T>.RenamedColumn { From: var from, To: var to } => Column(to)
                .Map(column => Altered($"NOT {Has(from)}", [$"RENAME COLUMN {PostgresSources.Quote(from)} TO {Quoted(column)}"])),
            Retirement<T>.DroppedColumn { Column: var name } => Altered($"NOT {Has(name)}", [$"DROP COLUMN {PostgresSources.Quote(name)}"]),
            Retirement<T>.RetypedColumn { Column: var member } =>
                from column in Column(member)
                from type in Typed(column)
                let target = SchemaUtils.EscapeLiteral(type)
                select Altered(
                    $"NOT {Has(column.ColumnName, $"(atttypid, atttypmod) <> (to_regtype('{target}'), to_regtypemod('{target}'))")}",
                    [$"ALTER COLUMN {Quoted(column)} TYPE {type} USING {Quoted(column)}::{type}"],
                    "true"),
        };

    // --- [CLAUSES]

    private string Oid
        => $"COALESCE({string.Join(", ", _name.Name
            .Cons(retirements.Choose(static retirement => retirement is Retirement<T>.RenamedTable { From: var from } ? Some(from) : None))
            .Map(Located))})";

    private string Located(string table) => $"to_regclass('{SchemaUtils.EscapeLiteral($"{PostgresSources.Quote(_name.Schema)}.{PostgresSources.Quote(table)}")}')";

    private static string Quoted(ColumnDescriptor column) => PostgresSources.Quote(column.ColumnName);

    private string Has(string column, string condition = "true")
        => $"EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = {Oid} AND attname = '{SchemaUtils.EscapeLiteral(column)}' AND NOT attisdropped AND {condition})";

    private Clause Altered(string settled, Seq<string> actions, string rewrites = "false", string hazard = "NULL")
        => Clause.Unless(_name, settled, actions.Map(action => $"ALTER TABLE {_name} {action}"), rewrites, hazard);

    private Clause Expressed(ColumnDescriptor column, string expression, string action, string rewrites = "false")
        => Clause.Unless(
            _name,
            Has(column.ColumnName, $"col_description(attrelid, attnum) = '{SchemaUtils.EscapeLiteral(expression)}'"),
            [$"ALTER TABLE {_name} ALTER COLUMN {Quoted(column)} {action}", $"COMMENT ON COLUMN {_name}.{Quoted(column)} IS '{SchemaUtils.EscapeLiteral(expression)}'"],
            rewrites);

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

    private Part Validated(string name, string rule)
        => Constrained(name, rule, $"ADD CONSTRAINT {PostgresSources.Quote(name)} {rule} NOT VALID", $"VALIDATE CONSTRAINT {PostgresSources.Quote(name)}");

    private Part Constrained(string name, string rule, params Seq<string> actions)
        => new() {
            Clauses = [Clause.Unless(
                _name,
                $"EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = {Oid} AND conname = '{SchemaUtils.EscapeLiteral(name)}' AND convalidated "
                    + $"AND obj_description(oid, 'pg_constraint') = '{SchemaUtils.EscapeLiteral(rule)}')",
                $"DROP CONSTRAINT IF EXISTS {PostgresSources.Quote(name)}".Cons(actions).Map(action => $"ALTER TABLE {_name} {action}")
                    .Add($"COMMENT ON CONSTRAINT {PostgresSources.Quote(name)} ON {_name} IS '{SchemaUtils.EscapeLiteral(rule)}'"))],
        };

    private Clause Stray(Set<string> declared)
        => new(_name, $"""
            SELECT array_agg(statement), false, NULL::text FROM (
                SELECT 'DROP INDEX CONCURRENTLY ' || indexrelid::regclass FROM pg_index JOIN pg_class ON oid = indexrelid
                WHERE indrelid = {Oid} AND relname <> ALL(ARRAY[{Clause.Literals(declared.ToSeq())}]::text[])
                    AND (NOT indisvalid OR obj_description(indexrelid, 'pg_class') ~ '^(UNIQUE )?INDEX USING ')
                    AND NOT EXISTS (SELECT 1 FROM pg_stat_progress_create_index WHERE index_relid = indexrelid)
                UNION ALL
                SELECT format('ALTER TABLE %s DROP CONSTRAINT %I', conrelid::regclass, conname) FROM pg_constraint
                WHERE conrelid = {Oid} AND conname <> ALL(ARRAY[{Clause.Literals(declared.ToSeq())}]::text[]) AND obj_description(oid, 'pg_constraint') IS NOT NULL
            ) AS stray(statement)
            HAVING count(*) > 0
            """);

    private Part Indexed(string name, string method, Seq<string> keys, bool unique = false, Option<string> where = default, Option<string> with = default) {
        (PostgresqlObjectName index, string next) = (new(_name.Schema, name, SchemaUtils.IdentifierUsage.General), PostgresSources.Bounded($"{name}_next"));
        (string kind, string shape) = (unique ? "UNIQUE INDEX" : "INDEX",
            $"USING {method} ({string.Join(", ", keys)}){with.Map(static stated => $" WITH ({stated})").IfNone("")}{where.Map(static stated => $" WHERE ({stated})").IfNone("")}");
        string declared = SchemaUtils.EscapeLiteral($"{kind} {shape}");
        return new Part {
            Clauses = [Clause.Unless(
                index,
                $"""
                EXISTS (SELECT 1 FROM pg_index JOIN pg_class ON oid = indexrelid WHERE indrelid = {Oid} AND relname = '{SchemaUtils.EscapeLiteral(name)}' AND indisvalid
                    AND obj_description(indexrelid, 'pg_class') = '{declared}')
                """,
                [
                    $"DROP INDEX CONCURRENTLY IF EXISTS {PostgresSources.Quote(_name.Schema)}.{PostgresSources.Quote(next)}",
                    $"CREATE {kind} CONCURRENTLY {PostgresSources.Quote(next)} ON {_name} {shape}",
                    $"DROP INDEX CONCURRENTLY IF EXISTS {index}",
                    $"ALTER INDEX {PostgresSources.Quote(_name.Schema)}.{PostgresSources.Quote(next)} RENAME TO {PostgresSources.Quote(name)}",
                    $"COMMENT ON INDEX {index} IS '{declared}'",
                ])],
        };
    }

    private static Seq<string> Names(Seq<ColumnDescriptor> columns, Seq<ColumnDescriptor> descending = default)
        => columns.Map(column => descending.Exists(reversed => ReferenceEquals(reversed, column)) ? $"{Quoted(column)} DESC" : Quoted(column));

    // --- [COLUMNS]

    private Fin<ColumnDescriptor> Column(ColumnRef<T> column) => PostgresSources.Columns(entity, Seq(column)).Map(static held => held[0]);

    private Fin<Seq<ColumnDescriptor>> Indexable(Seq<ColumnRef<T>> columns)
        => Fault.Unless(!columns.Exists(column => _virtual.Contains(column.MemberName)), DataReason.Unsupported, (entity.TableName, Virtual: _virtual))
            .Bind(_ => PostgresSources.Columns(entity, columns));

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

    // --- [RECONCILIATION]

    internal static Fin<Func<NpgsqlConnection, IO<Seq<SchemaStep>>>> Reconcile(PostgresSources sources, SchemaMode mode)
        => sources.Schema.Entities(new TableReader(sources)).Traverse(identity).As().Map(Func<NpgsqlConnection, IO<Seq<SchemaStep>>> (tables) => connection => {
            Seq<Clause> retirements = tables.Bind(static table => table.Retired) + sources.Schema.RetiredTables
                .Map(name => name.Split('.', 2) is [var schema, var table]
                    ? new PostgresqlObjectName(schema, table, SchemaUtils.IdentifierUsage.General)
                    : new PostgresqlObjectName(sources.Address.DatabaseSchema, name, SchemaUtils.IdentifierUsage.General))
                .Map(name => Clause.Unless(name, $"to_regclass('{SchemaUtils.EscapeLiteral(name.ToString())}') IS NULL", [
                    $"DROP TABLE {name}",
                    $"DROP FUNCTION IF EXISTS {PostgresSources.Quote(sources.Address.DatabaseSchema)}.{PostgresSources.Quote($"{name.Name}_notify")}()",
                ]));
            return from before in tables.MapM(table => table.Retired switch {
                [] => IO.pure(table),
                var held => IO
                    .liftAsync(env => SchemaMigration.DetermineAsync(connection, s_migrator, env.Token, [.. held]))
                    .Bind(migration => IO.lift(table.Before(toSeq(migration.Deltas).Map(static delta => delta.Difference is not SchemaPatchDifference.None)))),
            })
                   from retired in Settled(connection, SchemaMode.PlanOnly, [], retirements)
                   from built in Settled(connection, SchemaMode.PlanOnly, before, Objects(sources, before))
                   let planned = retired + built
                   from allowed in guard<Error>(
                       mode is SchemaMode.PlanOnly || !planned.Exists(step => step is SchemaStep.Hazard || (mode is SchemaMode.ApplySafe && step is SchemaStep.Rebuild)),
                       () => Fault.Of(DataReason.SchemaBlocked, planned))
                   from applied in mode is SchemaMode.PlanOnly
                       ? IO.pure(planned)
                       : Settled(connection, mode, [], retirements).Bind(moved => Settled(connection, mode, tables, Objects(sources, tables)).Map(changed => moved + changed))
                   from reloaded in when(mode is not SchemaMode.PlanOnly && !applied.IsEmpty, sources.Reloaded())
                   select applied;
        });

    private static IO<Seq<SchemaStep>> Settled<TObject>(NpgsqlConnection connection, SchemaMode mode, Seq<Declared> tables, Seq<TObject> objects) where TObject : ISchemaObject
        => from migration in IO.liftAsync(env => SchemaMigration.DetermineAsync(connection, s_migrator, env.Token, [.. objects]))
           let changes = toSeq(migration.Deltas).Map(delta => (Delta: delta, Steps: Steps(delta, tables))).Filter(static change => !change.Steps.IsEmpty).Strict()
           from applied in when(mode is not SchemaMode.PlanOnly, changes
               .MapM(change => IO.liftAsync(env => s_migrator
                   .ApplyAllAsync(connection, new SchemaMigration(change.Delta), AutoCreate.CreateOrUpdate, s_silent, env.Token)
                   .ToUnit()))
               .Map(static _ => unit))
           select changes.Bind(static change => change.Steps);

    private static Seq<SchemaStep> Steps(ISchemaObjectDelta delta, Seq<Declared> tables) {
        string name = delta.SchemaObject.Identifier.ToString();
        Set<string> named = tables.Find(table => ReferenceEquals(table.Table, delta.SchemaObject)).Map(static table => table.Named).IfNone(Set<string>());
        using StringWriter writer = new(CultureInfo.InvariantCulture);
        _ = delta.Difference is not SchemaPatchDifference.Invalid && s_migrator.WriteUpdate(writer, delta);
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

    private static Seq<ISchemaObject> Objects(PostgresSources sources, Seq<Declared> tables) {
        Seq<ISchemaObject> created = [
            .. tables.Bind(static table => table.Parts).Bind(static part => part.Extensions).Distinct().Map(static name => new Extension(name)),
            .. tables.Map(static table => table.Table),
            .. tables.Bind(static table => table.Notices),
            .. sources.Events.Storage.AllObjects(),
        ];
        return [
            .. created,
            .. tables.Bind(static table => table.Parts).Bind(static part => part.Clauses),
            .. sources.Address.ApplicationRole.Map(role => Granted(sources.Address, role, created)).ToSeq(),
        ];
    }

    private static Clause Granted(PostgresAddress address, string role, Seq<ISchemaObject> created) {
        (string literal, string to) = (SchemaUtils.EscapeLiteral(role), $"TO {PostgresSources.Quote(role)}");
        Seq<string> tables = created.Filter(static held => held is Table).Map(static held => held.Identifier.ToString());
        Seq<(string Name, string Value)> settings = Seq(
                ("statement_timeout", address.Limits.Statement),
                ("lock_timeout", address.Limits.Lock),
                ("idle_in_transaction_session_timeout", address.Limits.IdleInTransaction),
                ("transaction_timeout", address.Limits.Transaction))
            .Map(static row => (row.Item1, PostgresInterpreter.Milliseconds(row.Item2)));
        return Clause.Unless(
            new PostgresqlObjectName(address.DatabaseSchema, role, SchemaUtils.IdentifierUsage.General),
            $"""
            (SELECT rolconfig @> ARRAY[{Clause.Literals(settings.Map(static row => $"{row.Name}={row.Value}"))}] FROM pg_roles WHERE rolname = '{literal}') AND (
                SELECT bool_and(COALESCE(has_table_privilege('{literal}', to_regclass(name), kind), false))
                FROM unnest(ARRAY[{Clause.Literals(tables)}]) AS name, unnest(ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE']) AS kind)
            """,
            settings.Map(row => $"ALTER ROLE {PostgresSources.Quote(role)} SET {row.Name} = '{row.Value}'") + Seq(
                $"GRANT USAGE ON SCHEMA {string.Join(", ", created.Map(static held => PostgresSources.Quote(held.Identifier.Schema)).Distinct())} {to}",
                $"GRANT SELECT, INSERT, UPDATE, DELETE ON {string.Join(", ", tables)} {to}",
                $"GRANT USAGE ON SEQUENCE {string.Join(", ", created.Filter(static held => held is Sequence).Map(static held => held.Identifier))} {to}"));
    }

    internal static Seq<ISchemaObject> Notices(PostgresSources sources, EntityDescriptor entity) {
        PostgresqlObjectName name = new(sources.Address.DatabaseSchema, $"{entity.TableName}_notify", SchemaUtils.IdentifierUsage.Function);
        (PostgresqlObjectName table, string trigger) = (PostgresSources.Named(entity), $"{entity.TableName}_notify");
        Seq<string> keys = PostgresSources.Keys(entity).Map(static column => $"held.{PostgresSources.Quote(column.ColumnName)}::text");
        Option<string> scope = keys.Head.Filter(_ => entity.ObjectType.Assembly == typeof(SqlInterpreter).Assembly);
        string raised = toSeq(entity.Columns)
            .Find(column => scope.IsSome && column.MemberType == typeof(WorkStatus))
            .Map(static status => $"OLD.{PostgresSources.Quote(status.ColumnName)} <> NEW.{PostgresSources.Quote(status.ColumnName)}")
            .IfNone("true");
        return [
            new Function(name, $$"""
                CREATE OR REPLACE FUNCTION {{name}}() RETURNS trigger LANGUAGE plpgsql AS $function$
                DECLARE
                    held {{PostgresSources.Named(entity)}}%ROWTYPE := CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
                    scope text := to_json({{scope.IfNone($"'{SchemaUtils.EscapeLiteral(entity.TableName)}'::text")}})::text || E'\n';
                    payload text := scope || json_build_object(
                        'k', {{keys.Last.IfNone("''")}}, 'o', CASE WHEN TG_OP = 'DELETE' THEN '{{nameof(ChangeKind.Deleted)}}' ELSE '{{nameof(ChangeKind.Upserted)}}' END)::text;
                BEGIN
                    IF TG_OP <> 'UPDATE' OR {{raised}} THEN
                        PERFORM pg_notify('{{SchemaUtils.EscapeLiteral(PostgresSources.Channel(entity))}}', CASE WHEN octet_length(payload) < 8000 THEN payload WHEN octet_length(scope) < 8000 THEN scope ELSE '' END);
                    END IF;
                    RETURN NULL;
                END
                $function$;
                """),
            Clause.Unless(
                new PostgresqlObjectName(entity.SchemaName ?? "public", $"{entity.TableName}_notify", SchemaUtils.IdentifierUsage.General),
                $"EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = to_regclass('{SchemaUtils.EscapeLiteral(table.ToString())}') AND tgname = '{SchemaUtils.EscapeLiteral(trigger)}' "
                    + $"AND tgtype = 29 AND tgfoid = to_regprocedure('{SchemaUtils.EscapeLiteral(name.ToString())}()'))",
                [$"CREATE OR REPLACE TRIGGER {PostgresSources.Quote(trigger)} AFTER INSERT OR UPDATE OR DELETE ON {table} FOR EACH ROW EXECUTE FUNCTION {name}()"]),
        ];
    }
}
