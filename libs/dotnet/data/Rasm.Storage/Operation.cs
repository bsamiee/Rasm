using System.Collections.Generic;
using System.Data;

namespace Rasm.Storage;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Replay {
    Pure,
    Once,
    Atomic,
    Idempotent,
    Transactional,
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record Scope {
    public sealed record ReadTransaction(IsolationLevel Isolation = IsolationLevel.RepeatableRead) : Scope;

    public sealed record WriteTransaction(IsolationLevel Isolation = IsolationLevel.ReadCommitted) : Scope;

    public sealed record Batch : Scope;

    internal static Fin<Unit> Writable(Option<Scope> scope) => Fault.Unless(!scope.Exists(static held => held is ReadTransaction), StorageReason.Unsupported, scope);
}

public sealed record Operation<T> : K<Operation, T> {
    private readonly Func<Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<Execution<T>>>> _prepare;

    internal Operation(Replay replay, Func<Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<Execution<T>>>> prepare)
        => (Replay, _prepare) = (replay, prepare);

    internal Operation(Replay replay, Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<Execution<T>>> plan) : this(replay, () => plan) { }

    internal Replay Replay { get; }

    internal Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<Execution<T>>> Prepare() => _prepare();

    public Operation<TResult> Map<TResult>(Func<T, TResult> map) => Transform(plan => plan.Map(map));

    public Operation<TResult> MapFin<TResult>(Func<T, Fin<TResult>> map) => Transform(plan => plan.Then(value => IO.lift(map(value))));

    private Operation<TResult> Transform<TResult>(Func<Execution<T>, Execution<TResult>> transform)
        => new(Replay, () => {
            Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<Execution<T>>> plan = _prepare();
            return (target, scope, policy) => plan(target, scope, policy).Map(transform);
        });

    public Operation<T> In(Scope scope)
        => new(
            (Replay, scope) is (Replay.Transactional, Scope.ReadTransaction or Scope.WriteTransaction) ? Replay.Atomic : Replay,
            () => {
                Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<Execution<T>>> plan = _prepare();
                Option<Scope> ambient = Some(scope);
                return (target, outer, policy) => (
                        Fault.Unless(outer.IsNone, StorageReason.Invalid, (Outer: outer, Inner: scope)),
                        target.Accepts(scope))
                    .Apply(static (_, _) => unit)
                    .As()
                    .Bind(_ => plan(target.ForScopeCheck(scope), ambient, policy))
                    .Map(_ => Execution.Direct(target.RunScope(scope, scoped => plan(scoped, ambient, policy)),
                        scope is Scope.WriteTransaction && Replay is Replay.Atomic or Replay.Transactional ? static value => value is null ? unit : value : null));
            });
}

public sealed class Operation : Applicative<Operation> {
    public static K<Operation, TValue> Pure<TValue>(TValue value)
        => new Operation<TValue>(Replay.Pure, (_, _, _) => Execution.Direct(IO.pure(value)));

    public static K<Operation, TResult> Map<TSource, TResult>(Func<TSource, TResult> f, K<Operation, TSource> ma) => ma.As().Map(f);

    public static K<Operation, TResult> Apply<TSource, TResult>(K<Operation, Func<TSource, TResult>> mf, K<Operation, TSource> ma) {
        Operation<Func<TSource, TResult>> left = mf.As();
        Operation<TSource> right = ma.As();
        return new Operation<TResult>(Together(left.Replay, right.Replay), () => {
            Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<Execution<Func<TSource, TResult>>>> function = left.Prepare();
            Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<Execution<TSource>>> argument = right.Prepare();
            return (target, scope, policy) => (function(target, scope, policy), argument(target, scope, policy))
                .Apply(static (apply, input) => apply.Apply(input, static (map, value) => map(value))).As();
        });
    }

    public static K<Operation, TResult> Apply<TSource, TResult>(K<Operation, Func<TSource, TResult>> mf, Memo<Operation, TSource> ma) => Apply(mf, ma.Value);

    public static Operation<Seq<TResult>> Traverse<TSource, TResult>(IEnumerable<TSource> items, Func<TSource, Operation<TResult>> select) {
        Seq<Operation<TResult>> operations = toSeq(items.Select(select)).Strict();
        return new(operations.Fold(Replay.Pure, static (replay, operation) => Together(replay, operation.Replay)), () => {
            Seq<Func<StoreInterpreter, Option<Scope>, Option<ExecutionPolicy>, Fin<Execution<TResult>>>> plans = operations.Map(static operation => operation.Prepare()).Strict();
            return (target, scope, policy) => plans.Traverse(plan => plan(target, scope, policy)).As().Map(Execution<TResult>.Collect);
        });
    }

    private static Replay Together(Replay left, Replay right)
        => (left, right) switch {
            (Replay.Pure, _) => right,
            (_, Replay.Pure) => left,
            (Replay.Once, _) or (_, Replay.Once) => Replay.Once,
            (Replay.Idempotent, Replay.Idempotent) => Replay.Idempotent,
            _ => Replay.Transactional,
        };

    internal static Operation<T> Write<T>(Replay replay, Func<StoreInterpreter, Fin<Execution<T>>> plan)
        => new(replay, (target, scope, _) => Scope.Writable(scope).Bind(_ => plan(target)));

    public static Operation<T> For<TEngine, T>(Replay replay, Func<TEngine, Option<Scope>, Fin<Execution<T>>> plan) where TEngine : StoreInterpreter
        => new(replay, (target, scope, _) => target is TEngine engine
            ? plan(engine, scope)
            : Fault.Of(StorageReason.Unsupported, (Engine: target.GetType(), Expected: typeof(TEngine), Result: typeof(T))));

    public static Operation<T> Transaction<T>(Func<Store, IO<T>> work, IsolationLevel isolation = IsolationLevel.ReadCommitted, bool replayOnRollback = false) {
        Scope inner = new Scope.WriteTransaction(isolation);
        return new(replayOnRollback ? Replay.Atomic : Replay.Once, (target, outer, policy) => Fault
            .Unless(outer.IsNone, StorageReason.Invalid, (Outer: outer, Inner: inner))
            .Bind(_ => target.RunInteractiveTransaction(isolation, scoped => Store.Within(scoped, policy, inner, work))));
    }

    public static Operation<T> ReadTransaction<T>(Func<Store, IO<T>> work, IsolationLevel isolation = IsolationLevel.RepeatableRead) {
        Scope inner = new Scope.ReadTransaction(isolation);
        return new(Replay.Once, (target, outer, policy) => (
                Fault.Unless(outer.IsNone, StorageReason.Invalid, (Outer: outer, Inner: inner)),
                Fault.Unless(target.Capabilities.HasFlag(StoreCapabilities.InteractiveTransaction), StorageReason.Unsupported, (Engine: target.GetType(), Scope: inner)),
                target.Accepts(inner))
            .Apply((_, _, _) => Execution.Direct(target.RunScope<T>(inner, scoped => Execution.Direct(Store.Within(scoped, policy, inner, work)))))
            .As());
    }

    public static Operation<T> Savepoint<T>(Func<Store, IO<T>> work)
        => new(Replay.Transactional, (target, scope, policy) => scope.Filter(static held => held is Scope.WriteTransaction)
            .ToFin(Fault.Of(StorageReason.Unsupported, scope))
            .Bind(held => target.RunSavepoint(scoped => Store.Within(scoped, policy, held, work))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Operations {
    extension<TValue>(K<Operation, TValue> op) {
        public Operation<TValue> As() => (Operation<TValue>)op;
    }

    extension<TValue>(Fin<Execution<TValue>> plan) {
        internal Fin<Execution<TResult>> Then<TResult>(Func<TValue, IO<TResult>> read) => plan.Map(held => held.Then(read));
    }

    extension<TValue>(Fin<TValue> held) {
        internal Operation<TResult> Writing<TResult>(Replay replay, Func<StoreInterpreter, TValue, Fin<Execution<TResult>>> hook)
            => new(replay, (target, scope, _) => (Scope.Writable(scope), held).Apply(static (_, value) => value).As().Bind(value => hook(target, value)));

        internal Operation<TResult> Reading<TResult>(Func<StoreInterpreter, TValue, Fin<Execution<TResult>>> hook)
            => new(Replay.Idempotent, (target, _, _) => held.Bind(value => hook(target, value)));
    }
}
