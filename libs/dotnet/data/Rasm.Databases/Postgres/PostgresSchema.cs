using System.Globalization;
using JasperFx;
using LinqToDB.Data;
using LinqToDB.Mapping;
using NodaTime;
using Npgsql;
using Rasm.Storage.Records;
using Rasm.Storage.Watching;
using Rasm.Traversals;
using Weasel.Core;
using Weasel.Core.Migrations;
using Weasel.Postgresql;
using Weasel.Postgresql.Functions;
using Weasel.Postgresql.Tables;
using Weasel.Postgresql.Tables.Partitioning;

namespace Rasm.Databases.Postgres;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class PostgresSchema(Seq<TablePlan> tables, PostgresAddress address, Seq<string> retired, Seq<ISchemaObject> events) {
    private const int MaximumVectorDimensions = 2_000;

    private static readonly PostgresqlMigrator s_migrator = new() { BuildIndexesConcurrentlyOnAlter = true };
    private static readonly DefaultMigrationLogger s_migrations = new(TextWriter.Null);

    private readonly Function _raiser = Raising(address);

    internal Seq<TablePlan> Tables { get; } = tables;
    internal Seq<string> Extensions { get; } = tables.Bind(static table => table.Extensions).Distinct().Strict();
    internal Seq<ISchemaObject> Events { get; } = events;

    // --- [SEARCH]

    internal static string IndexName(string spec, ColumnDescriptor column) => $"{spec}_{column.ColumnName}";

    internal static (string Class, string Exact) Operators(VectorMetric metric)
        => metric switch { VectorMetric.Cosine => ("cosine", "<=>"), VectorMetric.L2 => ("l2", "<->"), VectorMetric.InnerProduct => ("ip", "<#>") };

    internal static Fin<string> VectorMethod(VectorIndexKind kind)
        => kind switch {
            VectorIndexKind.Hnsw => "hnsw",
            VectorIndexKind.IvfFlat => "ivfflat",
            VectorIndexKind.DiskAnn or VectorIndexKind.Flat => Fault.Of(StorageReason.Unsupported, kind),
        };

    internal static VectorIndexKind Kind<TRow>(SchemaSpec<TRow>.Vector spec) where TRow : class => spec.Kind.IfNone(VectorIndexKind.Hnsw);

    internal static VectorQuantization Quantization<TRow>(SchemaSpec<TRow>.Vector spec) where TRow : class
        => spec.Quantization.IfNone(spec.Dimensions > MaximumVectorDimensions ? VectorQuantization.HalfVec : VectorQuantization.Float32);

    internal static string Lists(string table)
        => $"COALESCE((SELECT greatest(1, least(32768, CASE WHEN held <= 1000000 THEN held / 1000 ELSE sqrt(held) END))::bigint FROM ({Rows(table)}) AS stored(held)), 1)";

    internal static string Probes(string index, string table, int depth)
        => string.Create(CultureInfo.InvariantCulture,
            $"SELECT ceil(least(lists, greatest(sqrt(lists), {depth} * lists / greatest(held, 1))))::bigint"
            + $" FROM (SELECT {Trained(index)}::float8, held FROM ({Rows(table)}) AS stored(held)) AS trained(lists, held)");

    internal static string Masked<TRow>(SchemaSpec<TRow>.Vector spec, string operand) where TRow : class
        => Quantization(spec) switch {
            VectorQuantization.Float32 or VectorQuantization.Int8 => operand,
            VectorQuantization.HalfVec => string.Create(CultureInfo.InvariantCulture, $"({operand}::halfvec({spec.Dimensions}))"),
            VectorQuantization.Bit => string.Create(CultureInfo.InvariantCulture, $"(binary_quantize({operand})::bit({spec.Dimensions}))"),
        };

    internal static Fin<string> OperatorClass<TRow>(SchemaSpec<TRow>.Vector spec) where TRow : class
        => Quantization(spec) switch {
            VectorQuantization.Float32 => $"vector_{Operators(spec.Metric).Class}_ops",
            VectorQuantization.HalfVec => $"halfvec_{Operators(spec.Metric).Class}_ops",
            VectorQuantization.Bit => "bit_hamming_ops",
            VectorQuantization.Int8 => Fault.Of(StorageReason.Unsupported, (Index: spec.Name, spec.Quantization)),
        };

    internal static string Trained(string index) => $"COALESCE((SELECT option_value::bigint FROM pg_class, pg_options_to_table(reloptions) WHERE oid = {index} AND option_name = 'lists'), 100)";

    private static string Rows(string table) => $"SELECT greatest(reltuples, pg_stat_get_live_tuples(oid), 0)::float8 FROM pg_class WHERE oid = {table}";

    // --- [NOTICES]

    internal static PostgresqlObjectName Raiser(PostgresAddress address) => new(address.DatabaseSchema, "raise_notices", SchemaUtils.IdentifierUsage.Function);

    private static Function Raising(PostgresAddress address) {
        string channel = SqlCheck.Literal(address.Channel);
        string body = $$"""
            CREATE OR REPLACE FUNCTION {{Raiser(address)}}() RETURNS trigger LANGUAGE plpgsql AS $function$
            DECLARE scope text; body text;
            BEGIN
                FOR scope, body IN EXECUTE format($query$
                    SELECT COALESCE(to_json(channel)::text, '""') || E'\n', CASE count(*) WHEN 1 THEN json_build_object('k', min(key), 'o', %L)::text ELSE '' END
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

    internal IO<Seq<SchemaStep>> Reconcile(PostgresSources sources, DataConnection db, Instant at, SchemaMode mode) {
        NpgsqlConnection connection = (NpgsqlConnection)db.OpenDbConnection();
        (ISchemaObject[] Objects, HashMap<Table, TablePlan> Plans) declared = Declared();
        ILookup<CheckPhase, string> checks = Checks(at, connection.Database, declared.Objects);

        IO<SchemaMigration> Determine(ISchemaObject[] objects) => IO.liftAsync(env => SchemaMigration.DetermineAsync(connection, s_migrator, env.Token, objects));

        IO<Seq<PlanRow>> Read(CheckPhase phase) => PostgresInterpreter.QueryUnion<PlanRow>(db, toSeq(checks[phase]));

        IO<Unit> ApplyRows(Seq<PlanRow> rows)
            => rows.Bind(static row => toSeq(row.Sql)).IterM(sql => PostgresInterpreter.Run(db, sql).Map(static _ => unit));

        static Seq<SchemaStep> Steps(Seq<PlanRow> rows) => rows.Bind(static row => row.ToSteps()).Strict();

        IO<Seq<SchemaStep>> ApplyPhase(CheckPhase phase)
            => from rows in Read(phase)
               from allowed in IO.lift(StoreSchema.Gate(mode, Steps(rows)))
               from executed in ApplyRows(rows)
               select allowed;

        IO<Seq<SchemaStep>> Apply(Seq<PlanRow> before, Seq<SchemaStep> changes, SchemaMigration dry, Seq<SchemaStep> steps)
            => from settled in before.IsEmpty
                   ? IO.pure((Migration: dry, Steps: steps))
                   : (from executed in ApplyRows(before)
                      from migration in Determine(declared.Objects)
                      let compared = Compare(migration, declared.Plans, s_migrator)
                      from valid in IO.lift(Fault.Unless(compared.Repartitions.IsEmpty, StorageReason.SchemaBlocked, compared.Repartitions))
                      from allowed in IO.lift(StoreSchema.Gate(mode, compared.Steps))
                      select (Migration: migration, Steps: allowed))
               from applied in when(settled.Migration.Difference is not SchemaPatchDifference.None,
                   IO.liftAsync(env => s_migrator.ApplyAllAsync(connection, settled.Migration, AutoCreate.CreateOrUpdate, s_migrations, env.Token).ToUnit()))
               from created in ApplyPhase(CheckPhase.Partition)
               from analyzed in Tables.Choose(static table => table.Analyze).MapM(sql => PostgresInterpreter.Run(db, sql))
               from indexed in ApplyPhase(CheckPhase.Define)
               from linked in ApplyPhase(CheckPhase.Reference)
               from reloaded in sources.Reloaded()
               select changes + settled.Steps + created + indexed + linked;

        return from retired in Read(CheckPhase.Retire)
               let live = retired.IsEmpty ? declared : Declared(toSet(retired.Map(static row => row.Subject)))
               from dry in Determine(live.Objects)
               let comparison = Compare(dry, live.Plans, s_migrator)
               let before = retired + comparison.Repartitions
               let changes = Steps(before)
               from tail in PostgresInterpreter.QueryUnion<PlanRow>(db, Seq(CheckPhase.Partition, CheckPhase.Define, CheckPhase.Reference).Bind(phase => toSeq(checks[phase])))
               from allowed in IO.lift(StoreSchema.Gate(mode, (changes + comparison.Steps + Steps(tail)).Strict()))
               from result in mode is SchemaMode.PlanOnly || allowed.IsEmpty ? IO.pure(allowed) : Apply(before, changes, dry, comparison.Steps)
               select result;
    }

    internal static Fin<PostgresSchema> Read(PostgresSources sources)
        => sources.Schema.Entities(new TableReader(sources)).Traverse(identity).As()
            .Map(tables => new PostgresSchema(tables.Strict(), sources.Address, sources.Schema.RetiredTables,
                toSeq(sources.Events.Storage.AllObjects()).Strict()));

    internal (ISchemaObject[] Objects, HashMap<Table, TablePlan> Plans) Declared(Set<string> pending = default) {
        Seq<(Table Table, TablePlan Plan)> declared = Tables.Map(plan => (plan.Live(pending), plan)).Strict();
        return ([
            .. Extensions.Map(static name => new Extension(name)),
            .. declared.Map(static item => item.Table),
            _raiser,
            .. Events,
        ], toHashMap(declared));
    }

    internal ILookup<CheckPhase, string> Checks(Instant at, string database, ISchemaObject[] declared) {
        string feed = address.Channel;
        Seq<SqlCheck> adjustments = Tables.Bind(static table => table.Checks);
        HashSet<string> owned = toHashSet(toSeq(declared.OfType<Table>()).Map(static table => table.Identifier.ToString())
            + adjustments.Filter(static check => check.Phase is CheckPhase.Retire).Map(static check => check.Target.ToString()));
        Seq<SqlCheck> checks = [
            .. Tables.Bind(table => table.Periods(at).Ahead),
            .. adjustments,
            .. retired.Map(name => PostgresqlIdentifierRules.General.SplitQualifiedName(name) is [var schema, var table]
                    ? new PostgresqlObjectName(schema, table, SchemaUtils.IdentifierUsage.General)
                    : new PostgresqlObjectName(address.DatabaseSchema, name, SchemaUtils.IdentifierUsage.General))
                .Distinct().Filter(target => !owned.Contains(target.ToString()))
                .Map(static target => SqlCheck.Unless(CheckPhase.Retire, target, $"{SqlCheck.Regclass(target.ToString())} IS NULL", [$"DROP TABLE {target}"])),
            SqlCheck.Unless(CheckPhase.Reference, new PostgresqlObjectName(address.DatabaseSchema, feed, SchemaUtils.IdentifierUsage.General),
                $"EXISTS (SELECT 1 FROM pg_publication WHERE pubname = {SqlCheck.Literal(feed)})", [$"CREATE PUBLICATION {PostgresSources.Quote(feed)}"]),
            .. address.ApplicationRole.Map(role => Granted(address, database, role, toSeq(declared))).ToSeq(),
        ];
        return checks.ToLookup(static check => check.Phase, static check => check.Query);
    }

    internal static (Seq<PlanRow> Repartitions, Seq<SchemaStep> Steps) Compare(SchemaMigration migration, HashMap<Table, TablePlan> plans, PostgresqlMigrator migrator) {
        Seq<TablePlan> tables = toSeq(plans.Values);
        Seq<(Option<PlanRow> Repartition, Seq<SchemaStep> Steps)> changes = toSeq(migration.Deltas).Map(delta => {
            string name = delta.SchemaObject.Identifier.ToString();
            Option<TablePlan> plan = delta is TableDelta table ? plans.Find(table.Expected) : None;
            Option<PlanRow> repartition = delta is TableDelta { PartitionDelta: PartitionDelta.Rebuild, Actual: { } actual } split
                ? plan.Map(held => held.Repartition(split.Expected, actual, tables, migrator))
                : None;
            Seq<SchemaStep> missing = delta is TableDelta { Actual: { } live } changed
                ? plan.ToSeq().Bind(declared => toSeq(live.Columns)
                    .Filter(column => changed.Expected.ColumnFor(column.Name) is null && !declared.Excluded.Contains(column.Name))
                    .Map<SchemaStep>(column => new SchemaStep.Hazard(name, $"column {column.Name} is no longer declared")))
                : [];
            string Sql() {
                using StringWriter writer = new(CultureInfo.InvariantCulture);
                _ = migrator.WriteUpdate(writer, delta);
                return writer.ToString();
            }

            Seq<SchemaStep> steps = delta.Difference switch {
                SchemaPatchDifference.Invalid => [new SchemaStep.Hazard(name, (delta as ISchemaObjectDeltaWithReason)?.InvalidReason ?? "invalid schema change")],
                SchemaPatchDifference.Create => [new SchemaStep.Create(name, Sql())],
                SchemaPatchDifference.Update when repartition.IsSome => [],
                SchemaPatchDifference.Update when delta is TableDelta { Actual: { } existing } update
                    && update.Expected.Columns.Any(column => column.ComputedExpression is { Length: > 0 } stored
                        && !(existing.ColumnFor(column.Name)?.ComputedExpression is { } expression
                            && string.Equals(TableCheckConstraint.Canonicalize(stored), TableCheckConstraint.Canonicalize(expression), StringComparison.Ordinal)))
                        => [new SchemaStep.Rebuild(name, [Sql()])],
                SchemaPatchDifference.Update => [new SchemaStep.Alter(name, Sql())],
                SchemaPatchDifference.None => [],
            };
            return (repartition, steps + missing);
        }).Strict();
        return (changes.Choose(static change => change.Repartition), changes.Bind(static change => change.Steps));
    }

    internal static Seq<(string Name, string Value)> Limits(PostgresLimits limits)
        => Seq((Name: "statement_timeout", Span: limits.Statement), (Name: "lock_timeout", Span: limits.Lock),
                (Name: "idle_in_transaction_session_timeout", Span: limits.IdleInTransaction), (Name: "transaction_timeout", Span: limits.Transaction))
            .Map(static row => (row.Name, Value: PostgresInterpreter.Milliseconds(row.Span)));

    private static SqlCheck Granted(PostgresAddress address, string database, string role, Seq<ISchemaObject> created) {
        (string literal, string to) = (SqlCheck.Literal(role), $"TO {PostgresSources.Quote(role)}");
        Seq<string> schemas = created.Map(static held => held.Identifier.Schema).Distinct();
        Seq<string> tables = created.Filter(static held => held is Table).Map(static held => held.Identifier.ToString());
        Seq<string> sequences = created.Filter(static held => held is Sequence).Map(static held => held.Identifier.ToString());
        Seq<(string Name, string Value)> settings = Limits(address.Limits);
        return SqlCheck.Unless(
            CheckPhase.Reference,
            new PostgresqlObjectName(address.DatabaseSchema, role, SchemaUtils.IdentifierUsage.General),
            $"EXISTS (SELECT 1 FROM pg_roles AS principal WHERE rolname = {literal}"
            + " AND EXISTS (SELECT 1 FROM pg_db_role_setting AS settings JOIN pg_database AS db ON db.oid = settings.setdatabase"
            + " WHERE settings.setrole = principal.oid AND db.datname = current_database()"
            + $" AND settings.setconfig @> {SqlCheck.Listed(settings.Map(static row => $"{row.Name}={row.Value}"))})"
            + " AND (SELECT bool_and(COALESCE(has_schema_privilege(principal.oid, to_regnamespace(name), 'USAGE'), false))"
            + $" FROM unnest({SqlCheck.Listed(schemas.Map(PostgresSources.Quote))}) AS name)"
            + " AND (SELECT bool_and(COALESCE(has_table_privilege(principal.oid, to_regclass(name), kind), false))"
            + $" FROM unnest({SqlCheck.Listed(tables)}) AS name, unnest(ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE']) AS kind)"
            + " AND (SELECT COALESCE(bool_and(COALESCE(has_sequence_privilege(principal.oid, to_regclass(name), 'USAGE'), false)), true)"
            + $" FROM unnest({SqlCheck.Listed(sequences)}) AS name))",
            settings.Map(row => $"ALTER ROLE {PostgresSources.Quote(role)} IN DATABASE {PostgresSources.Quote(database)} SET {row.Name} = '{row.Value}'")
                + Seq($"GRANT USAGE ON SCHEMA {string.Join(", ", schemas.Map(PostgresSources.Quote))} {to}",
                    $"GRANT SELECT, INSERT, UPDATE, DELETE ON {string.Join(", ", tables)} {to}")
                + sequences.Map(seq => $"GRANT USAGE ON SEQUENCE {seq} {to}"),
            hazard: $"CASE WHEN NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = {literal}) THEN 'application role does not exist' END");
    }
}
