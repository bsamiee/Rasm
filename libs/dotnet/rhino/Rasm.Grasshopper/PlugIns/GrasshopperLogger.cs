using System.Diagnostics;
using System.Globalization;
using Grasshopper2.Diagnostics;
using Rasm.RhinoCommon;
using Rasm.Storage.Files;

namespace Rasm.Grasshopper.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class GrasshopperLogger(string categoryName = "") : ILogger {
    private readonly LoggerExternalScopeProvider _scopes = new();

    public IDisposable BeginScope<TState>(TState state) where TState : notnull => _scopes.Push(state);

    private static Option<Level> Enabled(Level level) => Conversions.Present((level & (Level)Logger.Density) is not Level.None, level);

    public bool IsEnabled(LogLevel logLevel) => Enabled(logLevel.HostLevel).IsSome;

    public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter)
        => _ = Enabled(logLevel.HostLevel).Iter(level => {
            string rendered = ErrorDiagnostics.Stated(state, exception).IfNone(() => formatter(state, exception));
            string message = string.IsNullOrWhiteSpace(categoryName) ? rendered : $"[{categoryName}] {rendered}";
            _ = Optional(exception).Match(failure => Logger.Add(failure, message), () => Logger.Add(level, message));
            _ = Optional(Activity.Current).Iter(activity => {
                ImmutableArray<string>.Builder scopes = ImmutableArray.CreateBuilder<string>();
                _scopes.ForEachScope(static (scope, held) => _ = Conversions.Present(Convert.ToString(scope, CultureInfo.InvariantCulture)).Iter(held.Add), scopes);
                ActivityTagsCollection tags = new() {
                    ["gh2.log.category"] = categoryName,
                    ["gh2.log.level"] = level.ToString(),
                    ["gh2.log.event_id"] = eventId.Id is 0 ? null : eventId.Id,
                    ["gh2.log.event_name"] = eventId.Name is { Length: > 0 } name ? name : null,
                    ["gh2.log.scopes"] = scopes.Count > 0 ? scopes.ToArray() : null,
                    ["exception.type"] = exception?.GetType().FullName,
                    ["exception.message"] = exception?.Message,
                };
                _ = exception is null ? GrasshopperLog.Recorded(activity, level, message, tags)
                    : Error.New(exception).Report(activity.AddEvent(new ActivityEvent(message, tags: tags)), logger: null, _ => tags, message);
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
            => IO.lift(() => entries.Map(static entry => (entry.Kind.Severity, entry.Message))
                .Filter(entry => entry.Severity is not LogLevel.None && logger.IsEnabled(entry.Severity))
                .Iter(entry => logger.Log(entry.Severity, default, entry.Message, exception: null, static (text, _) => text)));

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

    internal static Unit Recorded(Activity activity, Level level, string message, ActivityTagsCollection tags, DateTimeOffset stamp = default) {
        _ = activity.AddEvent(new ActivityEvent(message, stamp, tags));
        _ = (level.Severity is LogLevel.Error or LogLevel.Critical ? activity : null)?.SetStatus(ActivityStatusCode.Error, message);
        return unit;
    }

    // --- [SPANS]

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
