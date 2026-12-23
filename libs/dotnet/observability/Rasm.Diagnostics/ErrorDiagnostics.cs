using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.CompilerServices;

namespace Rasm.Diagnostics;

// --- [TYPES] ---------------------------------------------------------------------------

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
    private const string ErrorIndexTag = "error.index";

    // --- [EXTENSIONS]

    extension(Error error) {
        public bool IsCancellation => IsCanceled(Primary(error));

        public string ErrorType => Primary(error) switch {
            { IsEmpty: true } => "_OTHER",
            var cause when IsCanceled(cause) => "canceled",
            { IsExceptional: true } cause => cause.ToException().GetType().ToString(),
            { Code: not 0 and var code } => code.ToString(CultureInfo.InvariantCulture),
            IFault fault => fault.Reason.Match(
                Some: reason => reason is IKeyedObject<string> keyed ? fault.ReasonType.Name + "." + keyed.ToValue() : fault.ReasonType.ToString(),
                None: () => fault.ReasonType.ToString()),
            var cause => cause.GetType().ToString(),
        };

        public IEnumerable<Error> CausalChain() => Traverse(error, static item => item.Inner);

        public Seq<ErrorCause> Causes()
            => Describe(error, includeExceptionMessages: true).Map(static cause => new ErrorCause(cause.Message, cause.Exception)).Strict();

        public string Messages()
            => error is not ManyErrors && error.Inner.IsNone
                ? error.Message
                : string.Join(Environment.NewLine, error.CausalChain().Select(static item => item.Message));

        public Unit Report(Activity? activity = null, ILogger? logger = null, Func<Error, ActivityTagsCollection>? tags = null, [CallerMemberName] string member = "") {
            Activity? span = activity is { IsAllDataRequested: true } ? activity : null;
            ILogger? failureLog = logger?.IsEnabled(LogLevel.Error) is true ? logger : null;
            Error primary = span is null && failureLog is null && logger?.IsEnabled(LogLevel.Debug) is not true ? Errors.None : Primary(error);
            return primary switch {
                { IsEmpty: true } => unit,
                var cause when IsCanceled(cause) => Optional(logger).Iter(sink => Canceled(sink, member)),
                _ when span is null && failureLog is null => unit,
                _ => Emit(error, primary, span, failureLog, member, tags?.Invoke(error)),
            };
        }
    }

    extension(Activity? activity) {
        public Unit Failed(Error error) => error.Report(activity);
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
            => effect.InSpan(() => source.StartActivity(operation, kind, parent, tags, links, startTime));

        public IO<T> Span<T>(string operation, SpanOptions options, IO<T> effect)
            => effect.InSpan(
                () => source.StartActivity(operation,
                    options.Kind,
                    options.Parent.IfNone(default(ActivityContext)),
                    options.Tags.IsEmpty ? null : options.Tags,
                    options.Links.IsEmpty ? null : options.Links,
                    options.StartTime.IfNone(default(DateTimeOffset))),
                options.Enrich.ValueUnsafe());
    }

    extension<T>(IO<T> effect) {
        public IO<T> InSpan(Func<Activity?> start, Action<Activity>? enrich = null, Action<Activity, Fin<T>>? complete = null)
            => IO.liftVAsync(async environment => {
                using Activity? activity = start();
                T result;
                try {
                    if (activity is { IsAllDataRequested: true })
                        enrich?.Invoke(activity);
                    result = await effect.RunAsync(environment).ConfigureAwait(false);
                } catch (Exception exception) when (activity is { IsAllDataRequested: true }) {
                    Error error = Error.New(exception);
                    _ = activity.Failed(error);
                    complete?.Invoke(activity, error);
                    throw;
                }

                if (activity is { IsAllDataRequested: true })
                    complete?.Invoke(activity, result);
                return result;
            });
    }

    extension(ILogger logger) {
        public Unit Failed(Error error, [CallerMemberName] string member = "", bool annotateActivity = true)
            => error.Report(annotateActivity ? Activity.Current : null, logger, member: member);
    }

    public static Option<string> Stated<TState>(TState state, Exception? exception)
        => (exception, state) switch {
            (null, IEnumerable<KeyValuePair<string, object?>> fields) =>
                Optional(fields.Where(static field => field.Key is ErrorMessageTag).Select(static field => field.Value).OfType<string>().FirstOrDefault()),
            _ => None,
        };

    // --- [CAUSES]

    private static bool IsCanceled(Error error) => (error.IsExpected && error.Is(Errors.Cancelled)) || error.HasException<OperationCanceledException>();

    private static Error Primary(Error error)
        => error is ManyErrors
            ? toSeq(Traverse(error, static _ => None)).FoldUntil(
                Errors.None, static (prior, next) => next.IsEmpty ? prior : next, static pair => !pair.State.IsEmpty && !IsCanceled(pair.State))
            : error;

    private static Seq<(string Message, Option<Exception> Exception)> Describe(Error error, bool includeExceptionMessages)
        => toSeq(Traverse(error, static item => item.IsExceptional ? None : item.Inner)
            .Select(item => (includeExceptionMessages && item.IsExceptional ? item.Messages() : item.Message, item.Exception)));

    private static IEnumerable<Error> Traverse(Error error, Func<Error, Option<Error>> inner)
        => LanguageExt.List.unfold(Seq(error), pending => pending.Head.Map(item => (item, item switch {
            ManyErrors many => many.Errors + pending.Tail,
            _ => inner(item).ToSeq() + pending.Tail,
        }))).Where(static item => item is not ManyErrors);

    // --- [RECORDS]

    private static Unit Emit(Error error, Error primary, Activity? span, ILogger? logger, string member, ActivityTagsCollection? tags) {
        string type = primary.ErrorType;
        TagList attributes = new([
            .. tags?.Where(static tag => tag.Key is not (FunctionNameTag or ErrorTypeTag or ErrorMessageTag or ErrorIndexTag or "{OriginalFormat}")) ?? [],
            .. primary is IFault fault ? fault.Index.Map(static index => KeyValuePair.Create<string, object?>(ErrorIndexTag, index)).AsEnumerable() : [],
        ]);
        Seq<(string Message, Option<Exception> Exception)> causes = Describe(error, includeExceptionMessages: span is not null);
        Seq<Exception> exceptions = causes.Choose(static cause => cause.Exception);
        _ = Optional(span).Iter(recording => {
            _ = recording.SetStatus(ActivityStatusCode.Error, string.Join(Environment.NewLine, causes.Map(static cause => cause.Message))).SetTag(ErrorTypeTag, type);
            foreach ((string key, object? value) in attributes)
                _ = recording.SetTag(key, value);
            foreach (Exception exception in exceptions)
                _ = recording.AddException(exception);
        });

        return Optional(logger).Iter(sink => {
            string stated = string.Join(Environment.NewLine, causes.Filter(static cause => cause.Exception.IsNone).Map(static cause => cause.Message));
            Exception? thrown = exceptions.Strict() switch { [] => null, [var single] => single, var many => new AggregateException(many) };
            if (stated.Length > 0)
                Failure(sink, member, type, stated, thrown, attributes);
            else
                Threw(sink, member, type, thrown, attributes);
        });
    }

    internal static void AddTags(ITagCollector collector, TagList attributes) {
        foreach ((string key, object? value) in attributes)
            collector.Add(key, value);
    }

    [LoggerMessage(Level = LogLevel.Error, SkipEnabledCheck = true, Message = "{code.function.name} failed with {error.type}: {error.message}")]
    private static partial void Failure(
        ILogger logger, [TagName(FunctionNameTag)] string member, [TagName(ErrorTypeTag)] string type, [TagName(ErrorMessageTag)] string message, Exception? exception,
        [TagProvider(typeof(ErrorDiagnostics), nameof(AddTags), OmitReferenceName = true)] TagList attributes);

    [LoggerMessage(Level = LogLevel.Error, SkipEnabledCheck = true, Message = "{code.function.name} failed with {error.type}")]
    private static partial void Threw(
        ILogger logger, [TagName(FunctionNameTag)] string member, [TagName(ErrorTypeTag)] string type, Exception? exception,
        [TagProvider(typeof(ErrorDiagnostics), nameof(AddTags), OmitReferenceName = true)] TagList attributes);

    [LoggerMessage(Level = LogLevel.Debug, Message = "{code.function.name} canceled")]
    private static partial void Canceled(ILogger logger, [TagName(FunctionNameTag)] string member);
}
