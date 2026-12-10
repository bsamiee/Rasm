using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Microsoft.Extensions.Options;
using Microsoft.Extensions.Primitives;
using NLog.Config;
using NLog.Extensions.Logging;
using NLog.Layouts;
using NLog.Targets;

namespace Rasm.Telemetry;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class LogTarget {
    public static readonly LogTarget File = new("file", static (file, name, record) => new PlatformAtomicFileTarget {
        FileName = Layout.FromLiteral(Path.Join(file.Directory, $"{name}.log")),
        ArchiveAboveSize = file.Size,
        ArchiveEvery = file.Age,
        MaxArchiveFiles = file.Files - 1,
        Layout = record,
    });
    public static readonly LogTarget Stderr = new("stderr", static (_, _, record) => new ConsoleTarget { StdErr = true, Layout = record });

    [UseDelegateFromConstructor]
    internal partial Target Open(LogFile file, string name, Layout record);
}

public sealed record LogFile(LogTarget Target, string Directory, long Size, FileArchivePeriod Age, int Files) {
    public static LogFile Default(string directory) => new(LogTarget.File, directory, 8L << 20, FileArchivePeriod.Day, 7);
}

public sealed record SettingRejection(string Setting, string Value, string Accepted);

public sealed record LogSettings(LogFile File, Seq<LoggerFilterRule> Rules, Seq<SettingRejection> Rejected) {

    // --- [ROWS]

    private const string LevelSetting = "LOG_LEVEL";
    private const string FilterSetting = "LOG_FILTER";

    private sealed record Row(string Setting, Func<string, LogFile, Option<LogFile>> Parse, string Accepted);

    private static readonly FrozenDictionary<string, FileArchivePeriod> s_archivePeriods =
        Enum.GetValues<FileArchivePeriod>().ToFrozenDictionary(static period => period.ToString(), StringComparer.OrdinalIgnoreCase);

    private static readonly Seq<Row> s_rows = [
        new("LOG_TARGET", static (text, file) => LogTarget.TryGet(text, out LogTarget? target) ? Some(file with { Target = target }) : None, string.Join(", ", LogTarget.Items.Select(static target => target.Key))),
        new("LOG_SIZE", static (text, file) => long.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out long size) && size > 0 ? Some(file with { Size = size }) : None, "a positive byte count"),
        new("LOG_AGE", static (text, file) => s_archivePeriods.TryGetValue(text, out FileArchivePeriod age) ? Some(file with { Age = age }) : None, string.Join(", ", Enum.GetNames<FileArchivePeriod>())),
        new("LOG_FILES", static (text, file) => int.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out int files) && files > 0 ? Some(file with { Files = files }) : None, "a positive file count"),
    ];

    private static readonly FrozenDictionary<string, LogLevel> s_levels = new Dictionary<string, LogLevel>(StringComparer.OrdinalIgnoreCase) {
        ["trace"] = LogLevel.Trace,
        ["debug"] = LogLevel.Debug,
        ["info"] = LogLevel.Information,
        ["information"] = LogLevel.Information,
        ["warn"] = LogLevel.Warning,
        ["warning"] = LogLevel.Warning,
        ["error"] = LogLevel.Error,
        ["fatal"] = LogLevel.Critical,
        ["critical"] = LogLevel.Critical,
        ["off"] = LogLevel.None,
        ["none"] = LogLevel.None,
    }.ToFrozenDictionary(StringComparer.OrdinalIgnoreCase);

    private static readonly string s_levelNames = string.Join(", ", s_levels.Keys);

    private static readonly string s_filterPairs = $"scope=level pairs with level {s_levelNames}";

    // --- [READS]

    private sealed record Leveled(SettingRejection Asked, Option<LoggerFilterRule> Rule) {
        public static Leveled Of(string setting, string text, string scope, string level, string accepted) =>
            new(new SettingRejection(setting, text, accepted), s_levels.TryGetValue(level, out LogLevel least) ? Some(new LoggerFilterRule(providerName: null, scope, least, filter: null)) : None);
    }

    public static LogSettings Read(IConfiguration settings, string name, Seq<string> roots) {
        LogFile initial = LogFile.Default(UserFolder.Log.Of(settings, name));
        (LogFile file, Seq<SettingRejection> refused) = s_rows.Fold((File: initial, Refused: UserFolder.Rejected(settings)), (read, row) =>
            Optional(settings[row.Setting]).Match(
                Some: text => row.Parse(text, read.File).Match(Some: file => (file, read.Refused), None: () => (read.File, read.Refused.Add(new SettingRejection(row.Setting, text, row.Accepted)))),
                None: () => read));
        (Seq<LoggerFilterRule> levelRules, Option<SettingRejection> levelRejected) = Optional(settings[LevelSetting]).Match(
            Some: text => s_levels.TryGetValue(text, out LogLevel least)
                ? (roots.Map(root => new LoggerFilterRule(providerName: null, root, least, filter: null)), Option<SettingRejection>.None)
                : (Seq<LoggerFilterRule>(), Some(new SettingRejection(LevelSetting, text, s_levelNames))),
            None: static () => (Seq<LoggerFilterRule>(), Option<SettingRejection>.None));
        Seq<Leveled> filtered = (
            from text in Optional(settings[FilterSetting]).ToSeq()
            from pair in toSeq(text.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries))
            select pair.Split('=', StringSplitOptions.TrimEntries) is [var scope, var level]
                ? Leveled.Of(FilterSetting, pair, scope, level, s_filterPairs)
                : new Leveled(new SettingRejection(FilterSetting, pair, s_filterPairs), None)).Strict();
        return new(
            file,
            roots.Map(static root => new LoggerFilterRule(providerName: null, root, LogLevel.Information, filter: null)) + levelRules + filtered.Choose(static row => row.Rule),
            (refused + levelRejected.ToSeq() + filtered.Filter(static row => row.Rule.IsNone).Map(static row => row.Asked)).Map(rejection => rejection with { Setting = ProcessEnvironment.Key(Some(name), rejection.Setting) }));
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed partial class JsonLinesLoggerProvider : ILoggerProvider {

    // --- [STATE]

    private static readonly FrozenDictionary<NLog.LogLevel, (int Number, string Text)> s_severities = new Dictionary<NLog.LogLevel, (int Number, string Text)> {
        [NLog.LogLevel.Trace] = (1, "TRACE"),
        [NLog.LogLevel.Debug] = (5, "DEBUG"),
        [NLog.LogLevel.Info] = (9, "INFO"),
        [NLog.LogLevel.Warn] = (13, "WARN"),
        [NLog.LogLevel.Error] = (17, "ERROR"),
        [NLog.LogLevel.Fatal] = (21, "FATAL"),
    }.ToFrozenDictionary();

    private readonly NLog.LogFactory _factory = new() { AutoShutdown = false };
    private readonly Atom<(LanguageExt.HashSet<SettingRejection> Seen, Seq<SettingRejection> Fresh)> _reported = Atom((HashSet<SettingRejection>(), Seq<SettingRejection>()));
    private readonly NLogLoggerProvider _provider;
    private readonly JsonLayout _layout;
    private readonly Option<IDisposable> _reload;
    private readonly ILogger _logger;
    private readonly string _name;
    private readonly bool _mirrorWarnings;
    private readonly Seq<SettingRejection> _startupRejected;

    internal JsonLinesLoggerProvider(IOptionsMonitor<LogSettings> settings, Seq<SettingRejection> startupRejected, string name, Option<string> version, bool mirrorWarnings) {
        _name = name;
        _mirrorWarnings = mirrorWarnings;
        _startupRejected = startupRejected;
        _layout = Record(name, version);
        _provider = new NLogLoggerProvider(new NLogProviderOptions { CaptureEventId = EventIdCaptureType.None, IncludeScopes = false, ShutdownOnDispose = true }, _factory);
        _logger = _provider.CreateLogger(typeof(JsonLinesLoggerProvider).ToString());
        Apply(settings.CurrentValue);
        _reload = Optional(settings.OnChange(Apply));
    }

    // --- [LOGGERS]

    public ILogger CreateLogger(string categoryName) => _provider.CreateLogger(categoryName);

    public void Dispose() {
        _reload.Iter(static subscription => subscription.Dispose());
        _provider.Dispose();
        _factory.Dispose();
    }

    private void Apply(LogSettings read) {
        LoggingConfiguration configuration = new(_factory);
        configuration.AddRuleForAllLevels(read.File.Target.Open(read.File, _name, _layout));
        if (_mirrorWarnings && read.File.Target == LogTarget.File)
            configuration.AddRule(NLog.LogLevel.Warn, NLog.LogLevel.Fatal, LogTarget.Stderr.Open(read.File, _name, "${message}${onexception:inner=\\: ${exception:format=Message}}"));
        _factory.Configuration = configuration;
        (_, Seq<SettingRejection> fresh) = _reported.Swap(state => (read.Rejected + _startupRejected).Filter(rejection => !state.Seen.Contains(rejection)).Distinct().Strict() switch {
            var unseen => (unseen.Fold(state.Seen, static (seen, rejection) => seen.Add(rejection)), unseen),
        });
        fresh.Iter(rejection => Rejected(_logger, rejection.Setting, rejection.Value, rejection.Accepted));
    }

    // --- [RECORDS]

    private static (int Number, string Text) Severity(NLog.LogLevel level) =>
        s_severities.TryGetValue(level, out (int Number, string Text) mapped) ? mapped : (0, "UNSPECIFIED");

    private static Activity? ActiveSpan() =>
        Activity.Current is { TraceId: var traceId } activity && traceId != default ? activity : null;

    private static JsonLayout Record(string name, Option<string> version) {
        JsonLayout resource = new() {
            Attributes = {
                new JsonAttribute("service.name", Layout.FromLiteral(name)),
            },
        };
        version.Iter(held => resource.Attributes.Add(new JsonAttribute("service.version", Layout.FromLiteral(held))));
        resource.Attributes.Add(new JsonAttribute("process.pid", "${processid}", encode: false));
        return new() {
            Attributes = {
                new JsonAttribute("timestamp", "${date:universalTime=true:format=yyyy-MM-ddTHH\\:mm\\:ss.ffffffZ}"),
                new JsonAttribute("severity_text", Layout<string>.FromMethod(static entry => Severity(entry.Level).Text)),
                new JsonAttribute("severity_number", Layout<int>.FromMethod(static entry => Severity(entry.Level).Number), encode: false),
                new JsonAttribute("body", "${message:raw=true}"),
                new JsonAttribute("scope", "${logger}"),
                new JsonAttribute("trace_id", Layout<string?>.FromMethod(static _ => ActiveSpan()?.TraceId.ToHexString())),
                new JsonAttribute("span_id", Layout<string?>.FromMethod(static _ => ActiveSpan()?.SpanId.ToHexString())),
                new JsonAttribute("trace_flags", Layout<string?>.FromMethod(static _ => ActiveSpan() is { } activity ? ((byte)activity.ActivityTraceFlags).ToString("x2", CultureInfo.InvariantCulture) : null)),
                new JsonAttribute("attributes", new JsonLayout {
                    RenderEmptyObject = false,
                    IncludeEventProperties = true,
                    ExcludeProperties = { "CodeFunctionName", "ErrorType", "ErrorMessage", "exception.type", "exception.message", "exception.stacktrace" },
                    Attributes = {
                        new JsonAttribute("code.function.name", "${event-properties:CodeFunctionName}"),
                        new JsonAttribute("error.type", "${event-properties:ErrorType}"),
                        new JsonAttribute("error.message", "${event-properties:ErrorMessage}"),
                        new JsonAttribute("exception.type", "${exception:format=Type}"),
                        new JsonAttribute("exception.message", "${exception:format=Message}"),
                        new JsonAttribute("exception.stacktrace", "${when:when=level>=LogLevel.Error:inner=${exception:format=ToString}}"),
                    },
                }),
                new JsonAttribute("resource", resource),
            },
        };
    }

    [LoggerMessage(Level = LogLevel.Warning, Message = "Setting refused, default stands: {variable}={value}, accepts {accepted}")]
    private static partial void Rejected(ILogger logger, string variable, string value, string accepted);
}

internal sealed class LogSettingsFactory(IConfiguration settings, string program, Seq<string> roots) : IOptionsFactory<LogSettings> {
    public LogSettings Create(string name) => LogSettings.Read(settings, program, roots);
}

internal sealed class PlatformAtomicFileTarget : AtomicFileTarget {
    protected override Stream CreateFileStream(string filePath, int bufferSize) {
        if (OperatingSystem.IsMacOS() && !File.Exists(filePath)) {
            Optional(Path.GetDirectoryName(filePath)).Filter(static dir => dir.Length > 0).Iter(static dir => ignore(Directory.CreateDirectory(dir)));
            using FileStream created = new(filePath, FileMode.OpenOrCreate, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete);
        }
        return base.CreateFileStream(filePath, bufferSize);
    }
}

internal sealed class LogFilterReloader : IOptionsChangeTokenSource<LoggerFilterOptions>, IDisposable {
    private sealed record Signal(CancellationTokenSource Source, CancellationChangeToken Token);

    private readonly Option<IDisposable> _subscription;
    private readonly Lock _gate = new();
    private Signal _signal;
    private bool _disposed;

    internal LogFilterReloader(IOptionsMonitor<LogSettings> settings) {
        _signal = Fresh();
        _subscription = Optional(settings.OnChange(_ => Reload()));
    }

    public string? Name => Options.DefaultName;

    public IChangeToken GetChangeToken() {
        lock (_gate) return _signal.Token;
    }

    public void Dispose() {
        _subscription.Iter(static held => held.Dispose());
        Signal? released = null;
        lock (_gate) {
            if (!_disposed) {
                _disposed = true;
                released = _signal;
            }
        }
        released?.Source.Dispose();
    }

    private void Reload() {
        Signal? previous = null;
        lock (_gate) {
            if (!_disposed) {
                previous = _signal;
                _signal = Fresh();
            }
        }
        Optional(previous).Iter(static held => {
            held.Source.Cancel();
            held.Source.Dispose();
        });
    }

    private static Signal Fresh() {
        CancellationTokenSource source = new();
        return new Signal(source, new CancellationChangeToken(source.Token));
    }
}

internal sealed class LogFilterConfiguration(IOptionsMonitor<LogSettings> settings) : IConfigureOptions<LoggerFilterOptions> {
    public void Configure(LoggerFilterOptions options) {
        options.MinLevel = LogLevel.Warning;
        settings.CurrentValue.Rules.Iter(options.Rules.Add);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class JsonLinesLoggerExtensions {
    extension(ILoggingBuilder builder) {
        public ILoggingBuilder AddJsonLines(IConfiguration settings, string name, Option<string> version, Seq<string> roots, bool mirrorWarnings = false) {
            builder.Services.AddOptions();
            builder.Services
                .AddSingleton<IOptionsFactory<LogSettings>>(_ => new LogSettingsFactory(settings, name, roots))
                .AddSingleton<IOptionsChangeTokenSource<LogSettings>>(new ConfigurationChangeTokenSource<LogSettings>(settings))
                .AddSingleton<IOptionsChangeTokenSource<LoggerFilterOptions>>(static services => new LogFilterReloader(services.GetRequiredService<IOptionsMonitor<LogSettings>>()))
                .AddSingleton<IConfigureOptions<LoggerFilterOptions>>(static services => new LogFilterConfiguration(services.GetRequiredService<IOptionsMonitor<LogSettings>>()));
            builder.Services.TryAddEnumerable(ServiceDescriptor.Singleton<ILoggerProvider, JsonLinesLoggerProvider>(services => new JsonLinesLoggerProvider(
                services.GetRequiredService<IOptionsMonitor<LogSettings>>(), toSeq(services.GetServices<SettingRejection>()), name, version, mirrorWarnings)));
            return builder;
        }
    }
}
