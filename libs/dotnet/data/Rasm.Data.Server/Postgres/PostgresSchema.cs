using System.Globalization;
using JasperFx;
using LinqToDB;
using LinqToDB.Data;
using LinqToDB.Mapping;
using NodaTime.Text;
using Npgsql;
using Rasm.Data.Documents;
using Rasm.Data.Records;
using Rasm.Traversals;
using Weasel.Core;
using Weasel.Core.Migrations;
using Weasel.Postgresql;
using Weasel.Postgresql.Functions;
using Weasel.Postgresql.Tables;
using Weasel.Postgresql.Triggers;

namespace Rasm.Data.Server.Postgres;

// --- [MODELS] --------------------------------------------------------------------------

file sealed record Declared(Table Table, Trigger Notifier, Seq<string> Extensions, Seq<(string Name, string Sql)> Temporal, Seq<string> Renames, Seq<string> Dropped,
    Seq<string> Retyped);

file sealed class TableReader(PostgresSources sources) : EntityReader<Fin<Declared>> {
    public override Fin<Declared> Read<T>(Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements)
        => from entity in Fin.Succ(sources.Mapping.GetEntityDescriptor(typeof(T)))
           from table in PostgresSchema.Tabled(entity, toHashMap(specs.Choose(static spec => spec is SchemaSpec<T>.Vector { Column: var column, Dimensions: var dimensions }
               ? Some((column.MemberName, string.Create(CultureInfo.InvariantCulture, $"vector({dimensions})")))
               : None)))
           from applied in specs.Traverse(spec => Applied(entity, table, spec)).As()
           let name = PostgresSources.Qualified(entity)
           select new Declared(
               table,
               PostgresSchema.Notified(sources, entity, None),
               applied.Bind(static held => held.Extensions).Distinct(),
               applied.Bind(static held => held.Temporal),
               retirements.Choose(retirement => retirement switch {
                   Retirement<T>.RenamedTable { From: var from } => Some(
                       $"ALTER TABLE IF EXISTS {PostgresSources.Quote(PostgresSources.SchemaOf(entity))}.{PostgresSources.Quote(from)} RENAME TO {PostgresSources.Quote(entity.TableName)}"),
                   Retirement<T>.RenamedColumn { From: var from, To: var to } => Optional(entity[to.MemberName]).Map(column => $"""
                       DO $rename$ BEGIN
                           IF EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = to_regclass('{SchemaUtils.EscapeLiteral(name)}') AND attname = '{SchemaUtils.EscapeLiteral(from)}' AND NOT attisdropped) THEN
                               ALTER TABLE {name} RENAME COLUMN {PostgresSources.Quote(from)} TO {PostgresSources.Quote(column.ColumnName)};
                           END IF;
                       END $rename$
                       """),
                   Retirement<T>.DroppedColumn or Retirement<T>.RetypedColumn => Option<string>.None,
               }),
               retirements.Choose(static retirement => retirement is Retirement<T>.DroppedColumn { Column: var column } ? Some(column) : None),
               retirements.Choose(retirement => retirement is Retirement<T>.RetypedColumn { Column: var column } ? Optional(entity[column.MemberName]).Map(static held => held.ColumnName) : None));

    private Fin<(Seq<string> Extensions, Seq<(string Name, string Sql)> Temporal)> Applied<T>(EntityDescriptor entity, Table table, SchemaSpec<T> spec) where T : class
        => spec switch {
            SchemaSpec<T>.Index { Name: var name, Kind: var kind, Columns: var columns, Where: var where } => (Named(entity, columns), where.Traverse(filter => PostgresSchema.Rendered(filter, entity)).As())
                .Apply((names, predicate) => Indexed(table, new IndexDefinition(name) {
                    IsUnique = kind is IndexKind.Unique,
                    Method = kind switch {
                        IndexKind.BTree or IndexKind.Unique => IndexMethod.btree,
                        IndexKind.Gin => IndexMethod.gin,
                    },
                    Predicate = predicate.ValueUnsafe(),
                }.AgainstColumns([.. names]), []))
                .As(),
            SchemaSpec<T>.Bm25 { Name: var name, Columns: var columns, Config: var config } => Named(entity, columns.Map(static column => column.Column)).Map(names => names.Fold(
                (Extensions: Seq("pg_textsearch"), Temporal: Seq<(string Name, string Sql)>()),
                (held, column) => Indexed(table, new IndexDefinition(PostgresSearch.IndexName(name, column)) {
                    CustomMethod = "bm25",
                    StorageParameters = { ["text_config"] = SchemaUtils.EscapeLiteral(config) },
                }.AgainstColumns(column), held.Extensions))),
            SchemaSpec<T>.Vector { Name: var name, Column: var column, Dimensions: var dimensions, Metric: var metric, Kind: var kind, Quantization: var quantization } => (
                    Named(entity, Seq(column)),
                    quantization switch {
                        VectorQuantization.Float32 => Fin.Succ($"vector_{PostgresSearch.MetricName(metric)}_ops"),
                        VectorQuantization.HalfVec => Fin.Succ($"halfvec_{PostgresSearch.MetricName(metric)}_ops"),
                        VectorQuantization.Bit => Fin.Succ("bit_hamming_ops"),
                        VectorQuantization.Int8 => Fault.Of(DataReason.Unsupported, (Index: name, Quantization: quantization)),
                    })
                .Apply((names, operators) => Indexed(table, new IndexDefinition(name) {
                    CustomMethod = kind switch {
                        VectorIndexKind.Hnsw => "hnsw",
                        VectorIndexKind.IvfFlat => "ivfflat",
                    },
                    Mask = $"{PostgresSearch.Masked(quantization, dimensions, "?")} {operators}",
                }.AgainstColumns([.. names]), ["vector"]))
                .As(),
            SchemaSpec<T>.Check { Name: var name, Condition: var condition } => PostgresSchema.Rendered(condition, entity)
                .Map(expression => fun(() => table.CheckConstraints.Add(new TableCheckConstraint(name, expression)))().Return(Nothing)),
            SchemaSpec<T>.ForeignKey { Name: var name, Target: var target, Columns: var columns, OnDelete: var onDelete } => (
                    Named(entity, columns.Map(static pair => pair.From)),
                    Optional(sources.Mapping.GetEntityDescriptor(target)).ToFin(Fault.Of(DataReason.Invalid, (Key: name, Target: target))))
                .Apply((names, referenced) => (Names: names, Referenced: referenced))
                .As()
                .Bind(held => columns
                    .Traverse(pair => Optional(held.Referenced[pair.To]).Map(static column => column.ColumnName).ToFin(Fault.Of(DataReason.Invalid, (Key: name, Column: pair.To))))
                    .As()
                    .Map(linked => fun(() => table.ForeignKeys.Add(new ForeignKey(name) {
                        ColumnNames = [.. held.Names],
                        LinkedNames = [.. linked],
                        LinkedTable = new PostgresqlObjectName(PostgresSources.SchemaOf(held.Referenced), held.Referenced.TableName),
                        OnDelete = onDelete switch {
                            DeleteAction.Restrict => CascadeAction.Restrict,
                            DeleteAction.Cascade => CascadeAction.Cascade,
                            DeleteAction.SetNull => CascadeAction.SetNull,
                        },
                    }))().Return(Nothing))),
            SchemaSpec<T>.Default { Column: var column, Expression: var expression } => Shaped(entity, table, column, held => held.DefaultExpression = expression),
            SchemaSpec<T>.Computed { Column: var column, Expression: var expression } => Shaped(entity, table, column, held => (held.ComputedExpression, held.ComputedColumnIsStored) = (expression, false)),
            SchemaSpec<T>.Stored { Column: var column, Expression: var expression } => Shaped(entity, table, column, held => (held.ComputedExpression, held.ComputedColumnIsStored) = (expression, true)),
            SchemaSpec<T>.TemporalUnique { Name: var name, Keys: var keys, Period: var period } => Named(entity, keys.Add(period)).Map(names => (
                Seq("btree_gist"),
                Seq((name, $"ALTER TABLE {PostgresSources.Qualified(entity)} ADD CONSTRAINT {PostgresSources.Quote(name)} UNIQUE ({string.Join(", ", names.Init.Map(PostgresSources.Quote))}, {names.Last.Map(PostgresSources.Quote).IfNone(string.Empty)} WITHOUT OVERLAPS)")))),
        };

    private static (Seq<string> Extensions, Seq<(string Name, string Sql)> Temporal) Nothing() => ([], []);

    private static (Seq<string> Extensions, Seq<(string Name, string Sql)> Temporal) Indexed(Table table, IndexDefinition index, Seq<string> extensions)
        => fun(() => table.Indexes.Add(index))().Return(() => (extensions, Seq<(string Name, string Sql)>()));

    private static Fin<Seq<string>> Named<T>(EntityDescriptor entity, Seq<ColumnRef<T>> columns) where T : class
        => columns.Traverse(column => Optional(entity[column.MemberName]).Map(static held => held.ColumnName).ToFin(Fault.Of(DataReason.Invalid, (entity.TableName, Column: column.MemberName)))).As();

    private static Fin<(Seq<string> Extensions, Seq<(string Name, string Sql)> Temporal)> Shaped<T>(EntityDescriptor entity, Table table, ColumnRef<T> column, Action<TableColumn> shape) where T : class
        => Named(entity, Seq(column))
            .Bind(names => names.Head.Bind(name => Optional(table.ColumnFor(name))).ToFin(Fault.Of(DataReason.Invalid, (entity.TableName, Column: column.MemberName))))
            .Map(held => fun(shape)(held).Return(Nothing));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PostgresSchema {
    private static readonly HashMap<DataType, string> s_types = HashMap(
        (DataType.Boolean, "boolean"), (DataType.Int16, "smallint"), (DataType.Int32, "integer"), (DataType.Int64, "bigint"),
        (DataType.Single, "real"), (DataType.Double, "double precision"), (DataType.Decimal, "numeric"), (DataType.Guid, "uuid"),
        (DataType.Char, "text"), (DataType.VarChar, "text"), (DataType.Text, "text"), (DataType.NChar, "text"), (DataType.NVarChar, "text"), (DataType.NText, "text"),
        (DataType.Binary, "bytea"), (DataType.VarBinary, "bytea"), (DataType.Blob, "bytea"),
        (DataType.Date, "date"), (DataType.DateTime, "timestamp"), (DataType.DateTime2, "timestamp"), (DataType.DateTimeOffset, "timestamptz"), (DataType.Interval, "interval"),
        (DataType.Json, "json"), (DataType.BinaryJson, "jsonb"));
    private static readonly PostgresqlMigrator s_migrator = new() { BuildIndexesConcurrentlyOnAlter = true };
    private static readonly DefaultMigrationLogger s_silent = new(TextWriter.Null);

    internal static Fin<IO<IO<Seq<SchemaStep>>>> Apply(PostgresInterpreter target, SchemaMode mode)
        => Desired(target.Sources).Bind(desired => target.Direct(connection => IO
            .liftAsync(env => connection.TryGetGlobalLock(Key(target.Sources), env.Token))
            .Bind(attained => attained.Succeeded
                ? Reconciled(connection, target.Sources, desired.Tables, desired.Objects, mode).Finally(IO.liftAsync(env => connection.ReleaseGlobalLock(Key(target.Sources), env.Token).ToUnit()))
                : IO.fail<Seq<SchemaStep>>(Fault.Of(DataReason.SchemaBlocked, (target.Sources.Address.DatabaseSchema, attained.Reason))))));

    // --- [OBJECTS]

    internal static Fin<Table> Tabled(EntityDescriptor entity, HashMap<string, string> vectors)
        => toSeq(entity.Columns)
            .Traverse(column => (Optional(column.DbType) || vectors.Find(column.MemberName) || s_types.Find(column.GetDbDataType(true).DataType))
                .Map(type => new TableColumn(column.ColumnName, type) { AllowNulls = column.CanBeNull && !column.IsPrimaryKey })
                .ToFin(Fault.Of(DataReason.Invalid, (entity.TableName, column.ColumnName, column.DataType))))
            .As()
            .Map(columns => columns.Fold(
                new Table(new PostgresqlObjectName(PostgresSources.SchemaOf(entity), entity.TableName)) { AddOnlyMigrations = true },
                static (table, column) => fun(() => table.AddColumn(column))().Return(() => table)))
            .Map(table => fun(() => table.SetPrimaryKeyOrder(toSeq(entity.Columns).Filter(static column => column.IsPrimaryKey).OrderBy(static column => column.PrimaryKeyOrder)
                .Map(column => fun(() => table.ModifyColumn(column.ColumnName).AsPrimaryKey())().Return(() => column.ColumnName))
                .Strict()))().Return(() => table));

    internal static Trigger Notified(PostgresSources sources, EntityDescriptor entity, Option<string> channel)
        => new(
            new PostgresqlObjectName(PostgresSources.SchemaOf(entity), $"{entity.TableName}_notify"),
            new PostgresqlObjectName(PostgresSources.SchemaOf(entity), entity.TableName),
            $"{PostgresSources.Quote(sources.Address.DatabaseSchema)}.notify_change('{channel.Bind(member => Optional(entity[member])).Map(static column => column.ColumnName).IfNone(string.Empty)}', '{toSeq(entity.Columns).Filter(static column => column.IsPrimaryKey).OrderBy(static column => column.PrimaryKeyOrder).Map(static column => column.ColumnName).Last.IfNone(string.Empty)}')") {
            Timing = TriggerTiming.After,
            Events = TriggerEvents.Insert | TriggerEvents.Update | TriggerEvents.Delete,
        };

    internal static Fin<string> Rendered<T>(Filter<T> filter, EntityDescriptor entity) where T : class
        => filter switch {
            Filter<T>.All { Terms: var terms } => terms.Traverse(term => Rendered(term, entity)).As().Map(static parts => parts.IsEmpty ? "true" : $"({string.Join(" AND ", parts)})"),
            Filter<T>.Any { Terms: var terms } => terms.Traverse(term => Rendered(term, entity)).As().Map(static parts => parts.IsEmpty ? "false" : $"({string.Join(" OR ", parts)})"),
            Filter<T>.Not { Term: var term } => Rendered(term, entity).Map(static part => $"(NOT {part})"),
            Filter<T>.Compare { Column: var column, Op: var op, Value: var value } => (Columned(entity, column), Literal(value))
                .Apply((name, literal) => op switch {
                    CompareOp.Eq => $"{name} = {literal}",
                    CompareOp.Lt => $"{name} < {literal}",
                    CompareOp.Le => $"{name} <= {literal}",
                    CompareOp.Gt => $"{name} > {literal}",
                    CompareOp.Ge => $"{name} >= {literal}",
                    CompareOp.Contains => $"strpos({name}, {literal}) > 0",
                    CompareOp.StartsWith => $"{name} ^@ {literal}",
                    CompareOp.EndsWith => $"right({name}, length({literal})) = {literal}",
                })
                .As(),
            Filter<T>.In { Column: var column, Values: var values } => (Columned(entity, column), values.Traverse(Literal).As())
                .Apply(static (name, literals) => $"{name} IN ({string.Join(", ", literals)})")
                .As(),
            Filter<T>.IsNull { Column: var column } => Columned(entity, column).Map(static name => $"{name} IS NULL"),
        };

    private static Fin<string> Columned<T>(EntityDescriptor entity, ColumnRef<T> column) where T : class
        => Optional(entity[column.MemberName]).Map(static held => PostgresSources.Quote(held.ColumnName)).ToFin(Fault.Of(DataReason.Invalid, (entity.TableName, Column: column.MemberName)));

    private static Fin<string> Literal(FilterValue value)
        => value switch {
            FilterValue.Flag { Value: var flag } => flag ? "true" : "false",
            FilterValue.Integer { Value: var integer } => integer.ToString(CultureInfo.InvariantCulture),
            FilterValue.Real { Value: var real } => real.ToString("R", CultureInfo.InvariantCulture),
            FilterValue.Exact { Value: var exact } => exact.ToString(CultureInfo.InvariantCulture),
            FilterValue.Text { Value: var text } => $"'{SchemaUtils.EscapeLiteral(text)}'",
            FilterValue.Uuid { Value: var id } => $"'{id:D}'::uuid",
            FilterValue.Timestamp { Value: var instant } => $"'{InstantPattern.ExtendedIso.Format(instant)}'::timestamptz",
            FilterValue.CalendarDate { Value: var date } => $"'{LocalDatePattern.Iso.Format(date)}'::date",
            FilterValue.Binary or FilterValue.Choice => Fault.Of(DataReason.Invalid, value),
        };

    private static int Key(PostgresSources sources) => unchecked((int)(uint)(ContentKeys.Of("schema", hash => hash.Text(sources.Address.DatabaseSchema)) & uint.MaxValue));

    private static Fin<(Seq<Declared> Tables, Seq<ISchemaObject> Objects)> Desired(PostgresSources sources)
        => (sources.Address.Schema.ToSeq().Bind(schema => schema.Entities(new TableReader(sources))).Traverse(identity).As(),
                PostgresSources.Library.Traverse(row => map(
                    sources.Mapping.GetEntityDescriptor(row.Row),
                    entity => Tabled(entity, []).Map(table => new Declared(row.Row == typeof(WorkRow) ? Queued(table) : table, Notified(sources, entity, Some(row.Channel)), [], [], [], [], [])))).As())
            .Apply(static (entities, library) => entities + library)
            .As()
            .Map(tables => (
                tables,
                tables.Bind(static table => table.Extensions).Distinct().Map(ISchemaObject (name) => new Extension(name))
                    + Seq<ISchemaObject>(Function.ForSql($$"""
                        CREATE OR REPLACE FUNCTION {{PostgresSources.Quote(sources.Address.DatabaseSchema)}}.notify_change() RETURNS trigger LANGUAGE plpgsql AS $function$
                        DECLARE
                            held jsonb := to_jsonb(CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END);
                            channel text := COALESCE(held ->> NULLIF(TG_ARGV[0], ''), TG_TABLE_NAME);
                            payload text := json_build_object('k', held ->> TG_ARGV[1], 'o', CASE WHEN TG_OP = 'DELETE' THEN '{{nameof(ChangeKind.Deleted)}}' ELSE '{{nameof(ChangeKind.Upserted)}}' END)::text;
                        BEGIN
                            PERFORM pg_notify(
                                CASE WHEN octet_length(channel) < 64 THEN channel ELSE md5(channel) END,
                                CASE WHEN octet_length(payload) < 8000 THEN payload ELSE '' END);
                            RETURN NULL;
                        END
                        $function$;
                        """))
                    + tables.Map(ISchemaObject (table) => table.Table)
                    + tables.Map(ISchemaObject (table) => table.Notifier)
                    + PostgresMarten.Objects(sources)));

    private static Table Queued(Table table)
        => fun(() => {
            _ = Optional(table.ColumnFor("id")).Iter(static column => column.DefaultExpression = "uuidv7()");
            table.CheckConstraints.Add(new TableCheckConstraint("ck_work_lease", "(token IS NULL) = (lease_until IS NULL)"));
            table.Indexes.Add(new IndexDefinition("ux_work_dedupe") {
                IsUnique = true,
                Predicate = $"dedupe_key IS NOT NULL AND status IN ({WorkStatus.Ready:D}, {WorkStatus.Leased:D})",
            }.AgainstColumns("queue", "partition", "dedupe_key"));
            table.Indexes.Add(new IndexDefinition("ix_work_ready") { Predicate = $"status = {WorkStatus.Ready:D}" }.AgainstColumns("queue", "priority DESC", "visible_at", "id"));
            table.Indexes.Add(new IndexDefinition("ix_work_leased") { Predicate = $"status = {WorkStatus.Leased:D}" }.AgainstColumns("queue", "lease_until"));
        })().Return(() => table);

    // --- [PHASES]

    private static IO<Seq<SchemaStep>> Reconciled(NpgsqlConnection connection, PostgresSources sources, Seq<Declared> tables, Seq<ISchemaObject> objects, SchemaMode mode)
        => (from rows in useAsync(IO.lift(() => new DataConnection(new DataOptions().UseConnection(PostgresSources.Provider, connection, false))))
            from invalid in IO.liftAsync(env => rows.QueryToArrayAsync<string>(
                """
                SELECT format('%I.%I', space.nspname, relation.relname)
                FROM pg_index AS held JOIN pg_class AS relation ON relation.oid = held.indexrelid JOIN pg_namespace AS space ON space.oid = relation.relnamespace
                WHERE NOT held.indisvalid AND space.nspname = @schema
                """,
                env.Token,
                new DataParameter("schema", sources.Address.DatabaseSchema)))
            let stale = toSeq(invalid).Map(static name => new SchemaStep.Alter(name, $"DROP INDEX CONCURRENTLY {name}"))
            from cleared in mode is SchemaMode.PlanOnly ? IO.pure(Seq<int>()) : stale.MapM(step => PostgresInterpreter.Executed(connection, step.Sql))
            from planned in Planned(connection, sources, tables, objects, mode)
            from validated in planned.Validations.MapM(statement => PostgresInterpreter.Executed(connection, statement))
            from settled in when(planned.Applies, IO
                .liftAsync(env => SchemaMigration.DetermineAsync(connection, s_migrator, env.Token, [.. objects]))
                .Bind(migration => IO.liftAsync(env => s_migrator.ApplyAllAsync(
                    connection,
                    new SchemaMigration(migration.Deltas.Where(delta => mode is SchemaMode.ApplyAllowRebuild || delta.Difference is SchemaPatchDifference.Create or SchemaPatchDifference.Update)),
                    mode is SchemaMode.ApplyAllowRebuild ? AutoCreate.All : AutoCreate.CreateOrUpdate,
                    s_silent,
                    env.Token).ToUnit()))
                .Bind(_ => tables.Bind(static table => table.Temporal.Map(constraint => (table.Table, constraint.Name, constraint.Sql))).MapM(constraint => IO
                    .liftAsync(env => rows.ExecuteAsync<bool>(
                        "SELECT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = @name AND conrelid = to_regclass(@table))",
                        env.Token,
                        new DataParameter("name", constraint.Name),
                        new DataParameter("table", constraint.Table.Identifier.QualifiedName)))
                    .Bind(present => present ? IO.pure(0) : PostgresInterpreter.Executed(connection, constraint.Sql))))
                .Bind(_ => sources.Owned.MapM(static owned => IO.liftAsync(env => owned.ReloadTypesAsync(env.Token).ToUnit())))
                .Map(static _ => unit))
            select stale.Map(SchemaStep (step) => step) + planned.Steps)
            .Bracket();

    private static IO<(Seq<SchemaStep> Steps, Seq<string> Validations, bool Applies)> Planned(NpgsqlConnection connection, PostgresSources sources, Seq<Declared> tables,
        Seq<ISchemaObject> objects, SchemaMode mode)
        => (from transaction in useAsync(IO.liftVAsync(env => connection.BeginTransactionAsync(env.Token)))
            from renamed in tables.Bind(static table => table.Renames).MapM(statement => PostgresInterpreter.Executed(connection, statement))
            from migration in IO.liftAsync(env => SchemaMigration.DetermineAsync(connection, s_migrator, env.Token, [.. objects]))
            let existing = tables.Choose(declared => toSeq(migration.Deltas)
                .Choose(delta => delta is TableDelta { Expected: var expected, Actual: { } actual } && ReferenceEquals(expected, declared.Table) ? Some(actual) : None)
                .Head
                .Map(actual => (Declared: declared, Existing: actual)))
            let retired = existing.Bind(held => Retirements(held.Declared, held.Existing, mode))
                + sources.Address.Schema.ToSeq().Bind(static schema => schema.RetiredTables).Map(name => (
                    Step: (SchemaStep)new SchemaStep.Alter(name, $"DROP TABLE IF EXISTS {PostgresSources.Quote(sources.Address.DatabaseSchema)}.{PostgresSources.Quote(name)}"),
                    Runs: true))
            let steps = Steps(migration, tables) + retired.Map(static held => held.Step)
            let applies = mode is not SchemaMode.PlanOnly && !steps.Exists(static step => step is SchemaStep.Hazard)
            let pending = existing.Bind(static held => Constraints(held.Declared.Table, held.Existing))
            from changed in applies
                ? retired.Filter(static held => held.Runs).Bind(static held => held.Step switch {
                    SchemaStep.Alter { Sql: var statement } => Seq(statement),
                    SchemaStep.Rebuild { Sql: var statements } => statements,
                    SchemaStep.Create or SchemaStep.Hazard => [],
                })
                    .Concat(pending.Map(static constraint => constraint.Add))
                    .MapM(statement => PostgresInterpreter.Executed(connection, statement))
                    .Bind(_ => IO.liftAsync(env => transaction.CommitAsync(env.Token).ToUnit()))
                : IO.liftAsync(env => transaction.RollbackAsync(env.Token).ToUnit())
            select (steps, applies ? pending.Map(static constraint => constraint.Validate) : [], applies))
            .Bracket();

    private static Seq<SchemaStep> Steps(SchemaMigration migration, Seq<Declared> tables)
        => toSeq(migration.Deltas).Bind(delta => map(
            delta.SchemaObject.Identifier.QualifiedName,
            identifier => (delta.Difference switch {
                SchemaPatchDifference.Create => Seq<SchemaStep>(new SchemaStep.Create(identifier, Written(delta))),
                SchemaPatchDifference.Update => Seq<SchemaStep>(new SchemaStep.Alter(identifier, Written(delta))),
                SchemaPatchDifference.Invalid => Seq<SchemaStep>(new SchemaStep.Rebuild(identifier, [Written(delta)])),
                SchemaPatchDifference.None => [],
            })
                + (delta is ISchemaObjectDeltaWithWithheldDrops { WithheldDrops: var drops }
                    ? toSeq(drops)
                        .Filter(entry => !tables
                            .Find(table => ReferenceEquals(table.Table, delta.SchemaObject))
                            .ToSeq()
                            .Bind(static table => table.Dropped)
                            .Exists(name => string.Equals(entry, $"column {name}", StringComparison.OrdinalIgnoreCase)))
                        .Map(SchemaStep (entry) => new SchemaStep.Hazard(identifier, entry))
                    : [])
                + (delta is ISchemaObjectDeltaWithReason { InvalidReason: { } reason } ? Seq<SchemaStep>(new SchemaStep.Hazard(identifier, reason)) : [])));

    private static Seq<(SchemaStep Step, bool Runs)> Retirements(Declared declared, Table existing, SchemaMode mode)
        => declared.Dropped
            .Choose(name => Optional(existing.ColumnFor(name)))
            .Map(column => (Step: (SchemaStep)new SchemaStep.Alter(existing.Identifier.QualifiedName, column.DropColumnSql(existing)), Runs: true))
            + toSeq(declared.Table.Columns)
                .Choose(column => Optional(existing.ColumnFor(column.Name)).Filter(held => !column.Equals(held)).Map(_ => column))
                .Map(column => (declared.Retyped.Exists(name => string.Equals(name, column.Name, StringComparison.OrdinalIgnoreCase)), mode) switch {
                    (true, SchemaMode.ApplyAllowRebuild or SchemaMode.PlanOnly) => (Step: (SchemaStep)new SchemaStep.Rebuild(declared.Table.Identifier.QualifiedName, [
                        $"ALTER TABLE {declared.Table.Identifier.QualifiedName} ALTER COLUMN {column.QuotedName} TYPE {column.Type} USING {column.QuotedName}::{column.Type}",
                    ]), Runs: true),
                    (true, SchemaMode.ApplySafe) or (false, _) => (Step: new SchemaStep.Hazard(declared.Table.Identifier.QualifiedName, column.Name), Runs: false),
                });

    private static Seq<(string Add, string Validate)> Constraints(Table declared, Table existing)
        => toSeq(declared.CheckConstraints)
            .Filter(check => !existing.CheckConstraints.Any(held => string.Equals(held.Name, check.Name, StringComparison.OrdinalIgnoreCase)))
            .Map(check => (
                Add: $"ALTER TABLE {declared.Identifier.QualifiedName} ADD CONSTRAINT {PostgresSources.Quote(check.Name)} CHECK ({check.Expression}) NOT VALID",
                Validate: $"ALTER TABLE {declared.Identifier.QualifiedName} VALIDATE CONSTRAINT {PostgresSources.Quote(check.Name)}"))
            + toSeq(declared.ForeignKeys)
                .Filter(key => !existing.ForeignKeys.Any(held => string.Equals(held.Name, key.Name, StringComparison.OrdinalIgnoreCase)))
                .Map(key => (
                    Add: $"{key.ToDDL(declared).TrimEnd(';', ' ', '\n', '\r')} NOT VALID",
                    Validate: $"ALTER TABLE {declared.Identifier.QualifiedName} VALIDATE CONSTRAINT {PostgresSources.Quote(key.Name)}"));

    private static string Written(ISchemaObjectDelta delta) {
        using StringWriter writer = new(CultureInfo.InvariantCulture);
        _ = s_migrator.WriteUpdate(writer, delta);
        return writer.ToString();
    }
}
