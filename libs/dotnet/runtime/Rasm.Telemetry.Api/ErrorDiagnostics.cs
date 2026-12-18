using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.CompilerServices;
using LanguageExt.UnsafeValueAccess;
using Rasm.Telemetry.Api;

namespace Rasm.Telemetry;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ErrorCause(string Message, Option<Exception> Exception);

public sealed record SpanOptions {
    public ActivityKind Kind { get; init; } = ActivityKind.Internal;
    public Option<ActivityContext> Parent { get; init; }
    public Seq<KeyValuePair<string, object?>> Tags { get; init; }
    public Seq<ActivityLink> Links { get; init; }
    public Option<DateTimeOffset> StartTime { get; init; }
    public Option<Action<Activity>> Enrich { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class ErrorDiagnostics {
    private const string FunctionNameTag = "code.function.name";
    private const string ErrorTypeTag = "error.type";
    private const string ErrorMessageTag = "error.message";

    extension(Error error) {
        public bool IsCancellation
            => error switch {
                ManyErrors many => !many.Errors.IsEmpty && many.Errors.ForAll(static item => item.IsCancellation),
                _ => error.Is(Errors.Cancelled),
            };

        public IEnumerable<Error> CausalChain() => Traverse(error, followInner: true).Where(static item => item is not ManyErrors);

        public Seq<ErrorCause> Causes()
            => toSeq(Traverse(error, followInner: true, preserveExceptions: true).Where(static item => item is not ManyErrors)
                .Select(static item => new ErrorCause(item.IsExceptional ? item.Messages() : item.Message, item.Exception))).Strict();

        public string Messages()
            => error is not ManyErrors && error.Inner.IsNone
                ? error.Message
                : string.Join(Environment.NewLine, error.CausalChain().Select(static item => item.Message));
    }

    extension(Activity? activity) {
        public Unit Failed(Error error)
            => activity is { IsAllDataRequested: true } && !error.IsCancellation
                ? RecordActivity(activity, error, ErrorType(error), ThrownException(error))
                : unit;
    }

    extension(ActivitySource source) {
        public IO<T> Span<T>(
            string operation,
            IO<T> effect,
            ActivityKind kind = ActivityKind.Internal,
            ActivityContext parent = default,
            IEnumerable<KeyValuePair<string, object?>>? tags = null,
            IEnumerable<ActivityLink>? links = null,
            DateTimeOffset startTime = default)
            => source.HasListeners() ? Observe(source, operation, effect, kind, parent, tags, links, startTime, None) : effect;

        public IO<T> Span<T>(string operation, SpanOptions options, IO<T> effect)
            => source.HasListeners()
                ? Observe(
                    source,
                    operation,
                    effect,
                    options.Kind,
                    options.Parent.IfNone(default(ActivityContext)),
                    options.Tags.IsEmpty ? null : options.Tags,
                    options.Links.IsEmpty ? null : options.Links,
                    options.StartTime.IfNone(default(DateTimeOffset)),
                    options.Enrich)
                : effect;
    }

    extension(ILogger logger) {
        public Unit Failed(Error error, [CallerMemberName] string member = "", bool annotateActivity = true)
            => error.IsCancellation
                ? RecordCanceled(logger, member)
                : (logger.IsEnabled(LogLevel.Error), annotateActivity ? Activity.Current : null) switch {
                    (true, var activity) => ReportFailure(error, activity, logger, member),
                    (false, { IsAllDataRequested: true } activity) => RecordActivity(activity, error, ErrorType(error), ThrownException(error)),
                    _ => unit,
                };
    }

    public static Option<string> Stated<TState>(TState state, Exception? exception)
        => (exception, state) switch {
            (null, IReadOnlyList<KeyValuePair<string, object?>> fields) => FindMessage(fields, 0),
            _ => None,
        };

    // --- [OBSERVATION]

    private static IO<T> Observe<T>(
        ActivitySource source, string operation, IO<T> effect, ActivityKind kind, ActivityContext parent,
        IEnumerable<KeyValuePair<string, object?>>? tags, IEnumerable<ActivityLink>? links, DateTimeOffset startTime, Option<Action<Activity>> enrich)
        => IO.liftVAsync(environment => source.StartActivity(operation, kind, parent, tags, links, startTime) is { } scope
            ? RunObserved(scope, effect, enrich, environment)
            : effect.RunAsync(environment));

    private static async ValueTask<T> RunObserved<T>(Activity scope, IO<T> effect, Option<Action<Activity>> enrich, EnvIO environment) {
        using Activity active = scope;
        _ = active.IsAllDataRequested ? enrich.Iter(annotate => annotate(active)) : unit;
        try {
            return await effect.RunAsync(environment).ConfigureAwait(false);
        } catch (Exception exception) when (active.IsAllDataRequested) {
            _ = active.Failed(Error.New(exception));
            throw;
        }
    }

    // --- [REPORTING]

    private static Unit ReportFailure(Error error, Activity? activity, ILogger logger, string member) {
        string type = ErrorType(error);
        Exception? thrown = ThrownException(error);
        _ = activity switch {
            { IsAllDataRequested: true } span => RecordActivity(span, error, type, thrown),
            _ => unit,
        };
        string? stated = error is not ManyErrors && error.Inner.IsNone
            ? !error.IsExceptional || error.Exception.IsNone ? error.Message : null
            : string.Join(Environment.NewLine, Traverse(error, followInner: true, preserveExceptions: true)
                .Where(static item => item is not ManyErrors && (!item.IsExceptional || item.Exception.IsNone))
                .Select(static item => item.Message));
        switch (stated) {
            case { Length: > 0 }:
                Failure(logger, member, type, stated, thrown);
                break;
            default:
                Threw(logger, member, type, thrown);
                break;
        }

        return unit;
    }

    private static Unit RecordActivity(Activity activity, Error error, string type, Exception? thrown) {
        _ = activity.SetStatus(ActivityStatusCode.Error, error.Messages()).SetTag(ErrorTypeTag, type);
        _ = thrown switch {
            { } exception => activity.AddException(exception),
            null => activity,
        };
        return unit;
    }

    private static Unit RecordCanceled(ILogger logger, string member) {
        Canceled(logger, member);
        return unit;
    }

    private static string ErrorType(Error error)
        => (error is ManyErrors ? Traverse(error, followInner: false).FirstOrDefault(static item => item is not ManyErrors && !item.Is(Errors.Cancelled), error) : error) switch {
            { IsExceptional: true, Exception: var thrown } => thrown.Map(static exception => exception.GetType().ToString()).IfNone(static () => typeof(Exceptional).ToString()),
            { Code: not 0 and var code } => code.ToString(CultureInfo.InvariantCulture),
            IFault fault => fault.Reason.Match(
                Some: reason => reason is IKeyedObject<string> keyed ? $"{fault.ReasonType.Name}.{keyed.ToValue()}" : fault.ReasonType.ToString(),
                None: () => fault.ReasonType.ToString()),
            var leaf => leaf.GetType().ToString(),
        };

    private static Exception? ThrownException(Error error)
        => error is not ManyErrors && error.Inner.IsNone
            ? error.Exception.ValueUnsafe()
            : Traverse(error, followInner: true, preserveExceptions: true)
                .Where(static item => item is not ManyErrors && item.IsExceptional)
                .Aggregate(
                    (First: (Exception?)null, Extra: Seq<Exception>()),
                    static (found, item) => item.Exception.Match(
                        Some: exception => found.First is null ? (exception, found.Extra) : (found.First, found.Extra.Add(exception)),
                        None: () => found)) switch {
                (null, _) => null,
                ({ } single, []) => single,
                ({ } first, var extra) => new AggregateException(extra.Cons(first)),
            };

    private static IEnumerable<Error> Traverse(Error error, bool followInner, bool preserveExceptions = false)
        => LanguageExt.List.unfold(Seq(error), pending => pending.Head.Map(item => (item, item switch {
            ManyErrors many => many.Errors + pending.Tail,
            _ when !followInner || preserveExceptions && item.IsExceptional => pending.Tail,
            _ => item.Inner.ToSeq() + pending.Tail,
        })));

    private static Option<string> FindMessage(IReadOnlyList<KeyValuePair<string, object?>> fields, int index)
        => index >= fields.Count ? None
            : fields[index] is { Key: ErrorMessageTag, Value: string text } ? Some(text)
            : FindMessage(fields, index + 1);

    // --- [RECORDS]

    [LoggerMessage(Level = LogLevel.Error, Message = "{code.function.name} failed with {error.type}: {error.message}")]
    private static partial void Failure(
        ILogger logger, [TagName(FunctionNameTag)] string member, [TagName(ErrorTypeTag)] string type, [TagName(ErrorMessageTag)] string message, Exception? exception);

    [LoggerMessage(Level = LogLevel.Error, Message = "{code.function.name} failed with {error.type}")]
    private static partial void Threw(ILogger logger, [TagName(FunctionNameTag)] string member, [TagName(ErrorTypeTag)] string type, Exception? exception);

    [LoggerMessage(Level = LogLevel.Debug, Message = "{code.function.name} canceled")]
    private static partial void Canceled(ILogger logger, [TagName(FunctionNameTag)] string member);
}
