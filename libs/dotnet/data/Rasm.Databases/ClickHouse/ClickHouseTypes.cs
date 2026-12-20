using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using LinqToDB;
using LinqToDB.DataProvider;
using LinqToDB.DataProvider.ClickHouse;
using LinqToDB.Internal.SqlProvider;
using LinqToDB.Mapping;
using LinqToDB.SqlQuery;
using NodaTime;
using Rasm.Storage.Records;

namespace Rasm.Databases.ClickHouse;

// --- [MAPPING] -------------------------------------------------------------------------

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
