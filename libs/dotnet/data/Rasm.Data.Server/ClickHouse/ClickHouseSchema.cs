using System.Globalization;
using System.Numerics;
using System.Reflection;
using System.Text;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using LinqToDB.DataProvider;
using LinqToDB.DataProvider.ClickHouse;
using LinqToDB.Mapping;
using LinqToDB.SqlQuery;
using NodaTime;
using Rasm.Data.Records;
using Rasm.Traversals;

namespace Rasm.Data.Server.ClickHouse;

// --- [MODELS] --------------------------------------------------------------------------

[Table("tables", Database = "system")]
internal sealed record SystemTable(
    [property: Column("database")] string Database,
    [property: Column("name")] string Name,
    [property: Column("engine_full")] string EngineFull) {
    internal bool Declares(string clauses, params Seq<string> following)
        => string.Equals(EngineFull, clauses, StringComparison.Ordinal) || following.Exists(clause => EngineFull.StartsWith($"{clauses} {clause} ", StringComparison.Ordinal));
}

[Table("columns", Database = "system")]
internal sealed record SystemColumn(
    [property: Column("database")] string Database,
    [property: Column("table")] string Table,
    [property: Column("name")] string Name,
    [property: Column("type")] string Type,
    [property: Column("default_kind")] string DefaultKind,
    [property: Column("default_expression")] string DefaultExpression,
    [property: Column("compression_codec")] string Codec);

internal sealed record DeclaredTable(string Name, Seq<(string Name, string Definition)> Columns, TableLayout Layout, Option<string> RenamedFrom,
    Seq<(string From, string To)> RenamedColumns, Seq<string> DroppedColumns, Seq<string> RetypedColumns) {

    // --- [STATEMENTS]

    internal string Temporary(string name) => $"CREATE TEMPORARY TABLE {ClickHouseTypes.Quoted(name)} ({Listed})";

    private string Listed => string.Join(", ", Columns.Map(static column => $"{ClickHouseTypes.Quoted(column.Name)} {column.Definition}"));

    // --- [STEPS]

    internal Seq<SchemaStep> Steps(Seq<SystemTable> tables, Seq<SystemColumn> columns, Seq<SystemColumn> declared, string structure, string clauses)
        => (tables.Find(table => string.Equals(table.Name, Name, StringComparison.Ordinal)) || RenamedFrom.Bind(former => tables.Find(table => string.Equals(table.Name, former, StringComparison.Ordinal)))).Match(
            Some: live => Altered(live, columns.Filter(column => string.Equals(column.Table, live.Name, StringComparison.Ordinal)), declared, structure, clauses),
            None: () => [new SchemaStep.Create(Name, $"CREATE TABLE {ClickHouseTypes.Quoted(Name)} ({Listed}) ENGINE = {Layout.Clauses}")]);

    private Seq<SchemaStep> Altered(SystemTable live, Seq<SystemColumn> columns, Seq<SystemColumn> declared, string structure, string clauses) {
        string table = ClickHouseTypes.Quoted(Name);
        Func<string, SchemaStep> altered = change => new SchemaStep.Alter(Name, $"ALTER TABLE {table} {change}");
        Seq<(string From, SystemColumn Column)> present = columns.Map(column => (
            From: column.Name,
            Column: column with {
                Name = RenamedColumns
                    .Find(pair => string.Equals(pair.From, column.Name, StringComparison.Ordinal) && !columns.Exists(held => string.Equals(held.Name, pair.To, StringComparison.Ordinal)))
                    .Map(static pair => pair.To)
                    .IfNone(column.Name),
            }));
        Seq<(SystemColumn Declared, string From, SystemColumn Live)> shared = declared.Choose(wanted => present
            .Find(held => string.Equals(held.Column.Name, wanted.Name, StringComparison.Ordinal))
            .Map(held => (wanted, held.From, held.Column)));
        Seq<SchemaStep> hazards = present
                .Filter(held => !declared.Exists(wanted => string.Equals(wanted.Name, held.Column.Name, StringComparison.Ordinal)) && !DroppedColumns.Exists(name => string.Equals(name, held.From, StringComparison.Ordinal)))
                .Map(SchemaStep (held) => new SchemaStep.Hazard(Name, held.From))
            + shared
                .Filter(pair => !string.Equals(pair.Declared.Type, pair.Live.Type, StringComparison.Ordinal) && !RetypedColumns.Exists(name => string.Equals(name, pair.Declared.Name, StringComparison.Ordinal)))
                .Map(SchemaStep (pair) => new SchemaStep.Hazard(Name, pair.Declared.Name));
        Seq<SchemaStep> renamed = string.Equals(live.Name, Name, StringComparison.Ordinal) ? [] : [new SchemaStep.Alter(Name, $"RENAME TABLE {ClickHouseTypes.Quoted(live.Name)} TO {table}")];
        return hazards + renamed + (Same: live.Declares(clauses, "SETTINGS"), Structured: live.Declares(structure, "TTL", "SETTINGS")) switch {
            (false, false) => Rebuilt(table, shared.Map(static pair => (pair.Declared, pair.From))),
            (var same, _) => present
                    .Filter(static held => !string.Equals(held.From, held.Column.Name, StringComparison.Ordinal))
                    .Map(held => altered($"RENAME COLUMN {ClickHouseTypes.Quoted(held.From)} TO {ClickHouseTypes.Quoted(held.Column.Name)}"))
                + Columns
                    .Filter(column => !present.Exists(held => string.Equals(held.Column.Name, column.Name, StringComparison.Ordinal)))
                    .Map(column => altered($"ADD COLUMN {ClickHouseTypes.Quoted(column.Name)} {column.Definition}"))
                + shared.Bind(pair => Changed(table, altered, pair.Declared, pair.Live))
                + (same ? [] : Seq(altered(Layout.Ttl.Match(Some: static ttl => $"MODIFY TTL {ttl}", None: static () => "REMOVE TTL"))))
                + present
                    .Filter(held => DroppedColumns.Exists(name => string.Equals(name, held.From, StringComparison.Ordinal)) && !declared.Exists(wanted => string.Equals(wanted.Name, held.Column.Name, StringComparison.Ordinal)))
                    .Map(held => altered($"DROP COLUMN {ClickHouseTypes.Quoted(held.From)}")),
        };
    }

    private Seq<SchemaStep> Rebuilt(string table, Seq<(SystemColumn Declared, string From)> shared) {
        string rebuilt = ClickHouseTypes.Quoted($"{Name}_rebuild");
        Seq<(string To, string From)> carried = shared
            .Filter(static pair => pair.Declared.DefaultKind is not ("MATERIALIZED" or "ALIAS"))
            .Map(static pair => (ClickHouseTypes.Quoted(pair.Declared.Name), ClickHouseTypes.Quoted(pair.From)));
        return [
            new SchemaStep.Rebuild(Name, [
                $"CREATE OR REPLACE TABLE {rebuilt} ({Listed}) ENGINE = {Layout.Clauses}",
                $"INSERT INTO {rebuilt} ({string.Join(", ", carried.Map(static pair => pair.To))}) SELECT {string.Join(", ", carried.Map(static pair => pair.From))} FROM {table}",
                $"EXCHANGE TABLES {rebuilt} AND {table}",
                $"DROP TABLE {rebuilt}",
            ]),
        ];
    }

    private Seq<SchemaStep> Changed(string table, Func<string, SchemaStep> altered, SystemColumn declared, SystemColumn live) {
        string column = $"MODIFY COLUMN {ClickHouseTypes.Quoted(declared.Name)}";
        return Seq(
                (
                    Differs: !string.Equals(declared.Type, live.Type, StringComparison.Ordinal) && RetypedColumns.Exists(name => string.Equals(name, declared.Name, StringComparison.Ordinal)),
                    Step: new SchemaStep.Rebuild(Name, [$"ALTER TABLE {table} {column} {declared.Type}"])),
                (
                    Differs: (declared.DefaultKind, declared.DefaultExpression) != (live.DefaultKind, live.DefaultExpression),
                    Step: altered(declared.DefaultKind is "" ? $"{column} REMOVE {live.DefaultKind}" : $"{column} {declared.DefaultKind} {declared.DefaultExpression}")),
                (Differs: !string.Equals(declared.Codec, live.Codec, StringComparison.Ordinal), Step: altered(declared.Codec is "" ? $"{column} REMOVE CODEC" : $"{column} {declared.Codec}")))
            .Filter(static change => change.Differs)
            .Map(static change => change.Step);
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class TableReader(ClickHouseDatabase database) : EntityReader<(Seq<SchemaStep> Hazards, Option<DeclaredTable> Table)> {
    public override (Seq<SchemaStep> Hazards, Option<DeclaredTable> Table) Read<T>(Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements) {
        EntityDescriptor entity = database.Mapping.GetEntityDescriptor(typeof(T));
        Option<TableLayout> layout = database.Layouts.Find(typeof(T));
        Seq<(string Spec, Option<(string Member, string Clause)> Default)> stated = specs.Filter(static spec => spec is not SchemaSpec<T>.Traffic { Workload: Workload.AppendOnly }).Map(static spec => (spec.Name, spec switch {
            SchemaSpec<T>.Default { Column: var column, Expression: var expression } => Some((column.MemberName, $"DEFAULT {expression}")),
            SchemaSpec<T>.Computed { Column: var column, Expression: var expression } => Some((column.MemberName, $"ALIAS {expression}")),
            SchemaSpec<T>.Stored { Column: var column, Expression: var expression } => Some((column.MemberName, $"MATERIALIZED {expression}")),
            SchemaSpec<T>.Traffic or SchemaSpec<T>.Index or SchemaSpec<T>.Statistics or SchemaSpec<T>.Notices or SchemaSpec<T>.Partitioned or SchemaSpec<T>.TemporalUnique or SchemaSpec<T>.Bm25 or SchemaSpec<T>.Vector or SchemaSpec<T>.Check or SchemaSpec<T>.ForeignKey => None,
        }));
        Seq<(string Name, Fin<string> Definition)> columns = toSeq(entity.Columns).Map(column => (column.ColumnName, ClickHouseTypes.Named(database.Mapping, column).Map(type => string.Join(' ', Seq(
            Some(type),
            stated.Choose(static row => row.Default).Find(held => string.Equals(held.Member, column.MemberName, StringComparison.Ordinal)).Map(static held => held.Clause),
            layout.Bind(held => held.Codecs.Find(column.ColumnName)).Map(static codec => codec switch {
                ColumnCodec.DoubleDelta => "CODEC(DoubleDelta, ZSTD)",
                ColumnCodec.Gorilla => "CODEC(Gorilla)",
                ColumnCodec.Delta => "CODEC(Delta, ZSTD)",
                ColumnCodec.Zstd => "CODEC(ZSTD)",
                ColumnCodec.Lz4 => "CODEC(LZ4)",
            })).Somes()))));
        Seq<SchemaStep> hazards = ((layout.IsNone ? Seq(typeof(T).Name) : [])
                + stated.Filter(static row => row.Default.IsNone).Map(static row => row.Spec)
                + columns.Filter(static column => column.Definition.IsFail).Map(static column => column.Name))
            .Map(SchemaStep (reason) => new SchemaStep.Hazard(entity.TableName, reason));
        Func<ColumnRef<T>, Option<string>> named = column => Optional(entity[column.MemberName]).Map(static held => held.ColumnName);
        return (hazards, layout.Filter(_ => hazards.IsEmpty).Map(held => new DeclaredTable(
            entity.TableName,
            columns.Choose(static column => column.Definition.ToOption().Map(definition => (column.Name, definition))),
            held,
            retirements.Choose(static retirement => retirement is Retirement<T>.RenamedTable { From: var former } ? Some(former) : None).Head,
            retirements.Choose(retirement => retirement is Retirement<T>.RenamedColumn { From: var former, To: var column } ? named(column).Map(name => (former, name)) : None),
            retirements.Choose(static retirement => retirement is Retirement<T>.DroppedColumn { Column: var column } ? Some(column) : None),
            retirements.Choose(retirement => retirement is Retirement<T>.RetypedColumn { Column: var column } ? named(column) : None))));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ClickHouseTypes {
    internal static IDataProvider Provider { get; } = ClickHouseTools.GetDataProvider(ClickHouseProvider.ClickHouseDriver);

    private const string Instants = "DateTime64(7, 'UTC')";

    internal static MappingSchema Schema { get; } = Seq(
            Scalar(new DbDataType(typeof(DateTime), DataType.DateTime64, Instants)),
            Scalar(new DbDataType(typeof(DateTimeOffset), DataType.DateTime64, Instants)),
            Literal(static (DateTime at) => at),
            Literal(static (DateTimeOffset at) => at.UtcDateTime),
            Scalar(new DbDataType(typeof(decimal), DataType.Decimal256, dbType: null, length: null, precision: null, scale: 28)),
            Scalar(new DbDataType(typeof(float[]), DataType.Vector32, "Array(Float32)")),
            Stored(DataType.DateTime64, Instants, static at => at.ToDateTimeUtc(), static (DateTime read) => Instant.FromDateTimeUtc(DateTime.SpecifyKind(read, DateTimeKind.Utc))),
            Stored(DataType.Date32, "Date32", static date => date.ToDateOnly(), static (DateTime read) => LocalDate.FromDateTime(read)),
            Stored(DataType.Int128, "Int128", static span => span.ToBigIntegerNanoseconds(), static (BigInteger read) => NodaTime.Duration.FromNanoseconds(read)),
            Stored(DataType.Vector32, "Array(Float32)", static vector => vector.ToArray(), static (float[] read) => new ReadOnlyMemory<float>(read)))
        .Fold(new MappingSchema(), static (schema, register) => register(schema));

    internal static string Quoted(string name) => $"`{name.Replace(@"\", @"\\", StringComparison.Ordinal).Replace("`", @"\`", StringComparison.Ordinal)}`";

    internal static Fin<string> Named(MappingSchema mapping, ColumnDescriptor column)
        => Try.lift(() => Provider.CreateSqlBuilder(mapping, new DataOptions()).BuildDataType(new StringBuilder(), column.GetDbDataType(completeDataType: true)).ToString())
            .Run()
            .Map(type => column is { DbType: null, CanBeNull: true } && column.GetDbDataType(completeDataType: true).DataType is not (DataType.Json or DataType.Vector32)
                && column.MemberInfo switch {
                    PropertyInfo { PropertyType.IsValueType: false } property => new NullabilityInfoContext().Create(property).ReadState is not NullabilityState.NotNull,
                    FieldInfo { FieldType.IsValueType: false } field => new NullabilityInfoContext().Create(field).ReadState is not NullabilityState.NotNull,
                    _ => true,
                }
                ? $"Nullable({type})"
                : type);

    private static Func<MappingSchema, MappingSchema> Literal<TValue>(Func<TValue, DateTime> utc)
        => schema => schema.SetValueToSqlConverter(
            typeof(TValue),
            (sql, _, _, value) => sql.Append(CultureInfo.InvariantCulture, $"CAST('{utc((TValue)value):yyyy-MM-dd HH:mm:ss.fffffff}' AS {Instants})"));

    private static Func<MappingSchema, MappingSchema> Scalar(DbDataType type)
        => schema => fun(() => schema.AddScalarType(type.SystemType, new SqlDataType(type)))().Return(() => schema);

    private static Func<MappingSchema, MappingSchema> Stored<TValue, TBound, TRead>(DataType kind, string name, Func<TValue, TBound> bind, Func<TRead, TValue> read)
        => schema => Scalar(new DbDataType(typeof(TValue), kind, name))(schema).SetConverter(read).SetConverter<TValue, DataParameter>(value => new DataParameter(name: null, bind(value), kind));
}

internal static class ClickHouseSchema {
    private const string Statement = "CREATE TABLE t (`c` UInt8) ENGINE = ";

    internal static IO<Seq<SchemaStep>> Planned(ClickHouseDatabase database, DataConnection session)
        => from run in IO.lift(static () => Guid.CreateVersion7())
           let entities = database.Schema.ToSeq().Bind(schema => schema.Entities(new TableReader(database))).Strict()
           from declared in entities.Choose(static entity => entity.Table).MapM(table =>
               from created in IO.liftAsync(env => session.ExecuteAsync(table.Temporary($"{table.Name}_{run:N}"), env.Token))
               from structure in Canonical(session, table.Layout.Structure)
               from clauses in Canonical(session, table.Layout.Clauses)
               select (Table: table, Temporary: $"{table.Name}_{run:N}", Structure: structure, Clauses: clauses))
           from tables in IO.liftAsync(env => session.GetTable<SystemTable>().Where(static table => table.Database == Sql.Expr<string>("currentDatabase()")).ToArrayAsync(env.Token))
           from columns in IO.liftAsync(env => session
               .GetTable<SystemColumn>()
               .Where(static column => column.Database == "" || column.Database == Sql.Expr<string>("currentDatabase()"))
               .ToArrayAsync(env.Token))
           select entities.Bind(static entity => entity.Hazards)
               + declared.Bind(row => row.Table.Steps(toSeq(tables), toSeq(columns), toSeq(columns).Filter(column => string.Equals(column.Table, row.Temporary, StringComparison.Ordinal)), row.Structure, row.Clauses))
               + database.Schema
                   .ToSeq()
                   .Bind(static schema => schema.RetiredTables)
                   .Filter(name => tables.Any(table => string.Equals(table.Name, name, StringComparison.Ordinal)))
                   .Map(SchemaStep (name) => new SchemaStep.Alter(name, $"DROP TABLE {ClickHouseTypes.Quoted(name)}"));

    private static IO<string> Canonical(DataConnection session, string clauses)
        => IO.liftAsync(env => session.SelectAsync(() => Sql.Expr<string>($"formatQuerySingleLine({Statement + clauses})"), env.Token)).Map(static text => text[Statement.Length..]);
}
