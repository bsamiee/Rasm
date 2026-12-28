using System.Diagnostics;
using System.Globalization;
using Grasshopper2.Diagnostics;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.Grasshopper.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class GrasshopperLogger(string categoryName = "") : ILogger {
    private readonly LoggerExternalScopeProvider _scopes = new();

    public IDisposable BeginScope<TState>(TState state) where TState : notnull => _scopes.Push(state);

    public bool IsEnabled(LogLevel logLevel) => (logLevel.HostLevel & (Level)Logger.Density) is not Level.None;

    public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter)
        => _ = Conversions.Present(IsEnabled(logLevel), logLevel).Iter(severity => {
            string rendered = ErrorDiagnostics.Stated(state, exception).IfNone(() => formatter(state, exception));
            string message = string.IsNullOrWhiteSpace(categoryName) ? rendered : $"[{categoryName}] {rendered}";
            ImmutableArray<string>.Builder scopes = ImmutableArray.CreateBuilder<string>();
            _scopes.ForEachScope(static (scope, held) => {
                if (Convert.ToString(scope, CultureInfo.InvariantCulture) is { Length: > 0 } name)
                    held.Add(name);
            }, scopes);
            ActivityTagsCollection tags = new() { ["gh2.log.category"] = categoryName, ["gh2.log.level"] = severity.HostLevel.ToString() };
            if (eventId.Id is not 0)
                tags["gh2.log.event_id"] = eventId.Id;
            if (eventId.Name is { Length: > 0 } eventName)
                tags["gh2.log.event_name"] = eventName;
            if (scopes.Count > 0)
                tags["gh2.log.scopes"] = scopes.ToArray();
            _ = Optional(exception).Match(
                Some: failure => {
                    Logger.Add(failure, message);
                    tags["exception.type"] = failure.GetType().FullName;
                    tags["exception.message"] = failure.Message;
                    _ = Activity.Current?.AddEvent(new ActivityEvent(message, tags: tags));
                    _ = Error.New(failure).Report(Activity.Current, logger: null, _ => tags, message);
                },
                None: () => {
                    Logger.Add(severity.HostLevel, message);
                    GrasshopperLog.Recorded(Activity.Current, severity.HostLevel, message, tags);
                });
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GrasshopperLog {

    // --- [LEVELS]

    extension(LogLevel level) {
        public Level HostLevel => level switch {
            LogLevel.Trace or LogLevel.Debug or LogLevel.Information => Level.Info,
            LogLevel.Warning => Level.Warning,
            LogLevel.Error => Level.Error,
            LogLevel.Critical => Level.Exception,
            LogLevel.None => Level.None,
        };
    }

    extension(Level level) {
        public LogLevel Severity => level switch {
            Level.None => LogLevel.None,
            _ when level.HasFlag(Level.Exception) => LogLevel.Critical,
            _ when level.HasFlag(Level.Error) => LogLevel.Error,
            _ when level.HasFlag(Level.Warning) => LogLevel.Warning,
            _ => LogLevel.Information,
        };
    }

    // --- [ENTRIES]

    public static IO<Seq<Entry>> Read(FilePath logFile)
        => IO.lift(() => Try.lift(() => toSeq(Logger.Diagnostics(File.ReadAllBytes(logFile.To()))).Strict()).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, logFile, inner: error)));

    extension(Seq<Entry> entries) {
        public IO<Unit> ForwardTo(ILogger logger)
            => IO.lift(() => entries.Filter(entry => entry.Kind.Severity is not LogLevel.None && logger.IsEnabled(entry.Kind.Severity))
                .Iter(entry => logger.Log(entry.Kind.Severity, default, entry.Message, exception: null, static (text, _) => text)));

        public IO<Unit> Publish(FilePath html)
            => FilePublication.WritePath(html, staged => IO.lift(() => Fault.Unless(Logger.DumpDiagnosticsToFile(staged.To(), entries), RhinoReason.Unwritable, html)));
    }

    extension(Entry entry) {
        public Unit Record(Activity activity) {
            DateTimeOffset stamp = entry.TimeStamp.Kind is DateTimeKind.Unspecified ? new(entry.TimeStamp, TimeSpan.Zero) : new(entry.TimeStamp);
            return Recorded(activity, entry.Kind, entry.Message, new() {
                ["gh2.log.level"] = entry.Kind.ToString(),
                ["gh2.log.timestamp"] = stamp.ToString("O", CultureInfo.InvariantCulture),
            }, stamp);
        }
    }

    internal static Unit Recorded(Activity? activity, Level level, string message, ActivityTagsCollection tags, DateTimeOffset stamp = default) {
        _ = activity?.AddEvent(new ActivityEvent(message, stamp, tags));
        _ = (level.Severity is LogLevel.Error or LogLevel.Critical ? activity : null)?.SetStatus(ActivityStatusCode.Error, message);
        return unit;
    }

    // --- [TIMING]

    extension<T>(IO<T> body) {
        public IO<(T Value, NodaTime.Duration Elapsed)> Timed(string name, Option<NodaTime.Duration> threshold = default, ActivitySource? source = null)
            => (from metric in Scopes.Acquired(IO.lift(() => threshold.Match(
                    Some: least => Logger.MeasureSpan(least.ToTimeSpan(), name),
                    None: () => Logger.MeasureSpan(name))))
                from value in body.InSpan(() => source?.StartActivity(name),
                    complete: (active, _) => active.SetTag("gh2.span.elapsed_ms", metric.Elapsed.TotalMilliseconds))
                select (value, metric.Elapsed.ToDuration())).Bracket();
    }
}
