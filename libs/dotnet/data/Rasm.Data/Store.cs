using System.Diagnostics;
using NodaTime;
using Rasm.Telemetry;

namespace Rasm.Data;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ExecutionPolicy(Option<Schedule> Retry = default, Option<Func<Error, bool>> RetryWhen = default, Option<ActivitySource> Trace = default);

public abstract record StoreAddress {
    public IO<Store> Open(IO<Instant> now, Option<ExecutionPolicy> policy = default) => Connect(now).Map(interpreter => new Store(interpreter, policy, None));

    public IO<T> Use<T>(IO<Instant> now, Func<Store, IO<T>> body, Option<ExecutionPolicy> policy = default) => useAsync(Open(now, policy)).Bind(body).Bracket();

    protected internal abstract IO<StoreInterpreter> Connect(IO<Instant> now);
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Store : IAsyncDisposable {
    private readonly Option<ExecutionPolicy> _policy;
    private readonly Option<Scope> _ambient;

    internal Store(StoreInterpreter interpreter, Option<ExecutionPolicy> policy, Option<Scope> ambient)
        => (Interpreter, _policy, _ambient) = (interpreter, policy, ambient);

    internal StoreInterpreter Interpreter { get; }

    public Fin<Unit> Check<T>(Op<T> op) => op.Plan(Interpreter, _ambient).Map(static _ => unit);

    public IO<T> Run<T>(Op<T> op) {
        IO<T> run = IO.lift(() => op.Plan(Interpreter, _ambient)).Bind(static stage => stage).Bind(static read => read);
        Func<Error, bool> transient = static error => error
            .Filter<Fault<DataReason>>()
            .AsIterable()
            .Any(static leaf => leaf is Fault<DataReason> fault && fault.Reason.Exists(static reason => reason == DataReason.Unavailable || reason == DataReason.Throttled));
        return _policy.Fold(run, (effect, policy) => policy.Trace.Fold(
            policy.Retry.Filter(_ => op.IsIdempotent && _ambient.IsNone).Fold(effect, (once, schedule) => once.RetryWhile(schedule, policy.RetryWhen.IfNone(transient))),
            static (retried, source) => source.Span($"{nameof(Store)}.{nameof(Run)}", retried, ActivityKind.Client)));
    }

    public ValueTask DisposeAsync() => _ambient.IsNone ? Interpreter.DisposeAsync() : ValueTask.CompletedTask;
}
