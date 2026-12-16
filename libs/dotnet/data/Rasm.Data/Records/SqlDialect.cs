using System.Globalization;
using LinqToDB;
using LinqToDB.DataProvider;
using LinqToDB.DataProvider.PostgreSQL;
using LinqToDB.Internal.DataProvider.PostgreSQL;
using LinqToDB.Internal.DataProvider.SQLite;
using LinqToDB.Mapping;
using NodaTime.Text;

namespace Rasm.Data.Records;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SqlDialect(IDataProvider Provider, Func<Error, Error> MapFault) {
    public string TablePrefix { get; init; } = "";

    public Option<string> DatabaseSchema { get; init; }

    public bool EmitNotices { get; init; }

    public string RowIdColumn => Provider is PostgreSQLDataProvider ? "ctid" : "rowid";

    internal IQueryable<T> Unlocked<T>(IQueryable<T> rows) where T : class
        => Provider is PostgreSQLDataProvider ? rows.AsPostgreSQL().ForUpdateSkipLockedHint() : rows;

    internal string Existing(string column) => Provider is PostgreSQLDataProvider ? "DO SELECT" : $"DO UPDATE SET {column} = EXCLUDED.{column}";

    public Fin<string> ToSql<T>(EntityDescriptor entity, Filter<T> filter) where T : class
        => Provider is PostgreSQLDataProvider or SQLiteDataProvider
            ? Predicate(entity, filter)
            : Fault.Of(DataReason.Unsupported, (Provider: Provider.GetType(), Row: typeof(T)));

    private Fin<string> Predicate<T>(EntityDescriptor entity, Filter<T> filter) where T : class
        => filter switch {
            Filter<T>.All { Terms: { IsEmpty: true } } => Boolean(true),
            Filter<T>.All { Terms: var terms } => terms.Traverse(term => Predicate(entity, term)).As().Map(static parts => $"({string.Join(" AND ", parts)})"),
            Filter<T>.Any { Terms: { IsEmpty: true } } => Boolean(false),
            Filter<T>.Any { Terms: var terms } => terms.Traverse(term => Predicate(entity, term)).As().Map(static parts => $"({string.Join(" OR ", parts)})"),
            Filter<T>.Not { Term: var term } => Predicate(entity, term).Map(static inner => $"NOT ({inner})"),
            Filter<T>.IsNull { Column: var column } => entity.Described(column.MemberName).Map(static held => $"{Quoted(held.ColumnName)} IS NULL"),
            Filter<T>.In { Column: var column, Values: var values } => entity.Described(column.MemberName).Bind(held => Membership(held, values)),
            Filter<T>.Compare comparison => entity.Described(comparison.Column.MemberName).Bind(held => Compared(held, comparison)),
        };

    private Fin<string> Membership(ColumnDescriptor column, Seq<FilterValue> values)
        => values.IsEmpty
            ? Boolean(false)
            : values.Traverse(value => Literal(column, value)).As().Map(literals => $"{Quoted(column.ColumnName)} IN ({string.Join(", ", literals)})");

    private Fin<string> Compared<T>(ColumnDescriptor column, Filter<T>.Compare comparison) where T : class {
        string name = Quoted(column.ColumnName);
        FilterValue value = comparison.Value;
        return (comparison.Op, value) switch {
            (CompareOp.Contains or CompareOp.StartsWith or CompareOp.EndsWith, not FilterValue.Text)
                or (CompareOp.Lt or CompareOp.Le or CompareOp.Gt or CompareOp.Ge, FilterValue.Flag or FilterValue.Uuid or FilterValue.Binary or FilterValue.Choice)
                => Fault.Of(DataReason.Invalid, (Column: column.MemberName, comparison.Op, Value: value)),
            (CompareOp.Lt or CompareOp.Le or CompareOp.Gt or CompareOp.Ge, _) when Provider is SQLiteDataProvider && comparison.Column.Exact(value)
                => Fault.Of(DataReason.Unsupported, (Column: column.MemberName, comparison.Op, Value: value)),
            (CompareOp.Eq or CompareOp.Lt or CompareOp.Le or CompareOp.Gt or CompareOp.Ge or CompareOp.Contains or CompareOp.StartsWith or CompareOp.EndsWith, _)
                => Literal(column, value).Map(literal => comparison.Op switch {
                    CompareOp.Eq => $"{name} = {literal}",
                    CompareOp.Lt => $"{name} < {literal}",
                    CompareOp.Le => $"{name} <= {literal}",
                    CompareOp.Gt => $"{name} > {literal}",
                    CompareOp.Ge => $"{name} >= {literal}",
                    CompareOp.Contains => Provider is PostgreSQLDataProvider ? $"strpos({name}, {literal}) > 0" : $"instr({name}, {literal}) > 0",
                    CompareOp.StartsWith => Provider is PostgreSQLDataProvider ? $"{name} ^@ {literal}" : $"substr({name}, 1, length({literal})) = {literal}",
                    CompareOp.EndsWith => Provider is PostgreSQLDataProvider
                        ? $"right({name}, length({literal})) = {literal}"
                        : $"substr({name}, length({name}) - length({literal}) + 1) = {literal}",
                }),
        };
    }

    private Fin<string> Literal(ColumnDescriptor column, FilterValue value)
        => value switch {
            FilterValue.Flag { Value: var flag } => Boolean(flag),
            FilterValue.Integer { Value: var number } => number.ToString(CultureInfo.InvariantCulture),
            FilterValue.Real { Value: var real } when double.IsFinite(real) => real.ToString("R", CultureInfo.InvariantCulture),
            FilterValue.Real => Fault.Of(DataReason.Invalid, (Column: column.MemberName, Value: value)),
            FilterValue.Exact { Value: var exact } => Provider is PostgreSQLDataProvider
                ? exact.ToString(CultureInfo.InvariantCulture)
                : $"'{exact.ToString("G29", CultureInfo.InvariantCulture)}'",
            FilterValue.Text { Value: var text } => Text(column, text),
            FilterValue.Uuid { Value: var id } => Provider is PostgreSQLDataProvider ? $"'{id:D}'::uuid" : $"X'{Convert.ToHexString(id.ToByteArray(bigEndian: true))}'",
            FilterValue.Timestamp { Value: var instant } => Provider is PostgreSQLDataProvider
                ? $"timestamptz '{InstantPattern.ExtendedIso.Format(instant)}'"
                : instant.ToUnixTimeTicks().ToString(CultureInfo.InvariantCulture),
            FilterValue.CalendarDate { Value: var date } => $"{(Provider is PostgreSQLDataProvider ? "date " : "")}'{LocalDatePattern.Iso.Format(date)}'",
            FilterValue.Binary { Value: var bytes } => Provider is PostgreSQLDataProvider
                ? $"E'\\\\x{Convert.ToHexString(bytes.AsSpan())}'::bytea"
                : $"X'{Convert.ToHexString(bytes.AsSpan())}'",
            FilterValue.Choice { Name: var name, Ordinal: var ordinal } => !column.IsText
                && column.GetDbDataType(completeDataType: true).DataType is DataType.SByte or DataType.Byte or DataType.Int16 or DataType.UInt16
                    or DataType.Int32 or DataType.UInt32 or DataType.Int64 or DataType.UInt64
                ? ordinal.ToString(CultureInfo.InvariantCulture)
                : Text(column, name),
            FilterValue.Span { Value: var span } => span.ToInt128Nanoseconds() / (Provider is PostgreSQLDataProvider ? 1_000 : 1) is var units
                && units >= long.MinValue && units <= long.MaxValue
                    ? Provider is PostgreSQLDataProvider
                        ? string.Create(CultureInfo.InvariantCulture, $"interval '{(long)units} microseconds'")
                        : ((long)units).ToString(CultureInfo.InvariantCulture)
                    : Fault.Of(DataReason.Invalid, (Column: column.MemberName, Value: value)),
        };

    private string Boolean(bool value) => Provider is PostgreSQLDataProvider ? value ? "true" : "false" : value ? "1" : "0";

    private static string Quoted(string name) => $"\"{name.Replace("\"", "\"\"", StringComparison.Ordinal)}\"";

    private Fin<string> Text(ColumnDescriptor column, string value)
        => Fault.Unless(!value.Contains('\0', StringComparison.Ordinal), DataReason.Invalid, (Column: column.MemberName, Value: value))
            .Map(_ => value.Replace("'", "''", StringComparison.Ordinal))
            .Map(text => Provider is PostgreSQLDataProvider && text.Contains('\\', StringComparison.Ordinal)
                ? $"E'{text.Replace("\\", "\\\\", StringComparison.Ordinal)}'"
                : $"'{text}'");
}
