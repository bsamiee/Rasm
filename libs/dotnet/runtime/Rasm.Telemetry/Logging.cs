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

public sealed record SettingRejection(string Setting, string Value, string Accepted);

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class LogTargetKind {
    public static readonly LogTargetKind File = new("file");
    public static readonly LogTargetKind StandardError = new("stderr");
}

[RegularUnion]
public abstract partial record LogDestination {
    public sealed record File(string Path, long ArchiveAboveSize, FileArchivePeriod ArchiveEvery, int MaxArchiveFiles) : LogDestination;
    public sealed record StandardError : LogDestination;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed partial class DarwinFileTarget : AtomicFileTarget {
    protected override Stream CreateFileStream(string filePath, int bufferSize)
        => OperatingSystem.IsMacOS() && ConcurrentWrites && KeepFileOpen && !ReplaceFileContentsOnEachWrite
            ? AppendStream.At(filePath)
            : base.CreateFileStream(filePath, bufferSize);

    private sealed partial class AppendStream : FileStream {
        private const int WriteOnly = 1;
        private const int Append = 1 << 3;
        private const int CloseOnExec = 1 << 24;
        private const int Interrupted = 4;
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

        public override void Write(ReadOnlySpan<byte> buffer) {
            fixed (byte* bytes = buffer) {
                (SafeFileHandle Handle, nint At, nuint Length) request = (_handle, (nint)bytes, (nuint)buffer.Length);
                (nint written, int error) = Attempt(request) switch {
                    { Error: Interrupted } => LanguageExt.List.unfold(request, static current => Some((Attempt(current), current)))
                        .First(static result => result.Error != Interrupted),
                    var first => first,
                };
                _ = (error, written == buffer.Length) switch {
                    (0, true) => unit,
                    (0, false) => throw new IOException("The log record could not be appended in full"),
                    (var status, _) => throw new IOException(Marshal.GetPInvokeErrorMessage(status)),
                };
            }
        }

        private static (nint Written, int Error) Attempt((SafeFileHandle Handle, nint At, nuint Length) request) {
            nint written = Appended(request.Handle, request.At, request.Length);
            return (written, written < 0 ? Marshal.GetLastPInvokeError() : 0);
        }

        [LibraryImport("libc", EntryPoint = "open", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
        private static partial int Open(string path, int flags);

        [LibraryImport("libc", EntryPoint = "write", SetLastError = true)]
        private static partial nint Appended(SafeFileHandle handle, nint buffer, nuint count);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class LogSettings {
    private static readonly FrozenDictionary<string, FileArchivePeriod> s_periods =
        Enum.GetValues<FileArchivePeriod>().ToFrozenDictionary(static period => period.ToString(), StringComparer.OrdinalIgnoreCase);

    private static readonly string s_periodNames = string.Join(", ", s_periods.Keys);

    private static readonly FrozenDictionary<string, LogLevel> s_levels = Enum.GetValues<LogLevel>().Select(static level => (Name: level.ToString(), Value: level))
        .Concat(NLog.LogLevel.AllLevels.Select(static level => (level.Name, Value: (LogLevel)level.Ordinal)))
        .DistinctBy(static level => level.Name, StringComparer.OrdinalIgnoreCase)
        .ToFrozenDictionary(static level => level.Name, static level => level.Value, StringComparer.OrdinalIgnoreCase);

    private static readonly string s_levelNames = string.Join(", ", s_levels.Keys);

    private static readonly string s_targetNames = string.Join(", ", LogTargetKind.Items.Select(static item => item.Key));

    public static (LogDestination Destination, Seq<LoggerFilterRule> Rules, Seq<SettingRejection> Rejected) Read(IConfiguration settings, string name, Seq<string> roots) {
        const string Filter = "LOG_FILTER";
        (string directory, Seq<SettingRejection> folders) = UserFolder.Read(settings, name);
        (long size, Option<SettingRejection> sizeError) = Setting("LOG_SIZE", 8L << 20, "a positive byte count", Positive<long>);
        (int files, Option<SettingRejection> filesError) = Setting("LOG_FILES", 7, "a positive file count", Positive<int>);
        (FileArchivePeriod age, Option<SettingRejection> ageError) = Setting(
            "LOG_AGE", FileArchivePeriod.Day, s_periodNames, static text => s_periods.TryGetValue(text, out FileArchivePeriod period) ? period : None);
        (LogLevel level, Option<SettingRejection> levelError) = Setting(
            "LOG_LEVEL", LogLevel.Information, s_levelNames, static text => s_levels.TryGetValue(text, out LogLevel least) ? least : None);
        (LogTargetKind kind, Option<SettingRejection> targetError) = Setting(
            "LOG_TARGET", LogTargetKind.File, s_targetNames, static text => LogTargetKind.TryGet(text, out LogTargetKind? found) ? Some(found) : None);
        LogDestination destination = kind.Switch<(string Directory, string Name, long Size, FileArchivePeriod Age, int Files), LogDestination>(
            (directory, name, size, age, files),
            file: static state => new LogDestination.File(Path.Join(state.Directory, $"{state.Name}.log"), state.Size, state.Age, state.Files - 1),
            standardError: static _ => new LogDestination.StandardError());
        Seq<(string Text, Option<LoggerFilterRule> Rule)> filters = Optional(settings[Filter]).ToSeq()
            .Bind(static text => toSeq(text.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries)))
            .Map(static text => (text, Parse(text))).Strict();
        Seq<SettingRejection> rejected = folders + Seq(targetError, sizeError, ageError, filesError, levelError).Somes()
            + filters.Filter(static pair => pair.Rule.IsNone).Map(static pair => new SettingRejection(Filter, pair.Text, $"scope=level pairs with level {s_levelNames}"));
        return (
            destination,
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
            ImmutableDictionary<string, object> resourceAttributes = detected.Attributes.Aggregate(
                ImmutableDictionary<string, object>.Empty.WithComparers(StringComparer.Ordinal),
                static (map, entry) => map.SetItem(entry.Key, entry.Value));
            Layout attributes = Layout.FromLiteral(JsonSerializer.Serialize(resourceAttributes));
            Atom<(ImmutableHashSet<SettingRejection> Seen, Seq<SettingRejection> Fresh)> reported = Atom((ImmutableHashSet<SettingRejection>.Empty, Seq<SettingRejection>()));
            builder.Services.AddRedaction();
            builder.Services
                .AddProcessLogEnricher()
                .AddSingleton(static _ => new NLog.LogFactory())
                .AddSingleton<IOptionsChangeTokenSource<LoggerFilterOptions>>(new ConfigurationChangeTokenSource<LoggerFilterOptions>(settings))
                .AddOptions<LoggerFilterOptions>()
                .Configure<NLog.LogFactory, IEnumerable<SettingRejection>>((filters, factory, startup) => {
                    (LogDestination destination, Seq<LoggerFilterRule> rules, Seq<SettingRejection> rejections) = LogSettings.Read(settings, name, roots);
                    filters.MinLevel = LogLevel.Warning;
                    rules.Iter(filters.Rules.Add);
                    LoggingConfiguration configuration = new(factory);
                    Target target = destination.Switch<Layout, Target>(
                        Record(attributes),
                        file: static (layout, file) => new DarwinFileTarget {
                            FileName = Layout.FromLiteral(file.Path),
                            ArchiveAboveSize = file.ArchiveAboveSize,
                            ArchiveEvery = file.ArchiveEvery,
                            MaxArchiveFiles = file.MaxArchiveFiles,
                            Layout = layout,
                        },
                        standardError: static (layout, _) => new ConsoleTarget { StdErr = true, Layout = layout });
                    configuration.AddRuleForAllLevels(target);
                    _ = mirror.Filter(least => least is not LogLevel.None && destination.Map(file: true, standardError: false)).Iter(least =>
                        configuration.AddRule(NLog.LogLevel.FromOrdinal((int)least), NLog.LogLevel.Fatal,
                            new ConsoleTarget { StdErr = true, Layout = "${message}${onexception:inner=\\: ${exception:format=Message}}" }));
                    configure?.Invoke(configuration);
                    factory.Configuration = configuration;
                    Seq<SettingRejection> asked = (rejections + toSeq(startup)).Distinct().Strict();
                    _ = reported.Swap(state => (state.Seen.Union(asked), asked.Filter(item => !state.Seen.Contains(item)).Strict())).Fresh
                        .Iter(rejection => factory.GetLogger(nameof(LogSettings)).Warn(
                            "Setting refused, default stands: {variable}={value}, accepts {accepted}", rejection.Setting, rejection.Value, rejection.Accepted));
                });
            ILoggingBuilder logging = builder.EnableEnrichment().EnableRedaction().AddNLog(
                new NLogProviderOptions { CaptureEventId = EventIdCaptureType.None, RemoveLoggerFactoryFilter = false, ShutdownOnDispose = true },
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
                    Layout<string>.FromMethod(
                        static entry => entry.Level.Ordinal switch {
                            0 => "1",
                            1 => "5",
                            2 => "9",
                            3 => "13",
                            4 => "17",
                            5 => "21",
                            _ => (entry.Level.Ordinal * 4 + 1).ToString(CultureInfo.InvariantCulture),
                        },
                        LayoutRenderOptions.ThreadAgnostic),
                    encode: false),
                new JsonAttribute("body", "${message:raw=true}"),
                new JsonAttribute("scope", "${logger}"),
                Span("trace_id", static activity => activity.TraceId.ToHexString()),
                Span("span_id", static activity => activity.SpanId.ToHexString()),
                Span("trace_flags", static activity => activity.ActivityTraceFlags switch {
                    ActivityTraceFlags.None => "00",
                    ActivityTraceFlags.Recorded => "01",
                    var flags => ((byte)flags).ToString("x2", CultureInfo.InvariantCulture),
                }),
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
