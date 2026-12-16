using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text.Json;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Options;
using Microsoft.Win32.SafeHandles;
using NLog.Config;
using NLog.Extensions.Logging;
using NLog.Layouts;
using NLog.Targets;
using OpenTelemetry.Resources;

namespace Rasm.Telemetry;

// --- [ERRORS] --------------------------------------------------------------------------

internal sealed record SettingRejection(string Setting, string Value, string Accepted);

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed partial class DarwinFileTarget : AtomicFileTarget {
    protected override Stream CreateFileStream(string filePath, int bufferSize)
        => OperatingSystem.IsMacOS() && ConcurrentWrites && KeepFileOpen && !ReplaceFileContentsOnEachWrite
            ? AppendStream.At(filePath)
            : base.CreateFileStream(filePath, bufferSize);

    private sealed partial class AppendStream : FileStream {
        private readonly SafeFileHandle _handle;

        private AppendStream(SafeFileHandle handle) : base(handle, FileAccess.Write, bufferSize: 1) => _handle = handle;

        public static AppendStream At(string path) {
            using SafeFileHandle created = File.OpenHandle(path, FileMode.OpenOrCreate, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete);
            return Open(path, WriteOnly | Append | CloseOnExec) switch {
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

        private const int WriteOnly = 1;
        private const int Append = 1 << 3;
        private const int CloseOnExec = 1 << 24;

        [LibraryImport("libc", EntryPoint = "open", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
        private static partial int Open(string path, int flags);

        [LibraryImport("libc", EntryPoint = "write", SetLastError = true)]
        private static partial nint Appended(SafeFileHandle handle, ReadOnlySpan<byte> buffer, nuint count);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LogSettings {
    private static readonly FrozenDictionary<string, FileArchivePeriod> s_periods =
        Enum.GetValues<FileArchivePeriod>().ToFrozenDictionary(static period => period.ToString(), StringComparer.OrdinalIgnoreCase);

    private static readonly FrozenDictionary<string, LogLevel> s_levels = Enum.GetValues<LogLevel>().Select(static level => (Name: level.ToString(), Value: level))
        .Concat(NLog.LogLevel.AllLevels.Select(static level => (level.Name, Value: (LogLevel)level.Ordinal)))
        .DistinctBy(static level => level.Name, StringComparer.OrdinalIgnoreCase)
        .ToFrozenDictionary(static level => level.Name, static level => level.Value, StringComparer.OrdinalIgnoreCase);

    private static readonly string s_levelNames = string.Join(", ", s_levels.Keys);

    internal static (Func<Layout, Target> Open, Seq<LoggerFilterRule> Rules, Seq<SettingRejection> Rejected) Read(IConfiguration settings, string name, Seq<string> roots) {
        const string Filter = "LOG_FILTER";
        (string directory, Seq<SettingRejection> folders) = UserFolder.Read(settings, name);
        (long size, Option<SettingRejection> sizeError) = Setting("LOG_SIZE", 8L << 20, "a positive byte count", Positive<long>);
        (int files, Option<SettingRejection> filesError) = Setting("LOG_FILES", 7, "a positive file count", Positive<int>);
        (FileArchivePeriod age, Option<SettingRejection> ageError) = Setting(
            "LOG_AGE", FileArchivePeriod.Day, string.Join(", ", s_periods.Keys), static text => s_periods.TryGetValue(text, out FileArchivePeriod period) ? period : None);
        (LogLevel level, Option<SettingRejection> levelError) = Setting(
            "LOG_LEVEL", LogLevel.Information, s_levelNames, static text => s_levels.TryGetValue(text, out LogLevel least) ? least : None);
        Func<Layout, Target> file = layout => new DarwinFileTarget {
            FileName = Layout.FromLiteral(Path.Join(directory, $"{name}.log")),
            ArchiveAboveSize = size,
            ArchiveEvery = age,
            MaxArchiveFiles = files - 1,
            Layout = layout,
        };
        Dictionary<string, Func<Layout, Target>> targets = new(StringComparer.OrdinalIgnoreCase) {
            ["file"] = file,
            ["stderr"] = static layout => new ConsoleTarget { StdErr = true, Layout = layout },
        };
        (Func<Layout, Target> target, Option<SettingRejection> targetError) = Setting(
            "LOG_TARGET", file, string.Join(", ", targets.Keys), text => Optional(targets.GetValueOrDefault(text)));
        Seq<(string Text, Option<LoggerFilterRule> Rule)> filters = Optional(settings[Filter]).ToSeq()
            .Bind(static text => toSeq(text.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries)))
            .Map(static text => (text, Parse(text))).Strict();
        Seq<SettingRejection> rejected = folders + Seq(targetError, sizeError, ageError, filesError, levelError).Somes()
            + filters.Filter(static pair => pair.Rule.IsNone).Map(static pair => new SettingRejection(Filter, pair.Text, $"scope=level pairs with level {s_levelNames}"));
        return (
            target,
            roots.Map(root => new LoggerFilterRule(providerName: null, root, level, filter: null)) + filters.Choose(static pair => pair.Rule),
            rejected.Map(rejection => rejection with { Setting = ProcessEnvironment.Key(Some(name), rejection.Setting) }));

        (T Value, Option<SettingRejection> Rejected) Setting<T>(string key, T fallback, string accepted, Func<string, Option<T>> parse)
            => settings[key] is { } text
                ? parse(text).Match<(T, Option<SettingRejection>)>(Some: static value => (value, None), None: () => (fallback, new SettingRejection(key, text, accepted)))
                : (fallback, None);

        static Option<T> Positive<T>(string text) where T : struct, System.Numerics.IBinaryInteger<T>
            => T.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out T value) && value > T.Zero ? value : None;

        static Option<LoggerFilterRule> Parse(string text)
            => text.Split('=', StringSplitOptions.TrimEntries) is [var scope, var value]
                && scope.AsSpan().Count('*') <= 1 && s_levels.TryGetValue(value, out LogLevel least)
                ? new LoggerFilterRule(providerName: null, scope, least, filter: null)
                : None;
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class Logging {
    extension(ILoggingBuilder builder) {
        public ILoggingBuilder AddJsonLines(
            IConfiguration settings, string name, Seq<string> roots, Resource? resource = null, Option<LogLevel> mirror = default, Action<LoggingConfiguration>? configure = null) {
            Resource detected = resource ?? ResourceBuilder.CreateEmpty().AddService(name).AddProcessDetector().Build();
            Layout attributes = Layout.FromLiteral(JsonSerializer.Serialize(detected.Attributes.ToDictionary(StringComparer.Ordinal)));
            Atom<(ImmutableHashSet<SettingRejection> Seen, Seq<SettingRejection> Fresh)> reported = Atom((ImmutableHashSet<SettingRejection>.Empty, Seq<SettingRejection>()));
            builder.Services.AddRedaction();
            builder.Services
                .AddProcessLogEnricher()
                .AddSingleton(static _ => new NLog.LogFactory())
                .AddSingleton<IOptionsChangeTokenSource<LoggerFilterOptions>>(new ConfigurationChangeTokenSource<LoggerFilterOptions>(settings))
                .AddOptions<LoggerFilterOptions>()
                .Configure<NLog.LogFactory, IEnumerable<SettingRejection>>((filters, factory, startup) => {
                    (Func<Layout, Target> open, Seq<LoggerFilterRule> rules, Seq<SettingRejection> rejections) = LogSettings.Read(settings, name, roots);
                    filters.MinLevel = LogLevel.Warning;
                    rules.Iter(filters.Rules.Add);
                    LoggingConfiguration configuration = new(factory);
                    Target target = open(Record(attributes));
                    configuration.AddRuleForAllLevels(target);
                    mirror.Filter(least => least is not LogLevel.None && target is FileTarget).Iter(least =>
                        configuration.AddRule(NLog.LogLevel.FromOrdinal((int)least), NLog.LogLevel.Fatal,
                            new ConsoleTarget { StdErr = true, Layout = "${message}${onexception:inner=\\: ${exception:format=Message}}" }));
                    configure?.Invoke(configuration);
                    factory.Configuration = configuration;
                    Seq<SettingRejection> asked = (rejections + toSeq(startup)).Distinct().Strict();
                    reported.Swap(state => (state.Seen.Union(asked), asked.Filter(item => !state.Seen.Contains(item)).Strict())).Fresh
                        .Iter(rejection => factory.GetLogger(nameof(LogSettings)).Warn(
                            "Setting refused, default stands: {variable}={value}, accepts {accepted}", rejection.Setting, rejection.Value, rejection.Accepted));
                });
            ILoggingBuilder logging = builder.EnableEnrichment().EnableRedaction().AddNLog(
                new NLogProviderOptions { CaptureEventId = EventIdCaptureType.None, RemoveLoggerFactoryFilter = false },
                static services => services.GetRequiredService<NLog.LogFactory>());
            return settings.GetSection("RandomProbabilisticSampler").Exists() ? logging.AddRandomProbabilisticSampler(settings) : logging;
        }
    }

    // --- [RECORDS]

    private static JsonLayout Record(Layout resource)
        => new() {
            Attributes = {
                new JsonAttribute("timestamp", "${date:universalTime=true:format=yyyy-MM-ddTHH\\:mm\\:ss.ffffffZ}"),
                new JsonAttribute("severity_text", "${level:uppercase=true}"),
                new JsonAttribute("severity_number",
                    Layout<string>.FromMethod(static entry => (entry.Level.Ordinal * 4 + 1).ToString(CultureInfo.InvariantCulture)), encode: false),
                new JsonAttribute("body", "${message:raw=true}"),
                new JsonAttribute("scope", "${logger}"),
                Span("trace_id", static activity => activity.TraceId.ToHexString()),
                Span("span_id", static activity => activity.SpanId.ToHexString()),
                Span("trace_flags", static activity => ((byte)activity.ActivityTraceFlags).ToString("x2", CultureInfo.InvariantCulture)),
                new JsonAttribute("attributes", new JsonLayout {
                    RenderEmptyObject = false,
                    IncludeEventProperties = true,
                    IncludeScopeProperties = true,
                    ExcludeProperties = { "exception.type", "exception.message", "exception.stacktrace" },
                    Attributes = {
                        new JsonAttribute("exception.type", "${exception:format=Type}"),
                        new JsonAttribute("exception.message", "${exception:format=Message}"),
                        new JsonAttribute("exception.stacktrace", "${when:when=level>=LogLevel.Error:inner=${exception:format=ToString}}"),
                    },
                }),
                new JsonAttribute("resource", resource, encode: false),
            },
        };

    private static JsonAttribute Span(string name, Func<Activity, string> read)
        => new(name, Layout<string?>.FromMethod(_ => Activity.Current is { TraceId: var trace } activity && trace != default ? read(activity) : null));
}

