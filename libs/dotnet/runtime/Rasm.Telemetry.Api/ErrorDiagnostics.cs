using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.CompilerServices;

namespace Rasm.Telemetry;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class ErrorDiagnostics {

    // --- [CAUSES]

    extension(Error error) {
        public bool IsCancellation => error.Count is 1 && error.Is(Errors.Cancelled);

        public string Messages() => string.Join(Environment.NewLine, Causes(error).Map(static cause => cause.Message));
    }

    private static Seq<(string Message, Option<Exception> Thrown)> Causes(Error error)
        => error switch {
            ManyErrors many => many.Errors.Bind(Causes),
            { IsExceptional: true } => Seq((error.Inner.Match(Some: inner => error.Message + Environment.NewLine + inner.Messages(), None: () => error.Message), error.Exception)),
            _ => (error.Message, Option<Exception>.None).Cons(error.Inner.ToSeq().Bind(Causes)),
        };

    // --- [SPANS]

    extension(Activity? activity) {
        public Unit Failed(Error error) => activity is { IsAllDataRequested: true } && !error.IsCancellation ? Report(error, activity) : unit;
    }

    extension(ActivitySource source) {
        public IO<T> Span<T>(
            string operation,
            IO<T> effect,
            ActivityKind kind = ActivityKind.Internal,
            ActivityContext parent = default,
            IEnumerable<KeyValuePair<string, object?>>? tags = null,
            IEnumerable<ActivityLink>? links = null,
            DateTimeOffset startTime = default) {
            return IO.liftVAsync(environment => source.HasListeners() ? ObservedAsync(environment) : effect.RunAsync(environment));

            async ValueTask<T> ObservedAsync(EnvIO environment) {
                using Activity? activity = source.StartActivity(operation, kind, parent, tags, links, startTime);
                return await (activity is { IsAllDataRequested: true }
                    ? effect.Catch(error => IO.lift(() => activity.Failed(error)) >> IO.fail<T>(error))
                    : effect).RunAsync(environment).ConfigureAwait(false);
            }
        }
    }

    // --- [RECORDS]

    extension(ILogger logger) {
        public Unit Failed(Error error, [CallerMemberName] string member = "", bool annotateActivity = true)
            => error.IsCancellation ? fun(() => Canceled(logger, member))()
                : LogFailure(logger, error, member, annotateActivity ? Activity.Current : null);
    }

    private static Unit LogFailure(ILogger logger, Error error, string member, Activity? activity)
        => (logger.IsEnabled(LogLevel.Error), activity) switch {
            (true, _) => Report(error, activity, logger, member),
            (false, { IsAllDataRequested: true }) => Report(error, activity),
            _ => unit,
        };

    private static Unit Report(Error error, Activity? activity, ILogger? logger = null, string member = "") {
        Seq<(string Message, Option<Exception> Thrown)> causes = Causes(error).Strict();
        Error head = error.Head;
        string type = causes.Head.Bind(static cause => cause.Thrown).Map(static exception => exception.GetType().ToString())
            .IfNone(() => head.Code is 0 ? head.GetType().ToString() : head.Code.ToString(CultureInfo.InvariantCulture));
        Exception? thrown = causes.Choose(static cause => cause.Thrown).Strict() switch {
            [] => null,
            [var single] => single,
            var many => new AggregateException(many),
        };
        Optional(activity).Filter(static span => span.IsAllDataRequested).Iter(span => {
            _ = span.SetStatus(ActivityStatusCode.Error, string.Join(Environment.NewLine, causes.Map(static cause => cause.Message))).SetTag("error.type", type);
            Optional(thrown).Iter(exception => span.AddException(exception));
        });
        return Optional(logger).Iter(log => {
            string stated = string.Join(Environment.NewLine, causes.Filter(static cause => cause.Thrown.IsNone).Map(static cause => cause.Message));
            Optional(stated).Filter(static message => message.Length > 0).Match(
                Some: message => Failure(log, member, type, message, thrown),
                None: () => Threw(log, member, type, thrown));
        });
    }

    public static Option<string> Stated<TState>(TState state, Exception? exception)
        => (exception, state) switch {
            (null, IReadOnlyList<KeyValuePair<string, object?>> fields) => toSeq(fields).Find(static field => field.Key is "error.message")
                .Bind(static field => Optional(field.Value as string)),
            _ => None,
        };

    [LoggerMessage(Level = LogLevel.Error, Message = "{code.function.name} failed with {error.type}: {error.message}")]
    private static partial void Failure(
        ILogger logger, [TagName("code.function.name")] string member, [TagName("error.type")] string type, [TagName("error.message")] string message, Exception? exception);

    [LoggerMessage(Level = LogLevel.Error, Message = "{code.function.name} failed with {error.type}")]
    private static partial void Threw(ILogger logger, [TagName("code.function.name")] string member, [TagName("error.type")] string type, Exception? exception);

    [LoggerMessage(Level = LogLevel.Debug, Message = "{code.function.name} canceled")]
    private static partial void Canceled(ILogger logger, [TagName("code.function.name")] string member);
}
