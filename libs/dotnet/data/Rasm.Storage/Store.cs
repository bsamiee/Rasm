using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using NodaTime;
using Rasm.Traversals;

namespace Rasm.Storage;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record StoreAddress {
    [Description("Left out, the clock is the one that every machine on the store shares")]
    public IO<Store> Open(Option<IO<Instant>> now = default, Option<ExecutionPolicy> policy = default)
        => now.Match(Some: Connect, None: Connect).Map(interpreter => new Store(interpreter, policy, None));

    public IO<T> Use<T>(Func<Store, IO<T>> body, Option<IO<Instant>> now = default, Option<ExecutionPolicy> policy = default) => Open(now, policy).Using(body);

    protected internal abstract IO<StoreInterpreter> Connect(IO<Instant> now);

    protected internal virtual IO<StoreInterpreter> Connect() => Connect(IO.lift(SystemClock.Instance.GetCurrentInstant));
}

public sealed class Store : IAsyncDisposable {
    private readonly Option<ExecutionPolicy> _policy;
    private readonly Option<Scope> _scope;
    private readonly Lock _lifecycle = new();
    private Task? _closing;
    private int _disposed;

    internal Store(StoreInterpreter interpreter, Option<ExecutionPolicy> policy, Option<Scope> scope)
        => (Interpreter, _policy, _scope) = (interpreter, policy, scope);

    internal StoreInterpreter Interpreter { get; }

    public Fin<Unit> Check<T>(Operation<T> op) => Try.lift(() => Prepare(op).Map(static _ => unit)).Run();

    private Fin<Execution<T>> Prepare<T>(Operation<T> op)
        => Volatile.Read(ref _disposed) is 0 ? op.Prepare()(Interpreter, _scope, _policy) : Errors.Closed;

    internal static IO<T> Within<T>(StoreInterpreter target, Option<ExecutionPolicy> policy, Scope scope, Func<Store, IO<T>> work)
        => IO.lift(() => new Store(target, policy, Some(scope))).Using(work);

    public IO<T> Run<T>(Operation<T> op) {
        return _policy.Bind(static held => held.Trace).Match(
            Some: source => IO.liftVAsync(env => source.HasListeners() ? ObservedAsync(source, env) : Planned(op).RunAsync(env)),
            None: () => Planned(op));

        async ValueTask<T> ObservedAsync(ActivitySource source, EnvIO env) {
            using Activity? activity = source.StartActivity($"{nameof(Store)}.{nameof(Run)}", ActivityKind.Client);
            Activity? observed = activity is { IsAllDataRequested: true } ? activity
                .SetTag("store.replay", op.Replay.ToString())
                .SetTag("store.scope", _scope.Match(
                    Some: static held => held switch {
                        Scope.ReadTransaction => "read_transaction",
                        Scope.WriteTransaction => "write_transaction",
                        Scope.Batch => "batch",
                    },
                    None: static () => "none"))
                .SetTag("store.attempts", 0) : null;

            return await (observed is null ? Planned(op) : Planned(op, observed).Ensuring(outcome =>
                    IO.lift(() => Completed(observed, outcome.Match(Succ: static _ => Option<Error>.None, Fail: Some)))))
                .RunAsync(env).ConfigureAwait(false);
        }
    }

    private IO<T> Planned<T>(Operation<T> op, Activity? activity = null)
        => IO.lift(() => Prepare(op)).Bind(plan => Execute(plan.Run().BracketFail(), op.Replay, activity));

    private IO<T> Execute<T>(IO<T> effect, Replay replay, Activity? activity)
        => _policy.Filter(_ => _scope.IsNone && replay is Replay.Atomic or Replay.Pure or Replay.Idempotent)
            .Bind(policy => policy.Retry.Map(schedule => (Policy: policy, Schedule: schedule)))
            .Match(
                Some: held => IO.lift(() => held.Schedule.Run().GetEnumerator()).Using(delays => Attempts(effect, activity,
                    error => held.Policy.CanRetry(replay, error) && delays.MoveNext() ? Some(Delay(error, (TimeSpan)delays.Current)) : None),
                    static delays => IO.lift(delays.Dispose)),
                None: () => activity is null ? effect : Attempts(effect, activity, static _ => None));

    private static IO<T> Attempts<T>(IO<T> effect, Activity? activity, Func<Error, Option<TimeSpan>> retry)
        => +Monad.recur(1, attempt => Started(effect, activity, attempt)
            .Map(value => {
                Recorded(activity, attempt, None, None);
                return Next.Done<int, T>(value);
            })
            .IfFail(error => {
                Option<TimeSpan> delay = retry(error);
                Recorded(activity, attempt, Some(error), delay);
                return delay.Match(
                    Some: wait => (wait > TimeSpan.Zero ? IO.yieldFor(wait) : unitIO).Map(_ => Next.Loop<int, T>(checked(attempt + 1))),
                    None: () => IO.fail<Next<int, T>>(error));
            }));

    private static TimeSpan Delay(Error error, TimeSpan scheduled)
        => StorageReason.RetryDelay(error).Map(static delay => delay.ToTimeSpan())
            .Filter(server => server > scheduled).IfNone(scheduled);

    private static IO<T> Started<T>(IO<T> effect, Activity? activity, int attempt)
        => activity is null ? effect : IO.lift(() => activity.SetTag("store.attempts", attempt)).Bind(_ => effect);

    private static Unit Recorded(Activity? activity, int attempt, Option<Error> error, Option<TimeSpan> delay)
        => ignore(activity?.AddEvent(new ActivityEvent("store.attempt", tags: [
            new("attempt", attempt),
            new("outcome", Outcome(error)),
            new("retrying", delay.IsSome),
            .. error.Map(static cause => new KeyValuePair<string, object?>("error.reason", StorageReason.TelemetryReason(cause))).ToSeq(),
            .. delay.Map(static wait => new KeyValuePair<string, object?>("retry.delay_ms", wait.TotalMilliseconds)).ToSeq(),
        ])));

    private static Unit Completed(Activity? activity, Option<Error> error) {
        (string? reason, ActivityStatusCode status) = error.Match<(string?, ActivityStatusCode)>(
            Some: static cause => (StorageReason.TelemetryReason(cause), StorageReason.IsCancelled(cause) ? ActivityStatusCode.Unset : ActivityStatusCode.Error),
            None: static () => (null, ActivityStatusCode.Ok));
        return ignore(activity?.SetTag("store.outcome", Outcome(error)).SetTag("error.reason", reason).SetStatus(status, reason));
    }

    private static string Outcome(Option<Error> error)
        => error.Match(Some: static cause => StorageReason.IsCancelled(cause) ? "cancelled" : "error", None: static () => "ok");

    public ValueTask DisposeAsync() {
        lock (_lifecycle)
            return new(_closing ??= CloseAsync());
    }

    private async Task CloseAsync() {
        Volatile.Write(ref _disposed, 1);
        if (_scope.IsNone)
            await Interpreter.DisposeAsync().ConfigureAwait(false);
    }
}
