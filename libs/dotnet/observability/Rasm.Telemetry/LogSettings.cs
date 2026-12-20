using System.Globalization;
using System.Numerics;
using Microsoft.Extensions.Configuration;
using NLog.Targets;

namespace Rasm.Telemetry;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LogSettings(LogDestination Destination, Seq<LoggerFilterRule> Rules = default, Seq<SettingRejection> Rejected = default) {
    private static readonly FrozenDictionary<string, FileArchivePeriod> s_periods =
        Enum.GetValues<FileArchivePeriod>().ToFrozenDictionary(static period => period.ToString(), StringComparer.OrdinalIgnoreCase);

    private static readonly FrozenDictionary<string, LogLevel> s_levels = Enum.GetValues<LogLevel>().Select(static level => (Name: level.ToString(), Value: level))
        .Concat(NLog.LogLevel.AllLevels.Select(static level => (level.Name, Value: (LogLevel)level.Ordinal)))
        .DistinctBy(static level => level.Name, StringComparer.OrdinalIgnoreCase)
        .ToFrozenDictionary(static level => level.Name, static level => level.Value, StringComparer.OrdinalIgnoreCase);

    private static readonly string s_levelNames = string.Join(", ", s_levels.Keys.Order(StringComparer.OrdinalIgnoreCase));
    private static readonly string s_periodNames = string.Join(", ", s_periods.Keys.Order(StringComparer.OrdinalIgnoreCase));

    public LogLevel MinimumLevel { get; init; } = LogLevel.Warning;

    public static LogSettings Read(IConfiguration settings, string name, Seq<string> roots) {
        const string Filter = "LOG_FILTER";
        const string File = "file";
        const string StandardError = "stderr";
        (Func<UserFolder, string> folder, Seq<SettingRejection> folders) = UserFolder.Read(settings, name);
        (Option<long> size, Option<SettingRejection> sizeError) = SettingRejection.Decode(settings, "LOG_SIZE", "a positive byte count", static text => Limit(text, 1L));
        (Option<int> files, Option<SettingRejection> filesError) = SettingRejection.Decode(settings, "LOG_FILES", "a positive file count", static text => Limit(text, 1));
        (Option<int> days, Option<SettingRejection> daysError) = SettingRejection.Decode(settings, "LOG_ARCHIVE_DAYS", "a nonnegative day count", static text => Limit(text, 0));
        (Option<FileArchivePeriod> age, Option<SettingRejection> ageError) = SettingRejection.Decode(settings, "LOG_AGE", s_periodNames, static text => Named(s_periods, text));
        (Option<LogLevel> level, Option<SettingRejection> levelError) = SettingRejection.Decode(settings, "LOG_LEVEL", s_levelNames, static text => Named(s_levels, text));
        (Option<LogDestination> destination, Option<SettingRejection> targetError) = SettingRejection.Decode(settings, "LOG_TARGET", $"{File}, {StandardError}", Destination);
        LogLevel appLevel = level.IfNone(LogLevel.Information);
        Seq<(string Text, Option<LoggerFilterRule> Rule)> filters = toSeq(settings[Filter]?.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries) ?? [])
            .Map(static text => (Text: text, Rule: text.Split('=', StringSplitOptions.TrimEntries) switch {
                [var scope, var least] when scope.AsSpan().Count('*') <= 1 => Named(s_levels, least).Map(severity => Rule(scope, severity)),
                _ => None,
            })).Strict();
        Seq<SettingRejection> rejected = folders + Seq(targetError, sizeError, ageError, filesError, daysError, levelError).Somes()
            + filters.Filter(static pair => pair.Rule.IsNone).Map(static pair => new SettingRejection(Filter, pair.Text, $"scope=level pairs with level {s_levelNames}"));
        return new(
            destination.IfNone(OpenFile),
            [.. roots.Map(root => Rule(root, appLevel)), .. filters.Choose(static pair => pair.Rule)],
            rejected.Map(rejection => rejection with { Setting = ProcessEnvironment.Key(Some(name), rejection.Setting) }).Strict());

        LogDestination OpenFile() => new LogDestination.File(
            Path.Join(folder(UserFolder.Log), $"{name}.log"), size.IfNone(8L << 20), age.IfNone(FileArchivePeriod.Day), files.IfNone(7)) { MaxArchiveDays = days.IfNone(0) };

        Option<LogDestination> Destination(string text) => text.AsSpan().Trim() switch {
            var value when value.Equals(File, StringComparison.OrdinalIgnoreCase) => OpenFile(),
            var value when value.Equals(StandardError, StringComparison.OrdinalIgnoreCase) => new LogDestination.StandardError(),
            _ => None,
        };

        static LoggerFilterRule Rule(string category, LogLevel level) => new(providerName: null, category, level, filter: null);

        static Option<T> Limit<T>(string text, T minimum) where T : struct, IBinaryInteger<T>
            => T.TryParse(text.AsSpan().Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out T value) && value >= minimum ? value : None;

        static Option<T> Named<T>(FrozenDictionary<string, T> choices, string text) where T : struct
            => choices.GetAlternateLookup<ReadOnlySpan<char>>().TryGetValue(text.AsSpan().Trim(), out T value) ? value : None;
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

public sealed record SettingRejection(string Setting, string Value, string Accepted) {
    internal static (Option<T> Value, Option<SettingRejection> Rejected) Decode<T>(
        IConfiguration settings, string key, string accepted, Func<string, Option<T>> parse) {
        string? text = settings[key];
        Option<T> value = Optional(text).Bind(parse);
        return (value, value.IsNone && text is not null ? new SettingRejection(key, text, accepted) : None);
    }
}
