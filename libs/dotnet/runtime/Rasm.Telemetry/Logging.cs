using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Microsoft.Extensions.Options;
using Microsoft.Extensions.Primitives;
using Microsoft.Win32.SafeHandles;
using NLog.Config;
using NLog.Extensions.Logging;
using NLog.Layouts;
using NLog.Targets;

namespace Rasm.Telemetry;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class LogTarget {
    public static readonly LogTarget Stderr = new("stderr", static (_, _, record) => new ConsoleTarget { StdErr = true, Layout = record }, static (_, _) => None);
    public static readonly LogTarget File = new("file", static (file, name, record) => new PlatformAtomicFileTarget {
        FileName = Layout.FromLiteral(Path.Join(file.Directory, $"{name}.log")),
        ArchiveAboveSize = file.Size,
        ArchiveEvery = file.Age,
        MaxArchiveFiles = file.Files - 1,
        Layout = record,
    }, static (file, name) => Some(Stderr.Open(file, name, "${message}${onexception:inner=\\: ${exception:format=Message}}")));

    [UseDelegateFromConstructor]
    internal partial Target Open(LogFile file, string name, Layout record);

    [UseDelegateFromConstructor]
    internal partial Option<Target> Mirror(LogFile file, string name);
}

public sealed record LogFile(LogTarget Target, string Directory, long Size, FileArchivePeriod Age, int Files) {
    public static LogFile Default(string directory) => new(LogTarget.File, directory, 8L << 20, FileArchivePeriod.Day, 7);
}

public sealed record SettingRejection(string Setting, string Value, string Accepted);

public sealed record LogSettings(LogFile File, Seq<LoggerFilterRule> Rules, Seq<SettingRejection> Rejected) {
    public static LogSettings Read(IConfiguration settings, string name, Seq<string> roots)
        => LogSetting.Items.Aggregate(
            new LogSettings(LogFile.Default(UserFolder.Log.Of(settings, name)), roots.Map(static root => new LoggerFilterRule(providerName: null, root, LogLevel.Information, filter: null)), UserFolder.Rejected(settings)),
            (read, setting) => setting.Applied(settings, roots, read),
            read => read with { Rejected = read.Rejected.Map(rejection => rejection with { Setting = ProcessEnvironment.Key(Some(name), rejection.Setting) }) });
}

[SmartEnum<string>]
internal sealed partial class LogSetting {

    // --- [TABLES]

    private static readonly FrozenDictionary<string, FileArchivePeriod> s_archivePeriods =
        Enum.GetValues<FileArchivePeriod>().ToFrozenDictionary(static period => period.ToString(), StringComparer.OrdinalIgnoreCase);

    private static readonly FrozenDictionary<string, LogLevel> s_levels = Enum.GetValues<LogLevel>().Select(static level => (Alias: level.ToString(), Least: level))
        .Concat(NLog.LogLevel.AllLevels.Select(static level => (Alias: level.Name, Least: (LogLevel)level.Ordinal)))
        .DistinctBy(static level => level.Alias, StringComparer.OrdinalIgnoreCase)
        .ToFrozenDictionary(static level => level.Alias, static level => level.Least, StringComparer.OrdinalIgnoreCase);

    private static readonly string s_levelNames = string.Join(", ", s_levels.Keys);

    // --- [ITEMS]

    public static readonly LogSetting Target = new("LOG_TARGET", string.Join(", ", LogTarget.Items.Select(static target => target.Key)), None,
        static (read, text, _) => LogTarget.TryGet(text, out LogTarget? target) ? Some(read with { File = read.File with { Target = target } }) : None);
    public static readonly LogSetting Size = new("LOG_SIZE", "a positive byte count", None,
        static (read, text, _) => long.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out long size) && size > 0 ? Some(read with { File = read.File with { Size = size } }) : None);
    public static readonly LogSetting Age = new("LOG_AGE", string.Join(", ", Enum.GetNames<FileArchivePeriod>()), None,
        static (read, text, _) => s_archivePeriods.TryGetValue(text, out FileArchivePeriod age) ? Some(read with { File = read.File with { Age = age } }) : None);
    public static readonly LogSetting Files = new("LOG_FILES", "a positive file count", None,
        static (read, text, _) => int.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out int files) && files > 0 ? Some(read with { File = read.File with { Files = files } }) : None);
    public static readonly LogSetting Level = new("LOG_LEVEL", s_levelNames, None,
        static (read, text, roots) => s_levels.TryGetValue(text, out LogLevel least)
            ? Some(read with { Rules = read.Rules + roots.Map(root => new LoggerFilterRule(providerName: null, root, least, filter: null)) })
            : None);
    public static readonly LogSetting Filter = new("LOG_FILTER", $"scope=level pairs with level {s_levelNames}", ',',
        static (read, pair, _) => pair.Split('=', StringSplitOptions.TrimEntries) is [var scope, var level] && s_levels.TryGetValue(level, out LogLevel least)
            ? Some(read with { Rules = read.Rules.Add(new LoggerFilterRule(providerName: null, scope, least, filter: null)) })
            : None);

    public string Accepted { get; }

    private readonly Option<char> _separator;

    // --- [READS]

    [UseDelegateFromConstructor]
    private partial Option<LogSettings> Parsed(LogSettings read, string text, Seq<string> roots);

    internal LogSettings Applied(IConfiguration settings, Seq<string> roots, LogSettings read)
        => Optional(settings[Key]).ToSeq()
            .Bind(text => _separator.Map(separator => toSeq(text.Split(separator, StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries))).IfNone(() => [text]))
            .Fold(read, (held, piece) => Parsed(held, piece, roots).IfNone(() => held with { Rejected = held.Rejected.Add(new SettingRejection(Key, piece, Accepted)) }));
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed partial class JsonLinesLoggerProvider : ILoggerProvider {

    // --- [STATE]

    private static readonly FrozenDictionary<NLog.LogLevel, (int Number, string Text)> s_severities =
        NLog.LogLevel.AllLoggingLevels.ToFrozenDictionary(static level => level, static level => ((level.Ordinal * 4) + 1, level.Name.ToUpperInvariant()));

    private readonly NLogLoggerProvider _provider = new(new NLogProviderOptions { CaptureEventId = EventIdCaptureType.None, IncludeScopes = false, ShutdownOnDispose = true }, new NLog.LogFactory { AutoShutdown = false });
    private readonly Atom<(HashSet<SettingRejection> Seen, Seq<SettingRejection> Fresh)> _reported = Atom((HashSet<SettingRejection>(), Seq<SettingRejection>()));
    private readonly JsonLayout _layout;
    private readonly Option<IDisposable> _reload;
    private readonly ILogger _logger;
    private readonly string _name;
    private readonly Option<LogLevel> _mirror;
    private readonly Seq<SettingRejection> _startupRejected;

    internal JsonLinesLoggerProvider(IOptionsMonitor<LogSettings> settings, Seq<SettingRejection> startupRejected, string name, Option<string> version, Option<LogLevel> mirror) {
        _name = name;
        _mirror = mirror;
        _startupRejected = startupRejected;
        _layout = Record(name, version);
        _logger = _provider.CreateLogger(typeof(JsonLinesLoggerProvider).ToString());
        Apply(settings.CurrentValue);
        _reload = Optional(settings.OnChange(Apply));
    }

    // --- [LOGGERS]

    public ILogger CreateLogger(string categoryName) => _provider.CreateLogger(categoryName);

    public void Dispose() {
        _reload.Iter(static subscription => subscription.Dispose());
        _provider.Dispose();
        _provider.LogFactory.Dispose();
    }

    private void Apply(LogSettings read) {
        LoggingConfiguration configuration = new(_provider.LogFactory);
        configuration.AddRuleForAllLevels(read.File.Target.Open(read.File, _name, _layout));
        (from least in _mirror from mirror in read.File.Target.Mirror(read.File, _name) select (Least: least, Target: mirror))
            .Iter(rule => configuration.AddRule(NLog.LogLevel.FromOrdinal((int)rule.Least), NLog.LogLevel.Fatal, rule.Target));
        _provider.LogFactory.Configuration = configuration;
        Seq<SettingRejection> asked = (read.Rejected + _startupRejected).Distinct().Strict();
        _reported.Swap(state => (state.Seen.Union(asked), asked.Filter(rejection => !state.Seen.Contains(rejection)).Strict())).Fresh
            .Iter(rejection => Rejected(_logger, rejection.Setting, rejection.Value, rejection.Accepted));
    }

    // --- [RECORDS]

    private static (int Number, string Text) Severity(NLog.LogLevel level)
        => s_severities.TryGetValue(level, out (int Number, string Text) mapped) ? mapped : (0, "UNSPECIFIED");

    private static Activity? ActiveSpan()
        => Activity.Current is { TraceId: var traceId } activity && traceId != default ? activity : null;

    private static JsonLayout Record(string name, Option<string> version) => new() {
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
            new JsonAttribute("resource", new JsonLayout {
                Attributes = {
                    new JsonAttribute("service.name", Layout.FromLiteral(name)),
                    new JsonAttribute("service.version", version.Map(Layout.FromLiteral).IfNone(Layout.Empty)),
                    new JsonAttribute("process.pid", "${processid}", encode: false),
                },
            }),
        },
    };

    [LoggerMessage(Level = LogLevel.Warning, Message = "Setting refused, default stands: {variable}={value}, accepts {accepted}")]
    private static partial void Rejected(ILogger logger, string variable, string value, string accepted);
}

internal sealed class LogSettingsFactory(IConfiguration settings, string program, Seq<string> roots) : IOptionsFactory<LogSettings> {
    public LogSettings Create(string name) => LogSettings.Read(settings, program, roots);
}

internal sealed partial class PlatformAtomicFileTarget : AtomicFileTarget {
    protected override Stream CreateFileStream(string filePath, int bufferSize)
        => OperatingSystem.IsMacOS() && ConcurrentWrites && KeepFileOpen && !ReplaceFileContentsOnEachWrite
            ? AppendStream.At(filePath)
            : base.CreateFileStream(filePath, bufferSize);

    private sealed partial class AppendStream : FileStream {
        private const int WriteAppendCloseOnExec = 0x0001 | 0x00000008 | 0x01000000;
        private readonly SafeFileHandle _handle;

        private AppendStream(SafeFileHandle handle) : base(handle, FileAccess.Write, bufferSize: 1) => _handle = handle;

        public static AppendStream At(string path) {
            using SafeFileHandle created = File.OpenHandle(path, FileMode.OpenOrCreate, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete);
            return Open(path, WriteAppendCloseOnExec) switch {
                < 0 => throw new IOException($"{path}: {Marshal.GetPInvokeErrorMessage(Marshal.GetLastPInvokeError())}"),
                var descriptor => new AppendStream(new SafeFileHandle(descriptor, ownsHandle: true)),
            };
        }

        public override void Write(byte[] buffer, int offset, int count) => Write(buffer.AsSpan(offset, count));

        public override void Write(ReadOnlySpan<byte> buffer)
            => ignore(Appended(_handle, buffer, (nuint)buffer.Length) switch {
                < 0 => throw new IOException(Marshal.GetPInvokeErrorMessage(Marshal.GetLastPInvokeError())),
                var written when written == buffer.Length => unit,
                _ => throw new IOException("The log record could not be appended in full"),
            });

        [LibraryImport("libc", EntryPoint = "open", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
        private static partial int Open(string path, int flags);

        [LibraryImport("libc", EntryPoint = "write", SetLastError = true)]
        private static partial nint Appended(SafeFileHandle handle, ReadOnlySpan<byte> buffer, nuint count);
    }
}

internal sealed class LogFilterReloader : IOptionsChangeTokenSource<LoggerFilterOptions>, IDisposable {
    private readonly Lock _gate = new();
    private readonly Option<IDisposable> _subscription;
    private Option<CancellationTokenSource> _source = new CancellationTokenSource();

    internal LogFilterReloader(IOptionsMonitor<LogSettings> settings) => _subscription = Optional(settings.OnChange(_ => Reload()));

    public string? Name => Options.DefaultName;

    public IChangeToken GetChangeToken() {
        lock (_gate)
            return new CancellationChangeToken(_source.Map(static held => held.Token).IfNone(CancellationToken.None));
    }

    public void Dispose() {
        _subscription.Iter(static held => held.Dispose());
        Option<CancellationTokenSource> released;
        lock (_gate)
            (released, _source) = (_source, None);
        released.Iter(static held => held.Dispose());
    }

    private void Reload() {
        Option<CancellationTokenSource> previous;
        lock (_gate)
            (previous, _source) = (_source, _source.Map(static _ => new CancellationTokenSource()));
        previous.Iter(static held => {
            held.Cancel();
            held.Dispose();
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class JsonLinesLoggerExtensions {
    extension(ILoggingBuilder builder) {
        public ILoggingBuilder AddJsonLines(IConfiguration settings, string name, Option<string> version, Seq<string> roots, Option<LogLevel> mirror = default) {
            builder.Services.AddOptions<LoggerFilterOptions>().Configure<IOptionsMonitor<LogSettings>>(static (options, monitor) => {
                options.MinLevel = LogLevel.Warning;
                monitor.CurrentValue.Rules.Iter(options.Rules.Add);
            });
            builder.Services
                .AddSingleton<IOptionsFactory<LogSettings>>(_ => new LogSettingsFactory(settings, name, roots))
                .AddSingleton<IOptionsChangeTokenSource<LogSettings>>(new ConfigurationChangeTokenSource<LogSettings>(settings))
                .AddSingleton<IOptionsChangeTokenSource<LoggerFilterOptions>>(static services => new LogFilterReloader(services.GetRequiredService<IOptionsMonitor<LogSettings>>()))
                .TryAddEnumerable(ServiceDescriptor.Singleton<ILoggerProvider, JsonLinesLoggerProvider>(services => new JsonLinesLoggerProvider(
                    services.GetRequiredService<IOptionsMonitor<LogSettings>>(), toSeq(services.GetServices<SettingRejection>()), name, version, mirror)));
            return builder;
        }
    }
}
