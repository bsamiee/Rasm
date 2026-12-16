using System.Data;

namespace Rasm.Data;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Replay {
    Once,
    Atomic,
    Idempotent,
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
    internal Operation(Replay replay, Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<IO<IO<T>>>> plan) => (Replay, Plan) = (replay, plan);

    internal Replay Replay { get; init; }

    internal Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<IO<IO<T>>>> Plan { get; }

    public Operation<TOut> Map<TOut>(Func<T, TOut> map) => Operation.Map(map, this).As();

    public Operation<T> In(Scope scope)
        => new(
            (Replay, scope) switch {
                (Replay.Once, Scope.ReadTransaction or Scope.WriteTransaction) => Replay.Atomic,
                (Replay.Once, Scope.Batch) => Replay.Once,
                (Replay.Atomic, Scope.ReadTransaction or Scope.WriteTransaction or Scope.Batch) => Replay.Atomic,
                (Replay.Idempotent, Scope.ReadTransaction or Scope.WriteTransaction or Scope.Batch) => Replay.Idempotent,
            },
            (target, outer, policy) => (
                    Fault.Unless(outer.IsNone, DataReason.Invalid, (Outer: outer, Inner: scope)),
                    target.Accepts(scope),
                    Plan(target, Some(scope), policy))
                .Apply((_, _, _) => target.RunScope(scope, scoped => Plan(scoped, Some(scope), policy)).Staged())
                .As());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class Operation : Applicative<Operation> {
    public static K<Operation, TValue> Pure<TValue>(TValue value) => new Operation<TValue>(Replay.Idempotent, (_, _, _) => IO.pure(IO.pure(value)));

    public static K<Operation, TResult> Map<TSource, TResult>(Func<TSource, TResult> f, K<Operation, TSource> ma) {
        Operation<TSource> source = ma.As();
        return new Operation<TResult>(source.Replay, (target, scope, policy) => source.Plan(target, scope, policy).Map(stage => stage.Map(read => read.Map(f))));
    }

    public static K<Operation, TResult> Apply<TSource, TResult>(K<Operation, Func<TSource, TResult>> mf, K<Operation, TSource> ma) {
        Operation<Func<TSource, TResult>> left = mf.As();
        Operation<TSource> right = ma.As();
        return new Operation<TResult>(
            (left.Replay, right.Replay) switch {
                (Replay.Idempotent, Replay.Idempotent) => Replay.Idempotent,
                (Replay.Idempotent, Replay.Atomic) or (Replay.Atomic, Replay.Idempotent) => Replay.Atomic,
                (Replay.Atomic, Replay.Atomic)
                    or (Replay.Once, Replay.Once or Replay.Atomic or Replay.Idempotent)
                    or (Replay.Atomic or Replay.Idempotent, Replay.Once) => Replay.Once,
            },
            (target, scope, policy) => (left.Plan(target, scope, policy), right.Plan(target, scope, policy))
                .Apply(static (function, argument) =>
                    from functionRead in function
                    from argumentRead in argument
                    select from apply in functionRead
                           from value in argumentRead
                           select apply(value))
                .As());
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

    extension<TValue>(IO<TValue> effect) {
        internal IO<IO<TValue>> Staged() => effect.Map(static value => IO.pure(value));
    }

    extension<TValue>(Fin<TValue> held) {
        internal Operation<TResult> Writing<TResult>(Replay replay, Func<StoreInterpreter, TValue, Fin<IO<IO<TResult>>>> hook)
            => new(replay, (target, scope, _) => Scope.Writable(scope).Bind(_ => held).Bind(value => hook(target, value)));

        internal Operation<TResult> Reading<TResult>(Func<StoreInterpreter, TValue, Fin<IO<IO<TResult>>>> hook)
            => new(Replay.Idempotent, (target, _, _) => held.Bind(value => hook(target, value)));
    }
}
