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

public sealed record Operation<T> : K<Operation, T> {
    private readonly Func<Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<IO<IO<T>>>>> _prepare;

    internal Operation(Replay replay, Func<Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<IO<IO<T>>>>> prepare) => (Replay, _prepare) = (replay, prepare);

    internal Operation(Replay replay, Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<IO<IO<T>>>> plan) : this(replay, () => plan) { }

    internal Replay Replay { get; }

    internal Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<IO<IO<T>>>> Prepare() => _prepare();

    internal Fin<IO<IO<T>>> Plan(StoreInterpreter target, Option<Scope> scope, Option<ExecutionPolicy> policy) => _prepare()(target, scope, policy);

    public Operation<TOut> Map<TOut>(Func<T, TOut> map) => Operation.Map(map, this).As();

    public Operation<TResult> MapFin<TResult>(Func<T, Fin<TResult>> map)
        => new(Replay, () => {
            Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<IO<IO<T>>>> plan = _prepare();
            return (target, scope, policy) => plan(target, scope, policy).Then(value => IO.lift(map(value)));
        });

    public Operation<T> In(Scope scope)
        => new(
            (Replay, scope) is (Replay.Transactional, Scope.ReadTransaction or Scope.WriteTransaction) ? Replay.Atomic : Replay,
            () => {
                Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<IO<IO<T>>>> inner = _prepare();
                Option<Scope> ambient = Some(scope);
                return (target, outer, policy) => (
                        Fault.Unless(outer.IsNone, DataReason.Invalid, (Outer: outer, Inner: scope)),
                        target.Accepts(scope),
                        inner(target, ambient, policy))
                    .Apply((_, _, _) => target.RunScope(scope, scoped => inner(scoped, ambient, policy)).Map(IO.pure))
                    .As();
            });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class Operation : Applicative<Operation> {
    public static K<Operation, TValue> Pure<TValue>(TValue value)
        => new Operation<TValue>(Replay.Pure, (_, _, _) => IO.pure(IO.pure(value)));

    public static K<Operation, TResult> Map<TSource, TResult>(Func<TSource, TResult> f, K<Operation, TSource> ma) {
        Operation<TSource> source = ma.As();
        return new Operation<TResult>(
            source.Replay,
            () => {
                Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<IO<IO<TSource>>>> inner = source.Prepare();
                return (target, scope, policy) => inner(target, scope, policy).Map(stage => stage.Map(read => read.Map(f)));
            });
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
                Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<IO<IO<Func<TSource, TResult>>>>> function = left.Prepare();
                Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<IO<IO<TSource>>>> argument = right.Prepare();
                return (target, scope, policy) => (function(target, scope, policy), argument(target, scope, policy)).Apply(Combine).As();
            });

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
            .Bind(_ => target.RunInteractiveTransaction(isolation, scoped => Store.Within(scoped, policy, inner, work))));
    }

    public static Operation<T> ReadTransaction<T>(Func<Store, IO<T>> work, IsolationLevel isolation = IsolationLevel.RepeatableRead) {
        Scope inner = new Scope.ReadTransaction(isolation);
        return new(Replay.Once, (target, outer, policy) => (
                Fault.Unless(outer.IsNone, DataReason.Invalid, (Outer: outer, Inner: inner)),
                Fault.Unless(target.Capabilities.HasFlag(StoreCapabilities.InteractiveTransaction), DataReason.Unsupported, (Engine: target.GetType(), Scope: inner)),
                target.Accepts(inner))
            .Apply((_, _, _) => target.RunScope<T>(inner, scoped => Store.Within(scoped, policy, inner, work).Map(IO.pure)).Map(IO.pure))
            .As());
    }

    public static Operation<T> Savepoint<T>(Func<Store, IO<T>> work)
        => new(Replay.Transactional, (target, scope, policy) => scope.Filter(static held => held is Scope.WriteTransaction)
            .ToFin(Fault.Of(DataReason.Unsupported, scope))
            .Bind(held => target.RunSavepoint(scoped => Store.Within(scoped, policy, held, work))));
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
            => new(replay, (target, scope, _) => (Scope.Writable(scope), held).Apply(static (_, value) => value).As().Bind(value => hook(target, value)));

        internal Operation<TResult> Reading<TResult>(Func<StoreInterpreter, TValue, Fin<IO<IO<TResult>>>> hook)
            => new(Replay.Idempotent, (target, _, _) => held.Bind(value => hook(target, value)));
    }
}
