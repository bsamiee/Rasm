using System.Globalization;
using LinqToDB;
using LinqToDB.DataProvider;
using LinqToDB.DataProvider.PostgreSQL;
using LinqToDB.Internal.DataProvider.PostgreSQL;
using LinqToDB.Internal.DataProvider.SQLite;
using LinqToDB.Mapping;
using NodaTime;
using NodaTime.Text;

namespace Rasm.Data.Records;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SqlDialect(IDataProvider Provider, Func<Error, Error> MapFault) {
    private bool IsPostgres => Provider is PostgreSQLDataProvider;

    public string TablePrefix { get; init; } = "";

    public Option<string> DatabaseSchema { get; init; }

    public bool EmitNotices { get; init; }

    public string RowIdColumn => IsPostgres ? "ctid" : "rowid";

    internal IQueryable<T> Unlocked<T>(IQueryable<T> rows) where T : class => IsPostgres ? rows.AsPostgreSQL().ForUpdateSkipLockedHint() : rows;

    internal string Existing(string column) => IsPostgres ? "DO SELECT" : $"DO UPDATE SET {column} = EXCLUDED.{column}";

    public Fin<string> ToSql<T>(EntityDescriptor entity, Filter<T> filter) where T : class
        => Provider is PostgreSQLDataProvider or SQLiteDataProvider
            ? filter.Fold(
                parts => parts.IsEmpty ? Boolean(value: true) : parts.Traverse(identity).As().Map(static held => $"({string.Join(" AND ", held)})"),
                parts => parts.IsEmpty ? Boolean(value: false) : parts.Traverse(identity).As().Map(static held => $"({string.Join(" OR ", held)})"),
                static inner => inner.Map(static held => $"NOT ({held})"),
                comparison => entity.Described(comparison.Column.MemberName).Bind(held => Compared(held, comparison)),
                members => entity.Described(members.Column.MemberName).Bind(held => Membership(held, members.Values)),
                absent => entity.Described(absent.Column.MemberName).Map(static held => $"{Quoted(held.ColumnName)} IS NULL"))
            : Fault.Of(DataReason.Unsupported, (Provider: Provider.GetType(), Row: typeof(T)));

    private Fin<string> Membership(ColumnDescriptor column, Seq<FilterValue> values)
        => values.IsEmpty
            ? Boolean(value: false)
            : values.Traverse(value => Literal(column, value)).As().Map(literals => $"{Quoted(column.ColumnName)} IN ({string.Join(", ", literals)})");

    private Fin<string> Compared<T>(ColumnDescriptor column, Filter<T>.Compare comparison) where T : class {
        string name = Quoted(column.ColumnName);
        FilterValue value = comparison.Value;
        return !value.Supports(comparison.Op) || (comparison.Op.IsTextual && comparison.Column.Unwrapped != typeof(string))
            ? Fault.Of(DataReason.Invalid, (Column: column.MemberName, comparison.Op, Value: value))
            : Provider is SQLiteDataProvider && comparison.Column.Exact(value) && comparison.Op.IsOrdered
                ? Fault.Of(DataReason.Unsupported, (Column: column.MemberName, comparison.Op, Value: value))
                : Literal(column, value).Map(literal => (comparison.Op, IsPostgres) switch {
                    (CompareOp.Eq, _) => $"{name} = {literal}",
                    (CompareOp.Lt, _) => $"{name} < {literal}",
                    (CompareOp.Le, _) => $"{name} <= {literal}",
                    (CompareOp.Gt, _) => $"{name} > {literal}",
                    (CompareOp.Ge, _) => $"{name} >= {literal}",
                    (CompareOp.Contains, true) => $"strpos({name}, {literal}) > 0",
                    (CompareOp.Contains, false) => $"instr({name}, {literal}) > 0",
                    (CompareOp.StartsWith, true) => $"{name} ^@ {literal}",
                    (CompareOp.StartsWith, false) => $"substr({name}, 1, length({literal})) = {literal}",
                    (CompareOp.EndsWith, true) => $"right({name}, length({literal})) = {literal}",
                    (CompareOp.EndsWith, false) => $"substr({name}, length({name}) - length({literal}) + 1) = {literal}",
                });
    }

    private Fin<string> Literal(ColumnDescriptor column, FilterValue value)
        => value switch {
            FilterValue.Flag { Value: var flag } => Boolean(flag),
            FilterValue.Integer { Value: var number } => number.ToString(CultureInfo.InvariantCulture),
            FilterValue.Real { Value: var real } when double.IsFinite(real) => real.ToString("R", CultureInfo.InvariantCulture),
            FilterValue.Real => Fault.Of(DataReason.Invalid, (Column: column.MemberName, Value: value)),
            FilterValue.Exact { Value: var exact } => IsPostgres
                ? exact.ToString(CultureInfo.InvariantCulture)
                : $"'{exact.ToString("G29", CultureInfo.InvariantCulture)}'",
            FilterValue.Text { Value: var text } => Text(column, text),
            FilterValue.Uuid { Value: var id } => IsPostgres ? $"'{id:D}'::uuid" : $"X'{Convert.ToHexString(id.ToByteArray(bigEndian: true))}'",
            FilterValue.Timestamp { Value: var instant } => IsPostgres
                ? $"timestamptz '{InstantPattern.ExtendedIso.Format(instant)}'"
                : instant.ToUnixTimeTicks().ToString(CultureInfo.InvariantCulture),
            FilterValue.CalendarDate { Value: var date } => $"{(IsPostgres ? "date " : "")}'{LocalDatePattern.Iso.Format(date.WithCalendar(CalendarSystem.Iso))}'",
            FilterValue.Binary { Value: var bytes } => IsPostgres
                ? $"E'\\\\x{Convert.ToHexString(bytes.AsSpan())}'::bytea"
                : $"X'{Convert.ToHexString(bytes.AsSpan())}'",
            FilterValue.Choice { Ordinal: var ordinal } when !IsPostgres && StoreSchema.Underlying(column.GetConvertedDbDataType().SystemType) == typeof(ulong)
                => $"'{ordinal.ToString(CultureInfo.InvariantCulture)}'",
            FilterValue.Choice { Name: var name, Ordinal: var ordinal } => !column.IsText
                && column.GetDbDataType(completeDataType: true).DataType is DataType.SByte or DataType.Byte or DataType.Int16 or DataType.UInt16
                    or DataType.Int32 or DataType.UInt32 or DataType.Int64 or DataType.UInt64
                ? ordinal.ToString(CultureInfo.InvariantCulture)
                : Text(column, name),
            FilterValue.Span { Value: var span } when span.ToInt128Nanoseconds() / (IsPostgres ? 1_000 : 1) is var units && units >= long.MinValue && units <= long.MaxValue
                => IsPostgres
                    ? string.Create(CultureInfo.InvariantCulture, $"interval '{(long)units} microseconds'")
                    : ((long)units).ToString(CultureInfo.InvariantCulture),
            FilterValue.Span => Fault.Of(DataReason.Invalid, (Column: column.MemberName, Value: value)),
        };

    private string Boolean(bool value)
        => (IsPostgres, value) switch {
            (true, true) => "true",
            (true, false) => "false",
            (false, true) => "1",
            (false, false) => "0",
        };

    private static string Quoted(string name) => $"\"{name.Replace("\"", "\"\"", StringComparison.Ordinal)}\"";

    private Fin<string> Text(ColumnDescriptor column, string value)
        => Fault.Unless(!value.Contains('\0', StringComparison.Ordinal), DataReason.Invalid, (Column: column.MemberName, Value: value))
            .Map(_ => value.Replace("'", "''", StringComparison.Ordinal))
            .Map(text => IsPostgres && text.Contains('\\', StringComparison.Ordinal)
                ? $"E'{text.Replace("\\", "\\\\", StringComparison.Ordinal)}'"
                : $"'{text}'");
}
