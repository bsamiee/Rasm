using System.Data;
using MessagePack;

namespace Rasm.Data;

// --- [MODELS] --------------------------------------------------------------------------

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

    public Op<T> In(Scope scope) => new Scoped<T>(this, scope);
}

file sealed record Pure<T>(T Value) : Op<T> {
    protected internal override bool IsIdempotent => true;

    protected internal override Fin<IO<IO<T>>> Plan(StoreInterpreter target, Option<Scope> scope) => IO.pure(IO.pure(Value));
}

file sealed record Mapped<TSource, T>(Op<TSource> Source, Func<TSource, T> Project) : Op<T> {
    protected internal override bool IsIdempotent => Source.IsIdempotent;

    protected internal override Fin<IO<IO<T>>> Plan(StoreInterpreter target, Option<Scope> scope)
        => Source.Plan(target, scope).Map(stage => stage.Map(read => read.Map(Project)));
}

file sealed record Applied<TSource, T>(Op<Func<TSource, T>> Function, Op<TSource> Argument) : Op<T> {
    protected internal override bool IsIdempotent => Function.IsIdempotent && Argument.IsIdempotent;

    protected internal override Fin<IO<IO<T>>> Plan(StoreInterpreter target, Option<Scope> scope)
        => (Function.Plan(target, scope), Argument.Plan(target, scope)).Apply(static (function, argument) =>
            from functionRead in function
            from argumentRead in argument
            select from apply in functionRead
                   from value in argumentRead
                   select apply(value)).As();
}

file sealed record Scoped<T>(Op<T> Inner, Scope Scope) : Op<T> {
    protected internal override bool IsIdempotent => Inner.IsIdempotent;

    protected internal override Fin<IO<IO<T>>> Plan(StoreInterpreter target, Option<Scope> scope)
        => scope.Match<Fin<IO<IO<T>>>>(
            Some: outer => Fault.Of(DataReason.Invalid, (Outer: outer, Inner: Scope)),
            None: () => (target.Accepts(Scope), Inner.Plan(target, Some(Scope)))
                .Apply((_, _) => target.RunScope(Scope, scoped => Inner.Plan(scoped, Some(Scope))).Map(static value => IO.pure(value)))
                .As());
}

file sealed record Transacted<T>(Func<Store, IO<T>> Work, Scope.WriteTransaction Write) : Op<T> {
    protected internal override Fin<IO<IO<T>>> Plan(StoreInterpreter target, Option<Scope> scope)
        => scope.Match<Fin<IO<IO<T>>>>(
            Some: outer => Fault.Of(DataReason.Invalid, (Outer: outer, Inner: Write)),
            None: () => target.Accepts(Write).Map(_ => target
                .RunScope<T>(Write, scoped => Work(new Store(scoped, None, Some<Scope>(Write))).Map(static value => IO.pure(value)))
                .Map(static value => IO.pure(value))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class Op : Applicative<Op> {
    public static K<Op, TValue> Pure<TValue>(TValue value) => new Pure<TValue>(value);

    public static K<Op, TResult> Map<TSource, TResult>(Func<TSource, TResult> f, K<Op, TSource> ma) => new Mapped<TSource, TResult>(ma.As(), f);

    public static K<Op, TResult> Apply<TSource, TResult>(K<Op, Func<TSource, TResult>> mf, K<Op, TSource> ma) => new Applied<TSource, TResult>(mf.As(), ma.As());

    public static K<Op, TResult> Apply<TSource, TResult>(K<Op, Func<TSource, TResult>> mf, Memo<Op, TSource> ma) => new Applied<TSource, TResult>(mf.As(), ma.Value.As());
}

public static class Ops {
    public static Op<T> Transaction<T>(Func<Store, IO<T>> work, IsolationLevel isolation = IsolationLevel.ReadCommitted) => new Transacted<T>(work, new Scope.WriteTransaction(isolation));

    extension<TValue>(K<Op, TValue> op) {
        public Op<TValue> As() => (Op<TValue>)op;

        public static Op<TValue> operator +(K<Op, TValue> value) => value.As();
    }
}
