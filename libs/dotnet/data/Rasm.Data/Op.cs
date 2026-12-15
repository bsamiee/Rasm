using System.Data;
using LanguageExt.Traits.Domain;
using MessagePack;

namespace Rasm.Data;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>]
[ValidationError<Fault<DataReason>>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class Revision : DomainType<Revision, string> {
    public static Fin<Revision> From(string value) => TryCreate(value, out Revision? item, out Fault<DataReason>? fault) ? item : fault;

    public string To() => _value;

    static partial void ValidateFactoryArguments(ref Fault<DataReason>? validationError, ref string value)
        => validationError = string.IsNullOrWhiteSpace(value) ? Fault.Of(DataReason.Invalid, (Type: typeof(Revision), Value: value)) : null;
}

[MessagePackObject(true)]
[UnionTag<Precondition.Absent>(0), UnionTag<Precondition.Exists>(1), UnionTag<Precondition.Matching>(2), UnionTag<Precondition.AtVersion>(3)]
public closed record Precondition {
    public sealed record Absent : Precondition;

    public sealed record Exists : Precondition;

    public sealed record Matching(Revision Revision) : Precondition;

    public sealed record AtVersion(long Version) : Precondition;
}

[MessagePackObject(true)]
[UnionTag(typeof(WriteOutcome<>.Created), 0), UnionTag(typeof(WriteOutcome<>.Deduplicated), 1)]
public closed record WriteOutcome<T>(T Value) {
    public sealed record Created(T Value) : WriteOutcome<T>(Value);

    public sealed record Deduplicated(T Value) : WriteOutcome<T>(Value);
}

[MessagePackObject(true)]
[UnionTag<Scope.ReadTransaction>(0), UnionTag<Scope.WriteTransaction>(1), UnionTag<Scope.Batch>(2)]
public closed record Scope {
    public sealed record ReadTransaction(IsolationLevel Isolation = IsolationLevel.RepeatableRead) : Scope;

    public sealed record WriteTransaction(IsolationLevel Isolation = IsolationLevel.ReadCommitted) : Scope;

    public sealed record Batch : Scope;
}

public abstract record Op<T> : K<Op, T> {
    protected internal virtual bool IsIdempotent => false;

    protected internal abstract Fin<IO<IO<T>>> Plan(StoreInterpreter target, Option<Scope> scope);

    public Op<TOut> Map<TOut>(Func<T, TOut> map) => Op.Map(map, this).As();

    public Op<T> In(Scope scope)
        => new Planned<T>(IsIdempotent, (target, outer) => (
                Fault.Unless(outer.IsNone, DataReason.Invalid, (Outer: outer, Inner: scope)),
                target.Accepts(scope),
                Plan(target, Some(scope)))
            .Apply((_, _, _) => target.RunScope(scope, scoped => Plan(scoped, Some(scope))).Staged())
            .As());
}

internal sealed record Planned<T>(bool Idempotent, Func<StoreInterpreter, Option<Scope>, Fin<IO<IO<T>>>> Planner) : Op<T> {
    protected internal override bool IsIdempotent => Idempotent;

    protected internal override Fin<IO<IO<T>>> Plan(StoreInterpreter target, Option<Scope> scope) => Planner(target, scope);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class Op : Applicative<Op> {
    public static K<Op, TValue> Pure<TValue>(TValue value) => new Planned<TValue>(true, (_, _) => IO.pure(IO.pure(value)));

    public static K<Op, TResult> Map<TSource, TResult>(Func<TSource, TResult> f, K<Op, TSource> ma)
        => new Planned<TResult>(ma.As().IsIdempotent, (target, scope) => ma.As().Plan(target, scope).Map(stage => stage.Map(read => read.Map(f))));

    public static K<Op, TResult> Apply<TSource, TResult>(K<Op, Func<TSource, TResult>> mf, K<Op, TSource> ma)
        => new Planned<TResult>(mf.As().IsIdempotent && ma.As().IsIdempotent, (target, scope) => (mf.As().Plan(target, scope), ma.As().Plan(target, scope))
            .Apply(static (function, argument) =>
                from functionRead in function
                from argumentRead in argument
                select from apply in functionRead
                       from value in argumentRead
                       select apply(value))
            .As());

    public static K<Op, TResult> Apply<TSource, TResult>(K<Op, Func<TSource, TResult>> mf, Memo<Op, TSource> ma) => Apply(mf, ma.Value);
}

public static class Ops {
    public static Op<T> Transaction<T>(Func<Store, IO<T>> work, IsolationLevel isolation = IsolationLevel.ReadCommitted)
        => new Planned<T>(false, (target, scope) => IO.lift(() => work(new Store(target, None, scope))).Flatten().Staged()).In(new Scope.WriteTransaction(isolation));

    extension<TValue>(K<Op, TValue> op) {
        public Op<TValue> As() => (Op<TValue>)op;
    }

    extension<TValue>(Fin<IO<IO<TValue>>> plan) {
        internal Fin<IO<IO<TResult>>> Then<TResult>(Func<TValue, IO<TResult>> read) => plan.Map(stage => stage.Map(held => held.Bind(read)));
    }

    extension<TValue>(IO<TValue> effect) {
        internal IO<IO<TValue>> Staged() => effect.Map(static value => IO.pure(value));
    }

    extension<TValue>(Fin<TValue> held) {
        internal Op<TResult> Hooked<TResult>(bool idempotent, Func<StoreInterpreter, TValue, Fin<IO<IO<TResult>>>> hook)
            => new Planned<TResult>(idempotent, (target, _) => held.Bind(value => hook(target, value)));
    }
}
