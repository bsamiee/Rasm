using System.Globalization;
using System.Numerics;
using Microsoft.Extensions.Configuration;
using NLog.Targets;

namespace Rasm.Telemetry;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SettingRejection(string Setting, string Value, string Accepted) {
    internal static (Option<T> Value, Option<SettingRejection> Rejected) Decode<T>(
        IConfiguration settings, string key, string accepted, Func<string, Option<T>> parse) {
        string? text = settings[key];
        Option<T> value = Optional(text).Bind(parse);
        return (value, value.IsNone && text is not null ? new SettingRejection(key, text, accepted) : None);
    }
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class UserFolder {
    private const string OutputSetting = "OUTPUT_DIR";

    public static readonly UserFolder Log = new(OutputSetting, "log", static name =>
        OperatingSystem.IsMacOS() ? Home("Library", "Logs", name)
        : OperatingSystem.IsWindows() ? Path.Join(Local, name, "Logs")
        : Path.Join(LinuxState, name));

    public static readonly UserFolder Image = Rendered("image");
    public static readonly UserFolder Video = Rendered("video");
    public static readonly UserFolder Audio = Rendered("audio");
    public static readonly UserFolder Cache = new("CACHE_DIR", "", Cached);
    public static readonly UserFolder State = new("STATE_DIR", "", static name => Path.Join(OperatingSystem.IsLinux() ? LinuxState : Local, name));

    public static readonly UserFolder Runtime = new("RUNTIME_DIR", "", static name =>
        Path.Join(OperatingSystem.IsLinux() ? Based("XDG_RUNTIME_DIR", UserTemporary) : Path.GetTempPath(), name));

    private static readonly Lazy<Seq<string>> s_settings = new(static () => toSeq(Items.Select(static folder => folder.Setting).Distinct(StringComparer.Ordinal)).Strict());

    public string Setting { get; }

    private readonly string _child;
    private readonly Func<string, string> _fallback;

    private static string Local => SpecialFolder(Environment.SpecialFolder.LocalApplicationData).IfNone(UserTemporary);
    private static string LinuxState => Based("XDG_STATE_HOME", static () => Home(".local", "state"));

    private static Option<string> Absolute(string? path) => Optional(path).Filter(Path.IsPathFullyQualified);

    // --- [PATHS]

    public string Of(IConfiguration settings, string name) => Resolved(settings, name).Path;

    public (string Path, Option<SettingRejection> Rejection) Resolved(IConfiguration settings, string name) {
        (Option<string> root, Option<SettingRejection> rejection) = Root(settings, Setting);
        return (Resolve(name, root), rejection);
    }

    public static (Func<UserFolder, string> Path, Seq<SettingRejection> Rejected) Read(IConfiguration settings, string name) {
        FrozenDictionary<string, (Option<string> Path, Option<SettingRejection> Rejection)> roots =
            s_settings.Value.ToFrozenDictionary(static key => key, key => Root(settings, key), StringComparer.Ordinal);
        return (folder => folder.Resolve(name, roots[folder.Setting].Path), s_settings.Value.Choose(key => roots[key].Rejection).Strict());
    }

    private string Resolve(string name, Option<string> root) => root.Match(Some: path => Path.Join(path, _child), None: () => _fallback(name));

    private static (Option<string> Path, Option<SettingRejection> Rejection) Root(IConfiguration settings, string key)
        => SettingRejection.Decode(settings, key, "a fully qualified folder path", Absolute);

    // --- [DEFAULTS]

    private static UserFolder Rendered(string kind) => new(OutputSetting, kind, name => Path.Join(Cached(name), kind));

    private static string Cached(string name)
        => OperatingSystem.IsMacOS()
            ? Path.Join(SpecialFolder(Environment.SpecialFolder.InternetCache).IfNone(static () => Home("Library", "Caches")), name)
        : OperatingSystem.IsWindows() ? Path.Join(Local, name, "Cache")
        : Path.Join(Based("XDG_CACHE_HOME", static () => Home(".cache")), name);

    private static string Based(string variable, Func<string> fallback) => Absolute(Environment.GetEnvironmentVariable(variable)).IfNone(fallback);

    private static string Home(params ReadOnlySpan<string> segments)
        => Path.Join([SpecialFolder(Environment.SpecialFolder.UserProfile).IfNone(UserTemporary), .. segments]);

    private static string UserTemporary() => Path.Join(Path.GetTempPath(), Environment.UserName);
    private static Option<string> SpecialFolder(Environment.SpecialFolder folder) => Absolute(Environment.GetFolderPath(folder, Environment.SpecialFolderOption.DoNotVerify));
}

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

    public static LogSettings Read(IConfiguration settings, string name, Seq<string> roots, LogLevel applicationLevel = LogLevel.Information,
        LogDestination.File? file = null) {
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
        LogLevel appLevel = level.IfNone(applicationLevel);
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
            rejected.Map(rejection => rejection with { Setting = TraceEnvironment.Key(Some(name), rejection.Setting) }).Strict());

        LogDestination OpenFile() {
            LogDestination.File defaults = file ?? new(Path.Join(folder(UserFolder.Log), $"{name}.log"));
            return defaults with {
                ArchiveAboveSize = size.IfNone(defaults.ArchiveAboveSize),
                ArchiveEvery = age.IfNone(defaults.ArchiveEvery),
                MaxArchiveFiles = files.IfNone(defaults.MaxArchiveFiles),
                MaxArchiveDays = days.IfNone(defaults.MaxArchiveDays),
            };
        }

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
