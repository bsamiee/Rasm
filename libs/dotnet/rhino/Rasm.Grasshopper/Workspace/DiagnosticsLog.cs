using System.Diagnostics;
using System.Globalization;
using Grasshopper2.Diagnostics;
using Rasm.Storage.Files;
using Rasm.Grasshopper.Persistence;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Workspace;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class GrasshopperLogger(string categoryName) : ILogger {
    private readonly LoggerExternalScopeProvider _scopes = new();

    public IDisposable BeginScope<TState>(TState state) where TState : notnull => _scopes.Push(state);

    public bool IsEnabled(LogLevel logLevel) => (DiagnosticsLog.ToGrasshopperLevel(logLevel) & (Level)Logger.Density) is not Level.None;

    public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter)
        => _ = Conversions.Present(IsEnabled(logLevel), logLevel).Iter(severity => {
            string rendered = ErrorDiagnostics.Stated(state, exception).IfNone(() => formatter(state, exception));
            string message = string.IsNullOrWhiteSpace(categoryName) ? rendered : $"[{categoryName}] {rendered}";
            ImmutableArray<string>.Builder scopes = ImmutableArray.CreateBuilder<string>();
            _scopes.ForEachScope(static (scope, held) => {
                if (scope?.ToString() is { Length: > 0 } name) {
                    held.Add(name);
                }
            }, scopes);
            ActivityTagsCollection tags = new() { ["gh2.log.category"] = categoryName };
            if (eventId.Id is not 0) {
                tags["gh2.log.event_id"] = eventId.Id;
            }
            if (eventId.Name is { Length: > 0 } eventName) {
                tags["gh2.log.event_name"] = eventName;
            }
            if (scopes.Count > 0) {
                tags["gh2.log.scopes"] = scopes.ToArray();
            }
            DiagnosticsLog.Publish(DiagnosticsLog.ToGrasshopperLevel(severity), message, exception, Activity.Current, logger: null, tags);
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DiagnosticsLog {

    // --- [LEVELS]

    public static Level ToGrasshopperLevel(LogLevel logLevel)
        => logLevel switch {
            LogLevel.Trace or LogLevel.Debug or LogLevel.Information => Level.Info,
            LogLevel.Warning => Level.Warning,
            LogLevel.Error => Level.Error,
            LogLevel.Critical => Level.Exception,
            LogLevel.None => Level.None,
        };

    public static LogLevel ToLogLevel(Level level)
        => level switch {
            Level.None => LogLevel.None,
            _ when level.HasFlag(Level.Exception) => LogLevel.Critical,
            _ when level.HasFlag(Level.Error) => LogLevel.Error,
            _ when level.HasFlag(Level.Warning) => LogLevel.Warning,
            _ => LogLevel.Information,
        };

    // --- [BRIDGING]

    public static ILogger CreateLogger(string categoryName = "") => new GrasshopperLogger(categoryName);

    public static IO<Unit> Add(Level level, string message, Option<ILogger> logger = default, Option<Activity> activity = default)
        => IO.lift(() => Publish(level, message, exception: null, activity.ValueUnsafe() ?? Activity.Current, logger.ValueUnsafe(), []));

    public static IO<Unit> AddException(Exception exception, Option<string> context = default, Option<ILogger> logger = default, Option<Activity> activity = default)
        => IO.lift(() => Publish(Level.Exception, context.IfNone(exception.Message), exception,
            activity.ValueUnsafe() ?? Activity.Current, logger.ValueUnsafe(), []));

    internal static void Publish(Level level, string message, Exception? exception, Activity? span, ILogger? logger, ActivityTagsCollection tags) {
        ILogger? sink = logger is GrasshopperLogger ? null : logger;
        tags["gh2.log.level"] = level.ToString();
        _ = Optional(exception).Match(
            Some: failure => {
                Logger.Add(failure, message);
                tags["exception.type"] = failure.GetType().FullName;
                tags["exception.message"] = failure.Message;
                _ = span?.AddEvent(new ActivityEvent(message, tags: tags));
                _ = Error.New(failure).Report(span, sink, _ => tags, message);
            },
            None: () => {
                Logger.Add(level, message);
                Forward(sink, level, message);
                Record(span, level, message, tags);
            });
    }

    public static IO<Unit> ForwardTo(ILogger logger, Seq<Entry> entries)
        => IO.lift(() => entries.Iter(entry => Forward(logger, entry.Kind, entry.Message ?? entry.Kind.ToString())));

    private static void Forward(ILogger? logger, Level level, string message) {
        LogLevel severity = ToLogLevel(level);
        _ = Optional(logger).Filter(target => severity is not LogLevel.None && target.IsEnabled(severity))
            .Iter(target => target.Log(severity, default, message, exception: null, static (text, _) => text));
    }

    public static void RecordOnActivity(Activity activity, Entry entry) {
        DateTimeOffset stamp = entry.TimeStamp.Kind is DateTimeKind.Unspecified ? new(entry.TimeStamp, TimeSpan.Zero) : new(entry.TimeStamp);
        Record(activity, entry.Kind, entry.Message ?? entry.Kind.ToString(), new() {
            ["gh2.log.level"] = entry.Kind.ToString(),
            ["gh2.log.timestamp"] = stamp.ToString("O", CultureInfo.InvariantCulture),
        }, stamp);
    }

    private static void Record(Activity? activity, Level level, string message, ActivityTagsCollection tags, DateTimeOffset stamp = default) {
        _ = activity?.AddEvent(new ActivityEvent(message, stamp, tags));
        _ = (ToLogLevel(level) is LogLevel.Error or LogLevel.Critical ? activity : null)?.SetStatus(ActivityStatusCode.Error, message);
    }

    // --- [TIMING]

    public static IO<T> MeasureSpan<T>(
        string name,
        IO<T> body,
        Option<TimeSpan> threshold = default,
        Option<ActivitySource> activitySource = default)
        => MeasureSpanWithElapsed(name, body, threshold, activitySource).Map(static measured => measured.Value);

    public static IO<(T Value, TimeSpan Elapsed)> MeasureSpanWithElapsed<T>(
        string name,
        IO<T> body,
        Option<TimeSpan> threshold = default,
        Option<ActivitySource> activitySource = default)
        => (from metric in Scopes.Acquired(IO.lift(() => threshold.Match(
                Some: min => Logger.MeasureSpan(min, name),
                None: () => Logger.MeasureSpan(name))))
            from value in body.InSpan(() => activitySource.Bind(source => Optional(source.StartActivity(name))).ValueUnsafe(),
                complete: (active, _) => active.SetTag("gh2.span.elapsed_ms", metric.Elapsed.TotalMilliseconds))
            select (value, metric.Elapsed)).Bracket();

    // --- [DIAGNOSTICS]

    public static IO<Density> Density() => IO.lift(static () => Logger.Density);

    public static IO<Unit> SetDensity(Density density) => IO.lift(() => { Logger.Density = density; });

    public static IO<int> Count() => IO.lift(static () => Logger.Count);

    public static IO<Unit> Clear() => IO.lift(Logger.Clear);

    public static IO<Unit> LogCurrentState() => IO.lift(Logger.LogCurrentState);

    public static IO<int> DeleteOldLogFiles(Option<TimeSpan> retirementAge = default)
        => IO.lift(() => retirementAge.Match(
            Some: static age => Logger.DeleteOldLogFiles(age),
            None: static () => Logger.DeleteOldLogFiles()));

    public static IO<Seq<Entry>> ReadDiagnostics()
        => IO.lift(static () => toSeq(Logger.Diagnostics()).Strict());

    public static IO<Seq<Entry>> ReadDiagnostics(FilePath logFile)
        => IO.lift(() => Try.lift(() => toSeq(Logger.Diagnostics(logFile.To())).Strict()).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, logFile, inner: error)));

    public static IO<Seq<Entry>> ReadDiagnostics(ReadOnlyMemory<byte> bytes)
        => IO.lift(() => Try.lift(() => toSeq(Logger.Diagnostics(bytes.ToArray())).Strict()).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, typeof(Entry), inner: error)));

    public static IO<Unit> DumpDiagnosticsToFile(FilePath path, Option<Seq<Entry>> entries = default)
        => ArchiveFiles.Staged(path.Folder, FileExtension.Create(".html"), staged => Dump(staged, entries) >> FilePublication.Publish(staged, path));

    public static IO<string> BuildDiagnosticsHtml(Option<Seq<Entry>> entries = default)
        => IO.lift(static () => FolderPath.From(Path.GetTempPath())).Bind(folder =>
            ArchiveFiles.Staged(folder, FileExtension.Create(".html"), staged =>
                Dump(staged, entries) >> IO.liftAsync(env => File.ReadAllTextAsync(staged.To(), env.Token))));

    public static IO<Option<FilePath>> ShowDiagnosticsInBrowser(Option<Seq<Entry>> entries = default)
        => IO.lift(() => Optional(Logger.ShowDiagnosticsInBrowser(ResolveEntries(entries)))
            .Bind(static path => FilePath.From(path).ToOption())).OnMainThread;

    private static Seq<Entry> ResolveEntries(Option<Seq<Entry>> entries)
        => entries.IfNone(static () => toSeq(Logger.Diagnostics()).Strict());

    private static IO<Unit> Dump(FilePath path, Option<Seq<Entry>> entries)
        => IO.lift(() => Fault.Unless(Logger.DumpDiagnosticsToFile(path.To(), ResolveEntries(entries)), RhinoReason.Unwritable, path));
}
