using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using LinqToDB;
using LinqToDB.DataProvider;
using LinqToDB.DataProvider.ClickHouse;
using LinqToDB.Internal.SqlProvider;
using LinqToDB.Mapping;
using LinqToDB.SqlQuery;
using NodaTime;
using Rasm.Storage.Records;

namespace Rasm.Databases.ClickHouse;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class ClickHouseTypes {
    private const string Instants = "DateTime64(7, 'UTC')";
    private const string Segment = """(?<part>[A-Za-z0-9_$]+|`(?:[^`\\]|\\[`\\]|``)+`|"(?:[^"\\]|\\["\\]|"")+")""";

    private static readonly NumberFormatInfo s_numbers = new() { NaNSymbol = "nan", PositiveInfinitySymbol = "inf", NegativeInfinitySymbol = "-inf" };

    internal static IDataProvider Provider { get; } = ClickHouseTools.GetDataProvider(ClickHouseProvider.ClickHouseDriver);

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

    [GeneratedRegex(@"\A" + Segment + @"(?:\." + Segment + @")?\z", RegexOptions.CultureInvariant)]
    private static partial Regex Reference { get; }

    // --- [NAMES]

    internal static string Quoted(string name) => $"`{name.Replace(@"\", @"\\", StringComparison.Ordinal).Replace("`", @"\`", StringComparison.Ordinal)}`";
    internal static string Qualified(string database, string name) => $"{Quoted(database)}.{Quoted(name)}";

    internal static Fin<string> ValidateIdentifier(string? identifier)
        => !string.IsNullOrWhiteSpace(identifier) && identifier.All(static c => c is >= ' ' and not '\x7F')
            ? identifier
            : Fault.Of(StorageReason.Invalid, Optional(identifier));

    internal static Fin<string> ValidateFormat(string? format)
        => !string.IsNullOrEmpty(format) && char.IsAsciiLetter(format[0]) && format.All(static c => char.IsAsciiLetterOrDigit(c) || c is '_')
            ? format
            : Fault.Of(StorageReason.Invalid, Optional(format));

    internal static Fin<string> FormatReference(string? name, bool qualified)
        => string.IsNullOrWhiteSpace(name) ? Fault.Of(StorageReason.Invalid, Optional(name))
            : Reference.Match(name.Trim()).Groups["part"].Captures switch {
                [var single] => Identifier(single.Value).Map(Quoted),
                [var database, var table] when qualified => (Identifier(database.Value), Identifier(table.Value)).Apply(Qualified).As(),
                _ => Fault.Of(StorageReason.Invalid, name),
            };

    internal static Fin<string> TableName(EntityDescriptor entity)
        => string.IsNullOrEmpty(entity.DatabaseName)
            ? ValidateIdentifier(entity.TableName).Map(Quoted)
            : (ValidateIdentifier(entity.DatabaseName), ValidateIdentifier(entity.TableName)).Apply(Qualified).As();

    internal static Fin<string> Named(ISqlBuilder builder, ColumnDescriptor column) {
        DbDataType dataType = column.GetDbDataType(completeDataType: true);
        return Try.lift(() => builder.BuildDataType(new StringBuilder(), dataType).ToString())
            .Run()
            .Map(type => column is { DbType: null, CanBeNull: true } && dataType.DataType is not (DataType.Json or DataType.Vector32)
                ? $"Nullable({type})"
                : type);
    }

    private static Fin<string> Identifier(string part)
        => ValidateIdentifier(part[0] is '`' or '"'
            ? Regex.Unescape(part[1..^1].Replace(new string(part[0], 2), part[0].ToString(), StringComparison.Ordinal))
            : part);

    // --- [LITERALS]

    internal static string StringLiteral(string value)
        => $"'{value
            .Replace(@"\", @"\\", StringComparison.Ordinal)
            .Replace("'", @"\'", StringComparison.Ordinal)
            .Replace("\0", @"\0", StringComparison.Ordinal)
            .Replace("\r", @"\r", StringComparison.Ordinal)
            .Replace("\n", @"\n", StringComparison.Ordinal)}'";

    private static void Timestamp(StringBuilder sql, DateTime utc) => sql.Append(CultureInfo.InvariantCulture, $"CAST('{utc:yyyy-MM-dd HH:mm:ss.fffffff}' AS {Instants})");

    private static void Vector(StringBuilder sql, ReadOnlyMemory<float> vector)
        => sql.Append("CAST([")
            .AppendJoin(", ", MemoryMarshal.ToEnumerable(vector).Select(static value => value.ToString("R", s_numbers)))
            .Append("] AS Array(Float32))");

    // --- [FILTERS]

    internal static Fin<string> FilterSql<T>(MappingSchema mapping, Filter<T> filter) where T : class
        => filter.Bind(
            mapping,
            static bodies => bodies.Traverse(identity).As().Map(static held => held.IsEmpty ? "1 = 1" : $"({string.Join(" AND ", held)})"),
            static bodies => bodies.Traverse(identity).As().Map(static held => held.IsEmpty ? "1 = 0" : $"({string.Join(" OR ", held)})"),
            static body => body.Map(static rendered => $"(NOT ifNull({rendered}, false))"),
            static (reference, column, op, value) =>
                from name in ValidateIdentifier(column.ColumnName).Map(Quoted)
                from literal in reference.Validated(value).Bind(held => FilterLiteral(column, held))
                select op switch {
                    CompareOp.Eq => $"({name} = {literal})",
                    CompareOp.Lt => $"({name} < {literal})",
                    CompareOp.Le => $"({name} <= {literal})",
                    CompareOp.Gt => $"({name} > {literal})",
                    CompareOp.Ge => $"({name} >= {literal})",
                    CompareOp.Contains => $"(positionUTF8({name}, {literal}) > 0)",
                    CompareOp.StartsWith => $"(startsWithUTF8({name}, {literal}))",
                    CompareOp.EndsWith => $"(endsWithUTF8({name}, {literal}))",
                },
            static (reference, column, members) => members.IsEmpty ? "1 = 0" :
                from name in ValidateIdentifier(column.ColumnName).Map(Quoted)
                from terms in members.Traverse(value => reference.Validated(value).Bind(held => FilterLiteral(column, held))).As()
                select $"({name} IN ({string.Join(", ", terms)}))",
            static (_, column) => ValidateIdentifier(column.ColumnName).Map(name => $"({Quoted(name)} IS NULL)"));

    private static Fin<string> FilterLiteral(ColumnDescriptor column, FilterValue value)
        => value switch {
            bool flag => flag ? "true" : "false",
            long number => number.ToString(CultureInfo.InvariantCulture),
            double real => double.IsFinite(real)
                ? real.ToString("R", CultureInfo.InvariantCulture)
                : Fault.Of(StorageReason.Invalid, (Column: column.MemberName, Value: real)),
            decimal exact => exact.ToString(CultureInfo.InvariantCulture),
            string text => StringLiteral(text),
            Guid id => $"toUUID('{id:D}')",
            Instant at => string.Create(CultureInfo.InvariantCulture, $"CAST('{at.ToDateTimeUtc():yyyy-MM-dd HH:mm:ss.fffffff}' AS {Instants})"),
            LocalDate date => string.Create(CultureInfo.InvariantCulture, $"toDate32('{date.ToDateOnly():yyyy-MM-dd}')"),
            FilterValue.Binary { Value: var bytes } => $"unhex('{Convert.ToHexStringLower(bytes.IsDefault ? [] : bytes.AsSpan())}')",
            FilterValue.Choice { Name: var name, Ordinal: var ordinal } => column.GetDbDataType(completeDataType: true).DataType is DataType.VarChar or DataType.NVarChar or DataType.Text
                ? StringLiteral(name)
                : ordinal.ToString(CultureInfo.InvariantCulture),
            NodaTime.Duration span => string.Create(CultureInfo.InvariantCulture, $"toInt128('{span.ToBigIntegerNanoseconds()}')"),
        };

    // --- [MAPPINGS]

    private static Func<MappingSchema, MappingSchema> Literal<TValue, TBound>(Func<TValue, TBound> bind, Action<StringBuilder, TBound> write)
        => schema => schema.SetValueToSqlConverter(typeof(TValue), (sql, _, _, value) => write(sql, bind((TValue)value)));

    private static Func<MappingSchema, MappingSchema> Scalar(DbDataType type) => schema => fun(() => schema.AddScalarType(type.SystemType, new SqlDataType(type)))().Return(() => schema);

    private static Func<MappingSchema, MappingSchema> Stored<TValue, TBound, TRead>(
        DataType kind, string name, Func<TValue, TBound> bind, Func<TRead, TValue> read, Action<StringBuilder, TValue> write)
        => schema => schema
            .Stored(new SqlDataType(new DbDataType(typeof(TValue), kind, name)), bind, read)
            .SetValueToSqlConverter(typeof(TValue), (sql, _, _, value) => write(sql, (TValue)value));
}
