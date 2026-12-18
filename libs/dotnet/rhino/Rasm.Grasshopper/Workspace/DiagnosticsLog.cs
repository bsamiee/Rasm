using System.Diagnostics;
using System.Globalization;
using Grasshopper2.Diagnostics;
using Microsoft.Extensions.Logging;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Workspace;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class GrasshopperLogger(string categoryName) : ILogger {
    public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;

    public bool IsEnabled(LogLevel logLevel)
        => logLevel is not LogLevel.None
            && (Logger.Density switch {
                Density.None => false,
                Density.Concise => logLevel is LogLevel.Error or LogLevel.Critical,
                Density.Middling => logLevel >= LogLevel.Warning,
                Density.Verbose => true,
            });

    public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter) {
        if (!IsEnabled(logLevel))
            return;

        string rendered = formatter(state, exception);
        string message = string.IsNullOrWhiteSpace(categoryName) ? rendered : $"[{categoryName}] {rendered}";
        Level level = DiagnosticsLog.ToGrasshopperLevel(logLevel);
        if (exception is not null)
            Logger.Add(exception, message);
        else if (level is not Level.None)
            Logger.Add(level, message);

        if (Activity.Current is { } current) {
            ActivityTagsCollection tags = new() {
                ["gh2.log.level"] = level.ToString(),
                ["gh2.log.category"] = categoryName,
            };
            if (eventId.Id is not 0)
                tags["gh2.log.event_id"] = eventId.Id;

            _ = current.AddEvent(new ActivityEvent(message, tags: tags));
            if (logLevel is LogLevel.Error or LogLevel.Critical)
                _ = current.SetStatus(ActivityStatusCode.Error, message);
        }
    }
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
            Level.Info or Level.Event or Level.Timer or Level.Object or Level.Command => LogLevel.Information,
            Level.Warning => LogLevel.Warning,
            Level.Error => LogLevel.Error,
            Level.Exception => LogLevel.Critical,
        };

    // --- [BRIDGING]

    public static ILogger CreateLogger(string categoryName = "") => new GrasshopperLogger(categoryName);

    public static IO<Unit> Add(Level level, string message, Option<ILogger> logger = default, Option<Activity> activity = default)
        => IO.lift(() => {
            Logger.Add(level, message);
            LogLevel mapped = ToLogLevel(level);
            logger.Iter(target => {
                if (mapped is not LogLevel.None && target.IsEnabled(mapped))
                    target.Log(mapped, default, message, exception: null, static (text, _) => text);
            });
            (activity || Optional(Activity.Current)).Iter(span => {
                _ = span.AddEvent(new ActivityEvent(message, tags: new ActivityTagsCollection { ["gh2.log.level"] = level.ToString() }));
                if (level is Level.Error or Level.Exception)
                    _ = span.SetStatus(ActivityStatusCode.Error, message);
            });
        });

    public static IO<Unit> AddException(
        Exception exception,
        Option<string> context = default,
        Option<ILogger> logger = default,
        Option<Activity> activity = default)
        => IO.lift(() => {
            _ = context.Match(
                Some: description => fun(() => { Logger.Add(exception, description); })(),
                None: () => fun(() => { Logger.Add(exception); })());
            string summary = context.IfNone(exception.Message);
            logger.Iter(target => {
                if (target.IsEnabled(LogLevel.Error))
                    target.Log(LogLevel.Error, default, summary, exception, static (text, _) => text);
            });
            (activity || Optional(Activity.Current)).Iter(span => {
                _ = span.AddEvent(new ActivityEvent(summary, tags: new ActivityTagsCollection {
                    ["exception.type"] = exception.GetType().FullName ?? exception.GetType().Name,
                    ["exception.message"] = exception.Message,
                }));
                _ = span.SetStatus(ActivityStatusCode.Error, summary);
            });
        });

    public static IO<Unit> ForwardTo(ILogger logger, Seq<Entry> entries)
        => IO.lift(() => {
            _ = entries.Iter(entry => {
                LogLevel mapped = ToLogLevel(entry.Kind);
                if (mapped is not LogLevel.None && logger.IsEnabled(mapped))
                    logger.Log(mapped, default, entry.Message ?? string.Empty, exception: null, static (text, _) => text);
            });
        });

    public static void RecordOnActivity(Activity activity, Entry entry) {
        ActivityTagsCollection tags = new() {
            ["gh2.log.level"] = entry.Kind.ToString(),
            ["gh2.log.timestamp"] = entry.TimeStamp.ToString("O", CultureInfo.InvariantCulture),
        };
        string text = entry.Message ?? string.Empty;
        _ = activity.AddEvent(new ActivityEvent(text, tags: tags));
        if (entry.Kind is Level.Error or Level.Exception)
            _ = activity.SetStatus(ActivityStatusCode.Error, text);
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
            from span in Scopes.Acquired(IO.lift(() => activitySource.Bind(source => Optional(source.StartActivity(name)))))
            from value in body
            let elapsed = metric.Elapsed
            from tagged in IO.lift(() => span.Iter(active => { _ = active.SetTag("gh2.span.elapsed_ms", elapsed.TotalMilliseconds); }))
            select (value, elapsed)).Bracket();

    // --- [DIAGNOSTICS]

    public static IO<Density> Density() => IO.lift(static () => Logger.Density);

    public static IO<Unit> SetDensity(Density density) => IO.lift(() => { Logger.Density = density; });

    public static IO<int> Count() => IO.lift(static () => Logger.Count);

    public static IO<Unit> Clear() => IO.lift(static () => { Logger.Clear(); });

    public static IO<Unit> LogCurrentState() => IO.lift(static () => { Logger.LogCurrentState(); });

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
        => from folder in IO.lift(() => Directory.CreateDirectory(path.Folder.To()))
           let staged = path.Folder[NamePart.Create(Guid.NewGuid().ToString("N")), FileExtension.Create(".html")]
           from dumped in IO.lift(() => Fault.Unless(
                   Logger.DumpDiagnosticsToFile(staged.To(), ResolveEntries(entries)),
                   RhinoReason.Unwritable,
                   path))
               .Bind(_ => FilePublication.Publish(staged, path))
               .Ensuring(IO.lift(() => {
                   if (File.Exists(staged.To()))
                       File.Delete(staged.To());
               }))
           select dumped;

    public static IO<string> BuildDiagnosticsHtml(Option<Seq<Entry>> entries = default)
        => Scopes.Acquired(
                IO.lift(static () => Path.Join(Path.GetTempPath(), "gh2-diag-" + Guid.NewGuid().ToString("N") + ".html")),
                static tempFile => IO.lift(() => {
                    if (File.Exists(tempFile))
                        File.Delete(tempFile);
                }))
            .Bind(tempFile => IO.lift(() => Fault.Unless(
                    Logger.DumpDiagnosticsToFile(tempFile, ResolveEntries(entries)),
                    RhinoReason.Unwritable,
                    tempFile))
                .Bind(_ => IO.liftAsync(env => File.ReadAllTextAsync(tempFile, env.Token))))
            .Bracket();

    public static IO<Option<FilePath>> ShowDiagnosticsInBrowser(Option<Seq<Entry>> entries = default)
        => IO.lift(() => Optional(Logger.ShowDiagnosticsInBrowser(ResolveEntries(entries)))
            .Bind(static path => FilePath.From(path).ToOption())).OnMainThread;

    private static Seq<Entry> ResolveEntries(Option<Seq<Entry>> entries)
        => entries.IfNone(static () => toSeq(Logger.Diagnostics()).Strict());
}
