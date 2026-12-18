using System.Data;

namespace Rasm.Data;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Replay {
    Pure,
    Once,
    Atomic,
    Idempotent,
    Transactional,
}

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record Scope {
    public sealed record ReadTransaction(IsolationLevel Isolation = IsolationLevel.RepeatableRead) : Scope;

    public sealed record WriteTransaction(IsolationLevel Isolation = IsolationLevel.ReadCommitted) : Scope;

    public sealed record Batch : Scope;

    internal static Fin<Unit> Writable(Option<Scope> scope) => Fault.Unless(!scope.Exists(static held => held is ReadTransaction), DataReason.Unsupported, scope);
}

internal sealed record PreparedPlan<T>(
    Fin<Unit> Ready,
    Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<Unit>> Check,
    Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<IO<IO<T>>>> Bind);

internal static class PreparedPlan {
    internal static PreparedPlan<T> Of<T>(
        Fin<Unit> ready,
        Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<IO<IO<T>>>> bind)
        => new(ready, (target, scope, policy) => bind(target, scope, policy).Map(static _ => unit), bind);
}

public sealed record Operation<T> : K<Operation, T> {
    private readonly Func<PreparedPlan<T>> _prepare;

    internal Operation(Replay replay, Func<PreparedPlan<T>> prepare, bool scoped = false) => (Replay, _prepare, IsScoped) = (replay, prepare, scoped);

    internal Operation(Replay replay, Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<IO<IO<T>>>> plan)
        : this(replay, () => PreparedPlan.Of(unit, plan)) { }

    internal Replay Replay { get; }

    internal bool IsScoped { get; }

    internal PreparedPlan<T> Prepare() => _prepare();

    internal Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<IO<IO<T>>>> Plan
        => (target, scope, policy) => {
            PreparedPlan<T> prepared = _prepare();
            return prepared.Check(target, scope, policy).Bind(_ => prepared.Bind(target, scope, policy));
        };

    public Operation<TOut> Map<TOut>(Func<T, TOut> map) => Operation.Map(map, this).As();

    public Operation<T> In(Scope scope)
        => new(
            (Replay, scope) is (Replay.Transactional, Scope.ReadTransaction or Scope.WriteTransaction) ? Replay.Atomic : Replay,
            () => {
                PreparedPlan<T> inner = _prepare();
                return new PreparedPlan<T>(
                    Ready: inner.Ready,
                    Check: (target, outer, policy) => (
                            Fault.Unless(outer.IsNone, DataReason.Invalid, (Outer: outer, Inner: scope)),
                            target.Accepts(scope),
                            inner.Check(target, Some(scope), policy))
                        .Apply(static (_, _, _) => unit)
                        .As(),
                    Bind: (target, outer, policy) => (
                            Fault.Unless(outer.IsNone, DataReason.Invalid, (Outer: outer, Inner: scope)),
                            target.Accepts(scope),
                            inner.Ready)
                        .Apply((_, _, _) => target.RunScope(scope, scoped => inner.Bind(scoped, Some(scope), policy)).Map(IO.pure))
                        .As());
            },
            scoped: true);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class Operation : Applicative<Operation> {
    public static K<Operation, TValue> Pure<TValue>(TValue value)
        => new Operation<TValue>(Replay.Pure, () => PreparedPlan.Of(unit, (_, _, _) => IO.pure(IO.pure(value))));

    public static K<Operation, TResult> Map<TSource, TResult>(Func<TSource, TResult> f, K<Operation, TSource> ma) {
        Operation<TSource> source = ma.As();
        return new Operation<TResult>(
            source.Replay,
            () => {
                PreparedPlan<TSource> inner = source.Prepare();
                return new PreparedPlan<TResult>(
                    inner.Ready,
                    inner.Check,
                    (target, scope, policy) => inner.Bind(target, scope, policy).Map(stage => stage.Map(read => read.Map(f))));
            },
            source.IsScoped);
    }

    public static K<Operation, TResult> Apply<TSource, TResult>(K<Operation, Func<TSource, TResult>> mf, K<Operation, TSource> ma) {
        Operation<Func<TSource, TResult>> left = mf.As();
        Operation<TSource> right = ma.As();
        return new Operation<TResult>(
            (left.Replay, right.Replay) switch {
                (Replay.Pure, _) => right.Replay,
                (_, Replay.Pure) => left.Replay,
                (Replay.Once, _) or (_, Replay.Once) => Replay.Once,
                (Replay.Idempotent, Replay.Idempotent) => Replay.Idempotent,
                (Replay.Atomic or Replay.Idempotent or Replay.Transactional, Replay.Atomic or Replay.Idempotent or Replay.Transactional) => Replay.Transactional,
            },
            () => {
                PreparedPlan<Func<TSource, TResult>> function = left.Prepare();
                PreparedPlan<TSource> argument = right.Prepare();
                return new PreparedPlan<TResult>(
                    Ready: (function.Ready, argument.Ready).Apply(static (_, _) => unit).As(),
                    Check: (target, scope, policy) => (function.Check(target, scope, policy), argument.Check(target, scope, policy))
                        .Apply(static (_, _) => unit)
                        .As(),
                    Bind: left.Replay is not Replay.Pure && right.IsScoped
                        ? (target, scope, policy) => (function.Bind(target, scope, policy), argument.Check(target, scope, policy), argument.Bind(target, scope, policy))
                            .Apply(static (stageFunction, _, stageArgument) => Combine(stageFunction, stageArgument))
                            .As()
                        : (target, scope, policy) => (function.Bind(target, scope, policy), argument.Bind(target, scope, policy))
                            .Apply(Combine)
                            .As());
            },
            scoped: left.IsScoped || right.IsScoped);

        static IO<IO<TResult>> Combine(IO<IO<Func<TSource, TResult>>> function, IO<IO<TSource>> argument)
            => from functionRead in function
               from argumentRead in argument
               select from apply in functionRead
                      from value in argumentRead
                      select apply(value);
    }

    public static K<Operation, TResult> Apply<TSource, TResult>(K<Operation, Func<TSource, TResult>> mf, Memo<Operation, TSource> ma) => Apply(mf, ma.Value);

    internal static Operation<T> Write<T>(Replay replay, Func<StoreInterpreter, Fin<IO<IO<T>>>> plan)
        => new(replay, (target, scope, _) => Scope.Writable(scope).Bind(_ => plan(target)));

    public static Operation<T> For<TEngine, T>(Replay replay, Func<TEngine, Option<Scope>, Fin<IO<IO<T>>>> plan) where TEngine : StoreInterpreter
        => new(replay, (target, scope, _) => target is TEngine engine
            ? plan(engine, scope)
            : Fault.Of(DataReason.Unsupported, (Engine: target.GetType(), Expected: typeof(TEngine), Result: typeof(T))));

    public static Operation<T> Transaction<T>(Func<Store, IO<T>> work, IsolationLevel isolation = IsolationLevel.ReadCommitted) {
        Scope inner = new Scope.WriteTransaction(isolation);
        return new(Replay.Atomic, (target, outer, policy) => Fault
            .Unless(outer.IsNone, DataReason.Invalid, (Outer: outer, Inner: inner))
            .Bind(_ => target.RunInteractiveTransaction(isolation, scoped => work(new Store(scoped, policy, Some(inner))))));
    }
}

public static class Operations {
    extension<TValue>(K<Operation, TValue> op) {
        public Operation<TValue> As() => (Operation<TValue>)op;
    }

    extension<TValue>(Fin<IO<IO<TValue>>> plan) {
        internal Fin<IO<IO<TResult>>> Then<TResult>(Func<TValue, IO<TResult>> read) => plan.Map(stage => stage.Map(held => held.Bind(read)));
    }

    extension<TValue>(Fin<TValue> held) {
        internal Operation<TResult> Writing<TResult>(Replay replay, Func<StoreInterpreter, TValue, Fin<IO<IO<TResult>>>> hook)
            => new(replay, () => PreparedPlan.Of(
                held.Map(static _ => unit),
                (target, scope, _) => (Scope.Writable(scope), held).Apply(static (_, value) => value).As().Bind(value => hook(target, value))));

        internal Operation<TResult> Reading<TResult>(Func<StoreInterpreter, TValue, Fin<IO<IO<TResult>>>> hook)
            => new(Replay.Idempotent, () => PreparedPlan.Of(held.Map(static _ => unit), (target, _, _) => held.Bind(value => hook(target, value))));
    }
}
