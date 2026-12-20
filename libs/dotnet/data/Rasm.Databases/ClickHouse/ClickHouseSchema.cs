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
using Rasm.Storage.Records;
using Rasm.Traversals;

namespace Rasm.Databases.ClickHouse;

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
    internal ColumnShape Shape
        => new(
            Name,
            Type,
            DefaultKind.Length > 0 ? Some((DefaultKind, DefaultExpression)) : None,
            Codec.Length > 0 ? Some(Codec) : None);
}

file sealed record ColumnShape(string Name, string Type, Option<(string Kind, string Expression)> Default, Option<string> Codec) {
    internal string Definition => string.Join(' ', Seq(
        Some(Type),
        Default.Map(static clause => $"{clause.Kind} {clause.Expression}"),
        Codec).Somes());

    internal Seq<SchemaStep> Changes(string catalog, string table, ColumnShape live) {
        string modify = $"ALTER TABLE {ClickHouseTypes.Qualified(catalog, table)} MODIFY COLUMN {ClickHouseTypes.Quoted(Name)}";
        return Seq<(bool Differs, SchemaStep Step)>(
                (
                    Differs: !string.Equals(Type, live.Type, StringComparison.Ordinal),
                    Step: new SchemaStep.Rebuild(table, [$"{modify} {Type}"])),
                (
                    Differs: Default != live.Default,
                    Step: new SchemaStep.Alter(table, Default.Match(
                        Some: clause => $"{modify} {clause.Kind} {clause.Expression}",
                        None: () => live.Default.Match(Some: clause => $"{modify} REMOVE {clause.Kind}", None: () => modify)))),
                (
                    Differs: Codec != live.Codec,
                    Step: new SchemaStep.Alter(table, Codec.Match(Some: codec => $"{modify} {codec}", None: () => $"{modify} REMOVE CODEC"))))
            .Filter(static change => change.Differs)
            .Map(static change => change.Step);
    }
}

file sealed class DeclaredTable(string catalog, string name, Seq<ColumnShape> columns, TableLayout layout, Option<string> renamedFrom,
    Seq<(string From, string To)> renamedColumns, HashSet<string> dropped, HashSet<string> retyped, HashSet<string> generated) {

    // --- [STATEMENTS]

    private readonly string _listed = string.Join(", ", columns.Map(static column => $"{ClickHouseTypes.Quoted(column.Name)} {column.Definition}"));

    internal Seq<(string Database, string Name)> Names => name.Cons(renamedFrom.ToSeq()).Map(table => (catalog, table));

    internal Option<SystemTable> LiveTarget(HashMap<(string Database, string Name), SystemTable> tables, out Option<SchemaStep> conflict) {
        Option<SystemTable> named = tables.Find((catalog, name));
        Option<SystemTable> former = renamedFrom.Filter(previous => !string.Equals(previous, name, StringComparison.Ordinal))
            .Bind(previous => tables.Find((catalog, previous)));
        conflict = named.Bind(_ => former.Map<SchemaStep>(previous => new SchemaStep.Hazard(name, $"both {previous.Name} and {name} exist")));
        return conflict.IsSome ? None : named || former;
    }

    internal bool NeedsNormalization(Seq<ColumnShape> liveColumns) {
        HashSet<string> existing = toHashSet(liveColumns.Map(static column => column.Name));
        Seq<(string From, string To)> renames = renamedColumns.Filter(pair => existing.Contains(pair.From) && !existing.Contains(pair.To)).Strict();
        ILookup<string, string> targets = renames.ToLookup(static pair => pair.From, static pair => pair.To, StringComparer.Ordinal);
        ILookup<string, ColumnShape> present = liveColumns.ToLookup(column => targets[column.Name].FirstOrDefault() ?? column.Name, StringComparer.Ordinal);
        return columns.Exists(declared => toSeq(present[declared.Name]).Exists(live => declared != live));
    }

    internal IO<(string Structure, string Clauses)> CanonicalClauses(DataConnection connection) {
        IO<string> Canonical(string clauses) {
            const string Marker = " ENGINE = ";
            return IO.liftAsync(env => connection.ExecuteAsync<string>(
                    "SELECT formatQuerySingleLine(@q)",
                    DataParameter.VarChar("q", $"CREATE TABLE t (c UInt8){Marker}{clauses}"),
                    env.Token))
                .Bind(static text => text.IndexOf(Marker, StringComparison.Ordinal) is var at and >= 0
                    ? IO.pure(text[(at + Marker.Length)..])
                    : IO.fail<string>(Fault.Of(StorageReason.Corrupt, (Engine: typeof(ClickHouseSchema), Formatted: text))));
        }

        return from structure in Canonical(layout.Structure)
               from clauses in layout.Ttl.Traverse(_ => Canonical(layout.Clauses)).As()
               select (Structure: structure, Clauses: clauses.IfNone(structure));
    }

    internal IO<string> CreateTemporary(DataConnection session)
        => from id in IO.lift(static () => Guid.CreateVersion7())
           let temporary = $"_{id:N}"
           let create = $"CREATE TEMPORARY TABLE {ClickHouseTypes.Quoted(temporary)} ({_listed})"
           from created in IO.liftAsync(env => session.ExecuteAsync(create, env.Token))
           select temporary;

    // --- [STEPS]

    internal Seq<SchemaStep> Steps(Option<SystemTable> liveTarget, Option<SchemaStep> conflict, Seq<ColumnShape> current, Option<Seq<ColumnShape>> normalized,
        Option<(string Structure, string Clauses)> target, string rebuildToken)
        => conflict.Match(
            Some: static hazard => Seq(hazard),
            None: () => (from live in liveTarget
                         from clauses in target
                         select Altered(live, current, normalized.IfNone(columns), clauses, rebuildToken))
                .IfNone(() => [new SchemaStep.Create(name, $"CREATE TABLE {ClickHouseTypes.Qualified(catalog, name)} ({_listed}) ENGINE = {layout.Clauses}")]));

    private Seq<SchemaStep> Altered(SystemTable live, Seq<ColumnShape> current, Seq<ColumnShape> wanted, (string Structure, string Clauses) target, string rebuildToken) {
        string table = ClickHouseTypes.Qualified(catalog, name);
        SchemaStep Alter(string change) => new SchemaStep.Alter(name, $"ALTER TABLE {table} {change}");

        HashSet<string> existing = toHashSet(current.Map(static column => column.Name));
        Seq<(string From, string To)> renames = renamedColumns.Filter(pair => existing.Contains(pair.From) && !existing.Contains(pair.To)).Strict();
        ILookup<string, string> targets = renames.ToLookup(static pair => pair.From, static pair => pair.To, StringComparer.Ordinal);
        ILookup<string, ColumnShape> present = current.ToLookup(column => targets[column.Name].FirstOrDefault() ?? column.Name, StringComparer.Ordinal);
        HashSet<string> declared = toHashSet(wanted.Map(static column => column.Name));
        Seq<(ColumnShape Declared, ColumnShape Live)> shared = wanted
            .Bind(column => toSeq(present[column.Name]).Map(held => (Declared: column, Live: held)))
            .Strict();
        (Seq<ColumnShape> removed, Seq<ColumnShape> unknown) = current
            .Filter(column => !declared.Contains(column.Name) && !targets.Contains(column.Name))
            .Partition(column => dropped.Contains(column.Name));

        Seq<SchemaStep> hazards = (unknown.Map(static column => column.Name)
                + columns.Filter(column => !declared.Contains(column.Name)).Map(static column => column.Name)
                + toSeq(targets.Where(static matches => matches.Skip(1).Any()).Select(static matches => matches.Key))
                + toSeq(present.Where(static matches => matches.Skip(1).Any()).Select(static matches => matches.Key))
                + shared.Filter(pair => !string.Equals(pair.Declared.Type, pair.Live.Type, StringComparison.Ordinal) && !retyped.Contains(pair.Declared.Name))
                    .Map(static pair => pair.Declared.Name))
            .Distinct()
            .Map<SchemaStep>(reason => new SchemaStep.Hazard(name, reason));
        Seq<SchemaStep> rename = string.Equals(live.Name, name, StringComparison.Ordinal)
            ? []
            : [new SchemaStep.Alter(name, $"RENAME TABLE {ClickHouseTypes.Qualified(catalog, live.Name)} TO {table}")];
        Seq<SchemaStep> changes = (live.Declares(target.Clauses, "SETTINGS"), live.Declares(target.Structure, "TTL", "SETTINGS")) switch {
            (false, false) => Seq(Rebuilt(table, rebuildToken, shared)),
            (var same, _) => renames.Map(pair => Alter($"RENAME COLUMN {ClickHouseTypes.Quoted(pair.From)} TO {ClickHouseTypes.Quoted(pair.To)}"))
                + columns.Filter(column => !present.Contains(column.Name)).Map(column => Alter($"ADD COLUMN {ClickHouseTypes.Quoted(column.Name)} {column.Definition}"))
                + shared.Filter(pair => retyped.Contains(pair.Declared.Name) || string.Equals(pair.Declared.Type, pair.Live.Type, StringComparison.Ordinal))
                    .Bind(pair => pair.Declared.Changes(catalog, name, pair.Live))
                + (same ? [] : Seq(Alter(layout.Ttl.Match(Some: static ttl => $"MODIFY TTL {ttl}", None: static () => "REMOVE TTL"))))
                + removed.Map(column => Alter($"DROP COLUMN {ClickHouseTypes.Quoted(column.Name)}")),
        };
        return hazards + rename + changes;
    }

    private SchemaStep Rebuilt(string table, string rebuildToken, Seq<(ColumnShape Declared, ColumnShape Live)> shared) {
        string rebuilt = ClickHouseTypes.Qualified(catalog, $"_{rebuildToken}_rebuild");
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
                $"DROP TABLE IF EXISTS {rebuilt}",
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
        Seq<(SchemaSpec<T> Spec, Option<(ColumnRef<T> Column, string Kind, string Expression)> Clause)> stated = specs
            .Filter(static spec => spec is not SchemaSpec<T>.Traffic { Workload: Workload.AppendOnly })
            .Map(static spec => (Spec: spec, Clause: spec switch {
                SchemaSpec<T>.Default { Column: var column, Expression: var expression } => Some((Column: column, Kind: "DEFAULT", Expression: expression)),
                SchemaSpec<T>.Computed { Column: var column, Expression: var expression } => Some((Column: column, Kind: "ALIAS", Expression: expression)),
                SchemaSpec<T>.Stored { Column: var column, Expression: var expression } => Some((Column: column, Kind: "MATERIALIZED", Expression: expression)),
                SchemaSpec<T>.Traffic or SchemaSpec<T>.Index or SchemaSpec<T>.Statistics or SchemaSpec<T>.Notices or SchemaSpec<T>.Partitioned
                    or SchemaSpec<T>.TemporalUnique or SchemaSpec<T>.Bm25 or SchemaSpec<T>.Vector or SchemaSpec<T>.Check or SchemaSpec<T>.ForeignKey => None,
            })).Strict();
        ILookup<string, (string Kind, string Expression)> clauses = stated
            .Choose(static row => row.Clause)
            .ToLookup(static item => item.Column.MemberName, static item => (item.Kind, item.Expression), StringComparer.Ordinal);
        HashMap<string, string> codecs = layout.Map(static held => held.Codecs).IfNone(HashMap<string, string>());
        Seq<(string Name, Fin<ColumnShape> Column)> columns = toSeq(entity.Columns).Map(column => {
            Option<(string Kind, string Expression)> clause = toSeq(clauses[column.MemberName]).Head;
            return (
                Name: column.ColumnName,
                Column: from validName in ClickHouseTypes.ValidateIdentifier(column.ColumnName)
                        from type in ClickHouseTypes.Named(types, column)
                        select new ColumnShape(validName, type, clause, codecs.Find(validName)));
        }).Strict();
        string targetCatalog = entity.DatabaseName ?? catalog;
        Seq<string> identifierIssues = Seq(
                ClickHouseTypes.ValidateIdentifier(targetCatalog).IsFail ? Some(targetCatalog) : None,
                ClickHouseTypes.ValidateIdentifier(entity.TableName).IsFail ? Some(entity.TableName) : None)
            .Somes();
        Seq<SchemaStep> hazards = (identifierIssues
                + stated.Filter(static row => row.Clause.IsNone).Map(static row => row.Spec.Name)
                + toSeq(clauses.Where(held => entity[held.Key] is null || held.Skip(1).Any()).Select(static held => held.Key))
                + columns.Filter(static column => column.Column.IsFail).Map(static column => column.Name))
            .Distinct()
            .Map<SchemaStep>(reason => new SchemaStep.Hazard(entity.TableName, reason));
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
                    targetCatalog,
                    entity.TableName,
                    columns.Choose(static column => column.Column.ToOption()).Strict(),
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

    internal static string StringLiteral(string value)
        => $"'{value
            .Replace(@"\", @"\\", StringComparison.Ordinal)
            .Replace("'", @"\'", StringComparison.Ordinal)
            .Replace("\0", @"\0", StringComparison.Ordinal)
            .Replace("\r", @"\r", StringComparison.Ordinal)
            .Replace("\n", @"\n", StringComparison.Ordinal)}'";

    internal static Fin<string> ValidateIdentifier(string? identifier)
        => !string.IsNullOrWhiteSpace(identifier) && identifier.All(static c => c is >= ' ' and not '\x7F')
            ? identifier
            : Fault.Of(StorageReason.Invalid, Optional(identifier));

    internal static Fin<string> ValidateFormat(string? format)
        => !string.IsNullOrEmpty(format) && char.IsAsciiLetter(format[0]) && format.All(static c => char.IsAsciiLetterOrDigit(c) || c is '_')
            ? format
            : Fault.Of(StorageReason.Invalid, Optional(format));

    internal static Fin<string> FormatColumnReference(string? column) {
        if (string.IsNullOrWhiteSpace(column))
            return Fault.Of(StorageReason.Invalid, Optional(column));
        string trimmed = column.Trim();
        int index = 0;
        return ReadSegment(trimmed, ref index, out string parsed) && index == trimmed.Length
            ? ValidateIdentifier(parsed).Map(Quoted)
            : Fault.Of(StorageReason.Invalid, column);
    }

    internal static Fin<string> FormatTableReference(string? table) {
        if (string.IsNullOrWhiteSpace(table))
            return Fault.Of(StorageReason.Invalid, Optional(table));
        string trimmed = table.Trim();
        int index = 0;
        if (!ReadSegment(trimmed, ref index, out string first))
            return Fault.Of(StorageReason.Invalid, table);
        if (index == trimmed.Length)
            return ValidateIdentifier(first).Map(Quoted);
        if (trimmed[index] is not '.')
            return Fault.Of(StorageReason.Invalid, table);
        index++;
        return ReadSegment(trimmed, ref index, out string second) && index == trimmed.Length
            ? (ValidateIdentifier(first), ValidateIdentifier(second)).Apply(Qualified).As()
            : Fault.Of(StorageReason.Invalid, table);
    }

    internal static Fin<string> TableName(EntityDescriptor entity)
        => string.IsNullOrEmpty(entity.DatabaseName)
            ? ValidateIdentifier(entity.TableName).Map(Quoted)
            : (ValidateIdentifier(entity.DatabaseName), ValidateIdentifier(entity.TableName)).Apply(Qualified).As();

    private static bool ReadSegment(string input, ref int index, out string segment) {
        segment = "";
        if (index >= input.Length)
            return false;

        char opener = input[index];
        if (opener is '`' or '"') {
            index++;
            StringBuilder buffer = new();
            while (index < input.Length) {
                char current = input[index++];
                if (current is '\\') {
                    if (index >= input.Length)
                        return false;
                    char escaped = input[index++];
                    if (escaped != opener && escaped is not '\\')
                        return false;
                    _ = buffer.Append(escaped);
                } else if (current == opener) {
                    if (index < input.Length && input[index] == opener) {
                        index++;
                        _ = buffer.Append(opener);
                    } else {
                        segment = buffer.ToString();
                        return segment.Length > 0;
                    }
                } else {
                    _ = buffer.Append(current);
                }
            }

            return false;
        }

        int start = index;
        while (index < input.Length && input[index] is not '.') {
            char current = input[index];
            if (!(char.IsAsciiLetterOrDigit(current) || current is '_' or '$'))
                return false;
            index++;
        }

        if (index == start)
            return false;
        segment = input[start..index];
        return true;
    }

    internal static Fin<string> Named(ISqlBuilder builder, ColumnDescriptor column) {
        DbDataType dataType = column.GetDbDataType(completeDataType: true);
        return Try.lift(() => builder.BuildDataType(new StringBuilder(), dataType).ToString())
            .Run()
            .Map(type => column is { DbType: null, CanBeNull: true } && dataType.DataType is not (DataType.Json or DataType.Vector32)
                ? $"Nullable({type})"
                : type);
    }

    internal static Fin<string> FilterSql<T>(EntityDescriptor entity, MappingSchema mapping, Filter<T> filter) where T : class
        => filter.Predicate(mapping).Bind(_ => filter.Fold(
            static bodies => bodies.Traverse(identity).As().Map(static held => held.IsEmpty ? "1 = 1" : $"({string.Join(" AND ", held)})"),
            static bodies => bodies.Traverse(identity).As().Map(static held => held.IsEmpty ? "1 = 0" : $"({string.Join(" OR ", held)})"),
            static body => body.Map(static rendered => $"(NOT ({rendered}))"),
            comparison => from descriptor in entity.Described(comparison.Column.MemberName)
                          from validName in ValidateIdentifier(descriptor.ColumnName)
                          from value in FilterLiteral(descriptor, comparison.Value)
                          let column = Quoted(validName)
                          select comparison.Op switch {
                              CompareOp.Eq => $"({column} = {value})",
                              CompareOp.Lt => $"({column} < {value})",
                              CompareOp.Le => $"({column} <= {value})",
                              CompareOp.Gt => $"({column} > {value})",
                              CompareOp.Ge => $"({column} >= {value})",
                              CompareOp.Contains => $"(positionUTF8({column}, {value}) > 0)",
                              CompareOp.StartsWith => $"(startsWithUTF8({column}, {value}))",
                              CompareOp.EndsWith => $"(endsWithUTF8({column}, {value}))",
                          },
            members => members.Values.IsEmpty
                ? "1 = 0"
                : from descriptor in entity.Described(members.Column.MemberName)
                  from validName in ValidateIdentifier(descriptor.ColumnName)
                  from values in members.Values.Traverse(value => FilterLiteral(descriptor, value)).As()
                  select $"({Quoted(validName)} IN ({string.Join(", ", values)}))",
            absent => from descriptor in entity.Described(absent.Column.MemberName)
                      from validName in ValidateIdentifier(descriptor.ColumnName)
                      select $"({Quoted(validName)} IS NULL)"));

    private static Fin<string> FilterLiteral(ColumnDescriptor column, FilterValue value)
        => value switch {
            FilterValue.Flag { Value: var flag } => flag ? "true" : "false",
            FilterValue.Integer { Value: var number } => number.ToString(CultureInfo.InvariantCulture),
            FilterValue.Real { Value: var real } => double.IsFinite(real)
                ? real.ToString("R", CultureInfo.InvariantCulture)
                : Fault.Of(StorageReason.Invalid, (Column: column.MemberName, Value: real)),
            FilterValue.Exact { Value: var exact } => exact.ToString(CultureInfo.InvariantCulture),
            FilterValue.Text { Value: var text } => StringLiteral(text),
            FilterValue.Uuid { Value: var id } => $"toUUID('{id:D}')",
            FilterValue.Timestamp { Value: var at } => string.Create(CultureInfo.InvariantCulture, $"CAST('{at.ToDateTimeUtc():yyyy-MM-dd HH:mm:ss.fffffff}' AS {Instants})"),
            FilterValue.CalendarDate { Value: var date } => string.Create(CultureInfo.InvariantCulture, $"toDate32('{date.ToDateOnly():yyyy-MM-dd}')"),
            FilterValue.Binary { Value: var bytes } => $"unhex('{Convert.ToHexStringLower(bytes.IsDefault ? [] : bytes.AsSpan())}')",
            FilterValue.Choice { Name: var name, Ordinal: var ordinal } => column.GetDbDataType(completeDataType: true).DataType is DataType.VarChar or DataType.NVarChar or DataType.Text
                ? StringLiteral(name)
                : ordinal.ToString(CultureInfo.InvariantCulture),
            FilterValue.Span { Value: var span } => string.Create(CultureInfo.InvariantCulture, $"toInt128('{span.ToBigIntegerNanoseconds()}')"),
        };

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

    internal static IO<Seq<SchemaStep>> Reconcile(ClickHouseDatabase database, SchemaMode mode) {
        static IO<Unit> Execute(DataConnection connection, string statement) => IO.liftAsync(env => connection.ExecuteAsync(statement, env.Token)).Map(static _ => unit);

        static IO<Unit> Apply(DataConnection connection, SchemaStep step)
            => step switch {
                SchemaStep.Create create => Execute(connection, create.Sql),
                SchemaStep.Alter alter => Execute(connection, alter.Sql),
                SchemaStep.Rebuild { Sql: [var create, .., var drop] } rebuild =>
                    Execute(connection, create).Using(_ => rebuild.Sql.Tail.Init.IterM(sql => Execute(connection, sql)), _ => Execute(connection, drop)),
                SchemaStep.Rebuild rebuild => rebuild.Sql.IterM(sql => Execute(connection, sql)),
                SchemaStep.Hazard => IO.fail<Unit>(Fault.Of(StorageReason.SchemaBlocked, step)),
            };

        return database.Rows.Using(connection =>
            from current in IO.liftAsync(env => connection.ExecuteAsync<string>("SELECT currentDatabase()", env.Token))
            from steps in Planned(database, connection, current)
            from gated in IO.lift(StoreSchema.Gate(mode, steps))
            from applied in when(mode is not SchemaMode.PlanOnly, gated.IterM(step => Apply(connection, step))).As()
            select gated);
    }

    private static IO<Seq<SchemaStep>> Planned(ClickHouseDatabase database, DataConnection connection, string current) {
        ISqlBuilder types = connection.DataProvider.CreateSqlBuilder(connection.MappingSchema, connection.Options);
        Seq<Either<Seq<SchemaStep>, DeclaredTable>> entities = database.Schema.Entities(new TableReader(database, current, types)).Strict();
        Seq<DeclaredTable> declared = entities.Choose(static entity => entity.ToOption()).Strict();
        Seq<string> retired = database.Schema.RetiredTables;
        Seq<(string Database, string Name)> targets = (declared.Bind(static table => table.Names) + retired.Map(name => (Database: current, Name: name))).Strict();
        string[] databases = [.. targets.Map(static table => table.Database).Distinct(StringComparer.Ordinal)];
        string[] names = [.. targets.Map(static table => table.Name).Distinct(StringComparer.Ordinal)];
        Seq<SchemaStep> hazards = entities.Bind(static entity => entity.Swap().ToOption().IfNone(Seq<SchemaStep>()));
        return targets.IsEmpty ? IO.pure(hazards) : Compared();

        IO<Seq<SchemaStep>> Compared()
            => from tables in IO.liftAsync(env => connection.GetTable<SystemTable>()
                   .Where(table => Enumerable.Contains(databases, table.Database) && Enumerable.Contains(names, table.Name))
                   .ToArrayAsync(env.Token))
               from liveColumns in IO.liftAsync(env => connection.GetTable<SystemColumn>()
                   .Where(column => Enumerable.Contains(databases, column.Database) && Enumerable.Contains(names, column.Table))
                   .ToArrayAsync(env.Token))
               let liveByKey = toHashMap(tables.Select(static table => (Key: (table.Database, table.Name), Value: table)))
               let columnsByTable = liveColumns.ToLookup(static column => (column.Database, column.Table), static column => column.Shape)
               let classified = declared.Map(table => {
                   Option<SystemTable> live = table.LiveTarget(liveByKey, out Option<SchemaStep> conflict);
                   Seq<ColumnShape> existing = live.Match(Some: held => toSeq(columnsByTable[(held.Database, held.Name)]), None: static () => Seq<ColumnShape>());
                   bool normalize = live.IsSome && table.NeedsNormalization(existing);
                   return (Table: table, Live: live, Conflict: conflict, Existing: existing, Normalize: normalize);
               }).Strict()
               from canonical in classified
                   .Filter(static item => item.Live.IsSome)
                   .MapM(item => item.Table.CanonicalClauses(connection).Map(target => (item.Table, Target: target)))
               let canonicalByTable = toHashMap(canonical)
               let unresolved = classified.Filter(static item => item.Normalize).Map(static item => item.Table).Strict()
               from normalized in !unresolved.IsEmpty && database.Writable
                   ? Normalized(database.Reconciliation, unresolved)
                   : IO.pure(HashMap<DeclaredTable, Seq<ColumnShape>>())
               from tableSteps in classified.MapM(item => IO.lift(static () => Guid.CreateVersion7().ToString("N")).Map(token =>
                   item.Table.Steps(item.Live, item.Conflict, item.Existing, normalized.Find(item.Table), canonicalByTable.Find(item.Table), token)))
               select hazards + tableSteps.Flatten()
                   + retired.Filter(name => liveByKey.ContainsKey((current, name)))
                       .Map(SchemaStep (name) => new SchemaStep.Alter(name, $"DROP TABLE {ClickHouseTypes.Qualified(current, name)}"));

        static IO<HashMap<DeclaredTable, Seq<ColumnShape>>> Normalized(IO<DataConnection> reconciliation, Seq<DeclaredTable> tables)
            => reconciliation.Using(session => {
                Atom<Seq<string>> created = Atom(Seq<string>());
                return (from pairs in tables.MapM(table => table.CreateTemporary(session).Bind(temp => created.SwapIO(held => held.Add(temp)).Map(_ => (Table: table, Temp: temp))))
                        let tempNames = pairs.Map(static pair => pair.Temp).ToArray()
                        from columns in IO.liftAsync(env => session.GetTable<SystemColumn>()
                            .Where(column => column.Database == "" && Enumerable.Contains(tempNames, column.Table))
                            .ToArrayAsync(env.Token))
                        let byTemp = columns.ToLookup(static column => column.Table, static column => column.Shape, StringComparer.Ordinal)
                        select toHashMap(pairs.Map(pair => (pair.Table, toSeq(byTemp[pair.Temp])))))
                    .Ensuring(created.ValueIO.Bind(temps => temps.IterM(temp =>
                        IO.liftAsync(env => session.ExecuteAsync($"DROP TEMPORARY TABLE IF EXISTS {ClickHouseTypes.Quoted(temp)}", env.Token)).Map(static _ => unit))));
            });
    }
}
