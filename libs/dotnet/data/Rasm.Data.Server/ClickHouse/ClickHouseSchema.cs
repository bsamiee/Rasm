using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.DataProvider;
using LinqToDB.DataProvider.ClickHouse;
using LinqToDB.Internal.SqlProvider;
using LinqToDB.Mapping;
using LinqToDB.SqlQuery;
using NodaTime;
using Rasm.Data.Records;
using Rasm.Traversals;

namespace Rasm.Data.Server.ClickHouse;

// --- [MODELS] --------------------------------------------------------------------------

[Table("tables", Database = "system")]
file sealed record SystemTable(
    [property: Column("database")] string Database,
    [property: Column("name")] string Name,
    [property: Column("engine_full")] string EngineFull) {
    internal bool Declares(string clauses, params Seq<string> following)
        => string.Equals(EngineFull, clauses, StringComparison.Ordinal) || following.Exists(clause => EngineFull.StartsWith($"{clauses} {clause} ", StringComparison.Ordinal));
}

[Table("columns", Database = "system")]
file sealed record SystemColumn(
    [property: Column("database")] string Database,
    [property: Column("table")] string Table,
    [property: Column("name")] string Name,
    [property: Column("type")] string Type,
    [property: Column("default_kind")] string DefaultKind,
    [property: Column("default_expression")] string DefaultExpression,
    [property: Column("compression_codec")] string Codec) {
    internal Seq<SchemaStep> Changes(string catalog, string table, SystemColumn live) {
        string modify = $"ALTER TABLE {ClickHouseTypes.Qualified(catalog, table)} MODIFY COLUMN {ClickHouseTypes.Quoted(Name)}";
        return Seq<(bool Differs, SchemaStep Step)>(
                (
                    Differs: !string.Equals(Type, live.Type, StringComparison.Ordinal),
                    Step: new SchemaStep.Rebuild(table, [$"{modify} {Type}"])),
                (
                    Differs: (DefaultKind, DefaultExpression) != (live.DefaultKind, live.DefaultExpression),
                    Step: new SchemaStep.Alter(table, DefaultKind.Length is 0 ? $"{modify} REMOVE {live.DefaultKind}" : $"{modify} {DefaultKind} {DefaultExpression}")),
                (
                    Differs: !string.Equals(Codec, live.Codec, StringComparison.Ordinal),
                    Step: new SchemaStep.Alter(table, Codec.Length is 0 ? $"{modify} REMOVE CODEC" : $"{modify} {Codec}")))
            .Filter(static change => change.Differs)
            .Map(static change => change.Step);
    }
}

file sealed class DeclaredTable(string catalog, string name, Seq<(string Name, string Definition)> columns, TableLayout layout, Option<string> renamedFrom,
    Seq<(string From, string To)> renamedColumns, HashSet<string> dropped, HashSet<string> retyped, HashSet<string> generated) {

    // --- [STATEMENTS]

    private readonly string _listed = string.Join(", ", columns.Map(static column => $"{ClickHouseTypes.Quoted(column.Name)} {column.Definition}"));

    internal Seq<(string Database, string Name)> Names => name.Cons(renamedFrom.ToSeq()).Map(table => (catalog, table));

    internal IO<(string Temporary, string Structure, string Clauses)> Prepare(DataConnection session)
        => from id in IO.lift(static () => Guid.CreateVersion7())
           let temporary = $"_{id:N}"
           let create = $"CREATE TEMPORARY TABLE {ClickHouseTypes.Quoted(temporary)} ({_listed})"
           from created in IO.liftAsync(env => session.ExecuteAsync(create, env.Token))
           from structure in Canonical(session, layout.Structure)
           from clauses in layout.Ttl.Traverse(_ => Canonical(session, layout.Clauses)).As()
           select (Temporary: temporary, Structure: structure, Clauses: clauses.IfNone(structure));

    private static IO<string> Canonical(DataConnection session, string clauses) {
        const string Marker = " ENGINE = ";
        return IO.liftAsync(env => session.ExecuteAsync<string>(
                "SELECT formatQuerySingleLine(@q)",
                DataParameter.VarChar("q", $"CREATE TABLE t (c UInt8){Marker}{clauses}"),
                env.Token))
            .Bind(static text => text.IndexOf(Marker, StringComparison.Ordinal) is var at and >= 0
                ? IO.pure(text[(at + Marker.Length)..])
                : IO.fail<string>(Fault.Of(DataReason.Corrupt, (Engine: typeof(ClickHouseSchema), Formatted: text))));
    }

    // --- [STEPS]

    internal Seq<SchemaStep> Steps(HashMap<(string Database, string Name), SystemTable> tables, ILookup<(string Database, string Table), SystemColumn> columnsByTable,
        (string Temporary, string Structure, string Clauses) target) {
        Option<SystemTable> named = tables.Find((catalog, name));
        Option<SystemTable> former = renamedFrom.Filter(previous => !string.Equals(previous, name, StringComparison.Ordinal))
            .Bind(previous => tables.Find((catalog, previous)));
        return named.Bind(_ => former.Map<Seq<SchemaStep>>(previous => [new SchemaStep.Hazard(name, $"both {previous.Name} and {name} exist")]))
            .IfNone(() => (named || former).Match(
                Some: live => Altered(live, toSeq(columnsByTable[(catalog, live.Name)]), toSeq(columnsByTable[("", target.Temporary)]), target),
                None: () => [new SchemaStep.Create(name, $"CREATE TABLE {ClickHouseTypes.Qualified(catalog, name)} ({_listed}) ENGINE = {layout.Clauses}")]));
    }

    private Seq<SchemaStep> Altered(SystemTable live, Seq<SystemColumn> current, Seq<SystemColumn> wanted, (string Temporary, string Structure, string Clauses) target) {
        string table = ClickHouseTypes.Qualified(catalog, name);
        SchemaStep Alter(string change) => new SchemaStep.Alter(name, $"ALTER TABLE {table} {change}");

        HashSet<string> existing = toHashSet(current.Map(static column => column.Name));
        Seq<(string From, string To)> renames = renamedColumns.Filter(pair => existing.Contains(pair.From) && !existing.Contains(pair.To)).Strict();
        ILookup<string, string> targets = renames.ToLookup(static pair => pair.From, static pair => pair.To, StringComparer.Ordinal);
        ILookup<string, SystemColumn> present = current.ToLookup(column => targets[column.Name].FirstOrDefault() ?? column.Name, StringComparer.Ordinal);
        HashSet<string> declared = toHashSet(wanted.Map(static column => column.Name));
        Seq<(SystemColumn Declared, SystemColumn Live)> shared = wanted
            .Bind(column => toSeq(present[column.Name]).Map(held => (Declared: column, Live: held)))
            .Strict();
        (Seq<SystemColumn> removed, Seq<SystemColumn> unknown) = current
            .Filter(column => !declared.Contains(column.Name) && !targets.Contains(column.Name))
            .Partition(column => dropped.Contains(column.Name));

        Seq<SchemaStep> hazards = (unknown.Map(static column => column.Name)
                + columns.Filter(column => !declared.Contains(column.Name)).Map(static column => column.Name)
                + toSeq(targets.Where(static matches => matches.Skip(1).Any()).Select(static matches => matches.Key))
                + toSeq(present.Where(static matches => matches.Skip(1).Any()).Select(static matches => matches.Key))
                + shared.Filter(pair => !string.Equals(pair.Declared.Type, pair.Live.Type, StringComparison.Ordinal) && !retyped.Contains(pair.Declared.Name))
                    .Map(static pair => pair.Declared.Name))
            .Distinct()
            .Map(SchemaStep (reason) => new SchemaStep.Hazard(name, reason));
        Seq<SchemaStep> rename = string.Equals(live.Name, name, StringComparison.Ordinal)
            ? []
            : [new SchemaStep.Alter(name, $"RENAME TABLE {ClickHouseTypes.Qualified(catalog, live.Name)} TO {table}")];
        return hazards + rename + (live.Declares(target.Clauses, "SETTINGS"), live.Declares(target.Structure, "TTL", "SETTINGS")) switch {
            (false, false) => Seq(Rebuilt(table, target.Temporary, shared)),
            (var same, _) => renames.Map(pair => Alter($"RENAME COLUMN {ClickHouseTypes.Quoted(pair.From)} TO {ClickHouseTypes.Quoted(pair.To)}"))
                + columns.Filter(column => !present.Contains(column.Name)).Map(column => Alter($"ADD COLUMN {ClickHouseTypes.Quoted(column.Name)} {column.Definition}"))
                + shared.Filter(pair => retyped.Contains(pair.Declared.Name) || string.Equals(pair.Declared.Type, pair.Live.Type, StringComparison.Ordinal))
                    .Bind(pair => pair.Declared.Changes(catalog, name, pair.Live))
                + (same ? [] : Seq(Alter(layout.Ttl.Match(Some: static ttl => $"MODIFY TTL {ttl}", None: static () => "REMOVE TTL"))))
                + removed.Map(column => Alter($"DROP COLUMN {ClickHouseTypes.Quoted(column.Name)}")),
        };
    }

    private SchemaStep Rebuilt(string table, string temporary, Seq<(SystemColumn Declared, SystemColumn Live)> shared) {
        string rebuilt = ClickHouseTypes.Qualified(catalog, $"{temporary}_rebuild");
        Seq<(string To, string From)> carried = shared.Filter(pair => !generated.Contains(pair.Declared.Name))
            .Map(static pair => (To: ClickHouseTypes.Quoted(pair.Declared.Name), From: ClickHouseTypes.Quoted(pair.Live.Name)))
            .Strict();
        return carried.IsEmpty
            ? new SchemaStep.Hazard(name, "rebuilding would retain no writable column")
            : new SchemaStep.Rebuild(name, [
                $"CREATE TABLE {rebuilt} ({_listed}) ENGINE = {layout.Clauses}",
                $"INSERT INTO {rebuilt} ({string.Join(", ", carried.Map(static pair => pair.To))}) "
                + $"SELECT {string.Join(", ", carried.Map(static pair => pair.From))} FROM {table}",
                $"EXCHANGE TABLES {rebuilt} AND {table}",
                $"DROP TABLE {rebuilt}",
            ]);
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class ServerColumns(FluentMappingBuilder mapping) : EntityReader<Unit> {
    public override Unit Read<T>(Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements)
        => specs.Choose(static spec => spec switch {
            SchemaSpec<T>.Computed computed => Some(computed.Column),
            SchemaSpec<T>.Stored stored => Some(stored.Column),
            SchemaSpec<T>.Index or SchemaSpec<T>.Statistics or SchemaSpec<T>.Traffic or SchemaSpec<T>.Notices or SchemaSpec<T>.Partitioned
                or SchemaSpec<T>.TemporalUnique or SchemaSpec<T>.Bm25 or SchemaSpec<T>.Vector or SchemaSpec<T>.Check or SchemaSpec<T>.Default
                or SchemaSpec<T>.ForeignKey => None,
        }).Iter(column => mapping.Entity<T>().Property(column.Selector).HasSkipOnInsert(skipOnInsert: true).HasSkipOnUpdate(skipOnUpdate: true));
}

file sealed class TableReader(ClickHouseDatabase database, string catalog, ISqlBuilder types) : EntityReader<Either<Seq<SchemaStep>, DeclaredTable>> {
    public override Either<Seq<SchemaStep>, DeclaredTable> Read<T>(Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements) {
        EntityDescriptor entity = database.Mapping.GetEntityDescriptor(typeof(T));
        Option<TableLayout> layout = database.Layouts.Find(typeof(T));
        Seq<(SchemaSpec<T> Spec, Option<(ColumnRef<T> Column, string Sql)> Clause)> stated = specs
            .Filter(static spec => spec is not SchemaSpec<T>.Traffic { Workload: Workload.AppendOnly })
            .Map(static spec => (Spec: spec, Clause: spec switch {
                SchemaSpec<T>.Default { Column: var column, Expression: var expression } => Some((Column: column, Sql: $"DEFAULT {expression}")),
                SchemaSpec<T>.Computed { Column: var column, Expression: var expression } => Some((Column: column, Sql: $"ALIAS {expression}")),
                SchemaSpec<T>.Stored { Column: var column, Expression: var expression } => Some((Column: column, Sql: $"MATERIALIZED {expression}")),
                SchemaSpec<T>.Traffic or SchemaSpec<T>.Index or SchemaSpec<T>.Statistics or SchemaSpec<T>.Notices or SchemaSpec<T>.Partitioned
                    or SchemaSpec<T>.TemporalUnique or SchemaSpec<T>.Bm25 or SchemaSpec<T>.Vector or SchemaSpec<T>.Check or SchemaSpec<T>.ForeignKey => None,
            })).Strict();
        ILookup<string, string> clauses = stated
            .Choose(static row => row.Clause)
            .ToLookup(static item => item.Column.MemberName, static item => item.Sql, StringComparer.Ordinal);
        HashMap<string, ColumnCodec> codecs = layout.Map(static held => held.Codecs).IfNone(HashMap<string, ColumnCodec>());
        Seq<(string Name, Fin<string> Definition)> columns = toSeq(entity.Columns).Map(column => (
            Name: column.ColumnName,
            Definition: ClickHouseTypes.Named(types, column).Map(type => string.Join(' ', Seq(
                Some(type),
                Optional(clauses[column.MemberName].FirstOrDefault()),
                codecs.Find(column.ColumnName).Map(static codec => codec switch {
                    ColumnCodec.DoubleDelta => "CODEC(DoubleDelta, ZSTD)",
                    ColumnCodec.Gorilla => "CODEC(Gorilla)",
                    ColumnCodec.Delta => "CODEC(Delta, ZSTD)",
                    ColumnCodec.Zstd => "CODEC(ZSTD)",
                    ColumnCodec.Lz4 => "CODEC(LZ4)",
                })).Somes())))).Strict();
        Seq<SchemaStep> hazards = (stated.Filter(static row => row.Clause.IsNone).Map(static row => row.Spec.Name)
                + toSeq(clauses.Where(held => entity[held.Key] is null || held.Skip(1).Any()).Select(static held => held.Key))
                + columns.Filter(static column => column.Definition.IsFail).Map(static column => column.Name))
            .Map(SchemaStep (reason) => new SchemaStep.Hazard(entity.TableName, reason));
        Option<string> Named(ColumnRef<T> column) => Optional(entity[column.MemberName]).Map(static held => held.ColumnName);

        (Option<string> renamedTable, Seq<(string From, string To)> renames, HashSet<string> dropped, HashSet<string> retyped) = retirements.Fold(
            (Table: Option<string>.None, Columns: Seq<(string From, string To)>(), Dropped: HashSet<string>(), Retyped: HashSet<string>()),
            (held, entry) => entry switch {
                Retirement<T>.RenamedTable { From: var former } => held with { Table = held.Table || Some(former) },
                Retirement<T>.RenamedColumn { From: var former, To: var column } => held with {
                    Columns = held.Columns + Named(column).Map(name => (From: former, To: name)).ToSeq(),
                },
                Retirement<T>.DroppedColumn { Column: var column } => held with { Dropped = held.Dropped.TryAdd(column) },
                Retirement<T>.RetypedColumn { Column: var column } => held with { Retyped = Named(column).Fold(held.Retyped, static (set, name) => set.TryAdd(name)) },
            });
        HashSet<string> generated = toHashSet(stated.Filter(static row => row.Spec is SchemaSpec<T>.Stored or SchemaSpec<T>.Computed)
            .Choose(static row => row.Clause)
            .Choose(clause => Named(clause.Column)));

        return layout.Match<Either<Seq<SchemaStep>, DeclaredTable>>(
            Some: held => hazards.IsEmpty
                ? new DeclaredTable(
                    entity.DatabaseName ?? catalog,
                    entity.TableName,
                    columns.Choose(static column => column.Definition.ToOption().Map(definition => (column.Name, Definition: definition))).Strict(),
                    held,
                    renamedTable,
                    renames,
                    dropped,
                    retyped,
                    generated)
                : hazards,
            None: () => hazards.Add(new SchemaStep.Hazard(entity.TableName, typeof(T).Name)));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ClickHouseTypes {
    internal static IDataProvider Provider { get; } = ClickHouseTools.GetDataProvider(ClickHouseProvider.ClickHouseDriver);

    private const string Instants = "DateTime64(7, 'UTC')";

    private static readonly NumberFormatInfo s_numbers = new() { NaNSymbol = "nan", PositiveInfinitySymbol = "inf", NegativeInfinitySymbol = "-inf" };

    internal static MappingSchema Schema { get; } = Seq(
            Scalar(new DbDataType(typeof(DateTime), DataType.DateTime64, Instants)),
            Scalar(new DbDataType(typeof(DateTimeOffset), DataType.DateTime64, Instants)),
            Literal(static (DateTime at) => at, Timestamp),
            Literal(static (DateTimeOffset at) => at.UtcDateTime, Timestamp),
            Scalar(new DbDataType(typeof(decimal), DataType.Decimal256, dbType: null, length: null, precision: null, scale: 28)),
            Scalar(new DbDataType(typeof(float[]), DataType.Vector32, "Array(Float32)")),
            Literal(static (float[] vector) => (ReadOnlyMemory<float>)vector, Vector),
            Stored(
                DataType.DateTime64,
                Instants,
                static at => at.ToDateTimeUtc(),
                static (DateTime read) => Instant.FromDateTimeUtc(DateTime.SpecifyKind(read, DateTimeKind.Utc)),
                static (sql, at) => Timestamp(sql, at.ToDateTimeUtc())),
            Stored(
                DataType.Date32,
                "Date32",
                static date => date.ToDateOnly(),
                static (DateTime read) => LocalDate.FromDateTime(read),
                static (sql, date) => sql.Append(CultureInfo.InvariantCulture, $"toDate32('{date.ToDateOnly():yyyy-MM-dd}')")),
            Stored(
                DataType.Int128,
                "Int128",
                static span => span.ToBigIntegerNanoseconds(),
                static (BigInteger read) => NodaTime.Duration.FromNanoseconds(read),
                static (sql, span) => sql.Append(CultureInfo.InvariantCulture, $"toInt128('{span.ToBigIntegerNanoseconds()}')")),
            Stored(
                DataType.Vector32,
                "Array(Float32)",
                static vector => vector.ToArray(),
                static (float[] read) => new ReadOnlyMemory<float>(read),
                Vector))
        .Fold(new MappingSchema(), static (schema, register) => register(schema));

    internal static string Quoted(string name) => $"`{name.Replace(@"\", @"\\", StringComparison.Ordinal).Replace("`", @"\`", StringComparison.Ordinal)}`";

    internal static string Qualified(string database, string name) => $"{Quoted(database)}.{Quoted(name)}";

    internal static Fin<string> Named(ISqlBuilder builder, ColumnDescriptor column) {
        DbDataType dataType = column.GetDbDataType(completeDataType: true);
        return Try.lift(() => builder.BuildDataType(new StringBuilder(), dataType).ToString())
            .Run()
            .Map(type => column is { DbType: null, CanBeNull: true } && dataType.DataType is not (DataType.Json or DataType.Vector32)
                ? $"Nullable({type})"
                : type);
    }

    private static void Timestamp(StringBuilder sql, DateTime utc) => sql.Append(CultureInfo.InvariantCulture, $"CAST('{utc:yyyy-MM-dd HH:mm:ss.fffffff}' AS {Instants})");

    private static void Vector(StringBuilder sql, ReadOnlyMemory<float> vector)
        => sql.Append("CAST([")
            .AppendJoin(", ", MemoryMarshal.ToEnumerable(vector).Select(static value => value.ToString("R", s_numbers)))
            .Append("] AS Array(Float32))");

    private static Func<MappingSchema, MappingSchema> Literal<TValue, TBound>(Func<TValue, TBound> bind, Action<StringBuilder, TBound> write)
        => schema => schema.SetValueToSqlConverter(typeof(TValue), (sql, _, _, value) => write(sql, bind((TValue)value)));

    private static Func<MappingSchema, MappingSchema> Scalar(DbDataType type) => schema => fun(() => schema.AddScalarType(type.SystemType, new SqlDataType(type)))().Return(() => schema);

    private static Func<MappingSchema, MappingSchema> Stored<TValue, TBound, TRead>(
        DataType kind, string name, Func<TValue, TBound> bind, Func<TRead, TValue> read, Action<StringBuilder, TValue> write)
        => schema => schema
            .Stored(new SqlDataType(new DbDataType(typeof(TValue), kind, name)), bind, read)
            .SetValueToSqlConverter(typeof(TValue), (sql, _, _, value) => write(sql, (TValue)value));
}

internal static class ClickHouseSchema {
    internal static MappingSchema Mapped(StoreSchema schema) {
        MappingSchema mapping = new(schema.Mapping, ClickHouseTypes.Schema);
        FluentMappingBuilder fluent = new(mapping);
        _ = schema.Entities(new ServerColumns(fluent)).Strict();
        _ = fluent.Build();
        return mapping;
    }

    internal static IO<Seq<SchemaStep>> Reconcile(ClickHouseDatabase database, DataConnection session, SchemaMode mode) {
        IO<Unit> Execute(string statement) => IO.liftAsync(env => session.ExecuteAsync(statement, env.Token)).Map(static _ => unit);

        IO<Unit> Apply(SchemaStep step)
            => step switch {
                SchemaStep.Create create => Execute(create.Sql),
                SchemaStep.Alter alter => Execute(alter.Sql),
                SchemaStep.Rebuild { Sql: [var create, .., var drop] } rebuild =>
                    Execute(create).Using(_ => rebuild.Sql.Tail.Init.IterM(Execute), _ => Execute(drop)),
                SchemaStep.Rebuild rebuild => rebuild.Sql.IterM(Execute),
                SchemaStep.Hazard => IO.fail<Unit>(Fault.Of(DataReason.SchemaBlocked, step)),
            };

        return from current in IO.liftAsync(env => session.ExecuteAsync<string>("SELECT currentDatabase()", env.Token))
               from steps in Planned(database, session, current)
               from gated in IO.lift(StoreSchema.Gate(mode, steps))
               from applied in when(mode is not SchemaMode.PlanOnly, gated.IterM(Apply)).As()
               select gated;
    }

    private static IO<Seq<SchemaStep>> Planned(ClickHouseDatabase database, DataConnection session, string current) {
        ISqlBuilder types = session.DataProvider.CreateSqlBuilder(session.MappingSchema, session.Options);
        Seq<Either<Seq<SchemaStep>, DeclaredTable>> entities = database.Schema.Entities(new TableReader(database, current, types)).Strict();
        Seq<DeclaredTable> declared = entities.Choose(static entity => entity.ToOption()).Strict();
        Seq<string> retired = database.Schema.RetiredTables;
        Seq<(string Database, string Name)> targets = (declared.Bind(static table => table.Names) + retired.Map(name => (Database: current, Name: name))).Strict();
        string[] databases = [.. targets.Map(static table => table.Database).Distinct()];
        string[] names = [.. targets.Map(static table => table.Name).Distinct()];
        return from prepared in declared.MapM(table => table.Prepare(session))
               let temporary = prepared.Map(static target => target.Temporary).ToArray()
               from tables in IO.liftAsync(env => session.GetTable<SystemTable>()
                   .Where(table => Enumerable.Contains(databases, table.Database) && Enumerable.Contains(names, table.Name))
                   .ToArrayAsync(env.Token))
               from columns in IO.liftAsync(env => session.GetTable<SystemColumn>()
                   .Where(column => column.Database == ""
                       ? Enumerable.Contains(temporary, column.Table)
                       : Enumerable.Contains(databases, column.Database) && Enumerable.Contains(names, column.Table))
                   .ToArrayAsync(env.Token))
               let live = toHashMap(tables.Select(static table => (Key: (table.Database, table.Name), Value: table)))
               let columnsByTable = columns.ToLookup(static column => (column.Database, column.Table))
               select entities.Bind(static entity => entity.Swap().ToOption().IfNone(Seq<SchemaStep>()))
                   + declared.Zip(prepared, (table, target) => table.Steps(live, columnsByTable, target)).Flatten()
                   + retired.Filter(name => live.ContainsKey((current, name)))
                       .Map(SchemaStep (name) => new SchemaStep.Alter(name, $"DROP TABLE {ClickHouseTypes.Qualified(current, name)}"));
    }
}
