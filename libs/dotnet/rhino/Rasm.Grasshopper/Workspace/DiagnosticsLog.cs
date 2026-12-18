using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using Grasshopper2.Diagnostics;
using Microsoft.Extensions.Logging;
using Rasm.Data.Files;
using Rasm.Grasshopper.Persistence;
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
        (IsEnabled(logLevel) ? (Action)Publish : null)?.Invoke();

        void Publish() {
            string rendered = formatter(state, exception);
            string message = string.IsNullOrWhiteSpace(categoryName) ? rendered : $"[{categoryName}] {rendered}";
            Level level = DiagnosticsLog.ToGrasshopperLevel(logLevel);
            DiagnosticsLog.Emit(level, message, exception);
            DiagnosticsLog.Record(Activity.Current, level, message, new ActivityTagsCollection([
                new("gh2.log.level", level.ToString()),
                new("gh2.log.category", categoryName),
                .. Some(eventId.Id).Filter(static id => id is not 0).Map(static id => new KeyValuePair<string, object?>("gh2.log.event_id", id)).ToSeq(),
            ]));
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
            Emit(level, message, exception: null);
            _ = logger.Filter(static target => target is not GrasshopperLogger).Iter(target => Forward(target, ToLogLevel(level), message));
            _ = (activity || Optional(Activity.Current)).Iter(span =>
                Record(span, level, message, new ActivityTagsCollection { ["gh2.log.level"] = level.ToString() }));
        });

    public static IO<Unit> AddException(
        Exception exception,
        Option<string> context = default,
        Option<ILogger> logger = default,
        Option<Activity> activity = default)
        => IO.lift(() => {
            string summary = context.IfNone(exception.Message);
            Logger.Add(exception, context.IfNone(string.Empty));
            _ = logger.Filter(static target => target is not GrasshopperLogger).Iter(target => Forward(target, LogLevel.Error, summary, exception));
            _ = (activity || Optional(Activity.Current)).Iter(span => Record(span, Level.Exception, summary, new ActivityTagsCollection {
                ["exception.type"] = exception.GetType().FullName ?? exception.GetType().Name,
                ["exception.message"] = exception.Message,
            }));
        });

    public static IO<Unit> ForwardTo(ILogger logger, Seq<Entry> entries)
        => IO.lift(() => entries.Iter(entry => Forward(logger, ToLogLevel(entry.Kind), entry.Message ?? string.Empty)));

    public static void RecordOnActivity(Activity activity, Entry entry)
        => Record(activity, entry.Kind, entry.Message ?? string.Empty, new ActivityTagsCollection {
            ["gh2.log.level"] = entry.Kind.ToString(),
            ["gh2.log.timestamp"] = entry.TimeStamp.ToString("O", CultureInfo.InvariantCulture),
        });

    internal static void Emit(Level level, string message, Exception? exception)
        => (exception is { } failure ? (Action)(() => Logger.Add(failure, message)) : () => Logger.Add(level, message))();

    internal static void Record(Activity? activity, Level level, string message, ActivityTagsCollection tags) {
        _ = activity?.AddEvent(new ActivityEvent(message, tags: tags));
        _ = (level is Level.Error or Level.Exception ? activity : null)?.SetStatus(ActivityStatusCode.Error, message);
    }

    private static void Forward(ILogger target, LogLevel level, string message, Exception? exception = null)
        => (level is not LogLevel.None && target.IsEnabled(level) ? target : null)?.Log(level, default, message, exception, static (text, _) => text);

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
