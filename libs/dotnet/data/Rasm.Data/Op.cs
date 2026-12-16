using System.Collections.Generic;
using System.Data;
using System.Globalization;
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

    public static Revision Of(ContentDigest digest) => new(digest.Hex);

    internal static Revision Of(long version) => new(version.ToString(CultureInfo.InvariantCulture));

    internal Option<long> Version => parseLong(_value);

    static partial void ValidateFactoryArguments(ref Fault<DataReason>? validationError, ref string value)
        => validationError = string.IsNullOrWhiteSpace(value) ? Fault.Of(DataReason.Invalid, (Type: typeof(Revision), Value: value)) : null;
}

[MessagePackObject(true)]
[UnionTag<Absent>(0)]
[UnionTag<Exists>(1)]
[UnionTag<Matching>(2)]
[UnionTag<AtVersion>(3)]
public closed record Precondition {
    public sealed record Absent : Precondition;

    public sealed record Exists : Precondition;

    public sealed record Matching(Revision Revision) : Precondition;

    public sealed record AtVersion(long Version) : Precondition;

    public Fin<Unit> Met<TSubject>(Option<Revision> held, TSubject subject)
        => this switch {
            Absent => Fault.Unless(held.IsNone, DataReason.Taken, subject),
            Exists => Fault.Unless(held.IsSome, DataReason.NotFound, subject),
            Matching { Revision: var revision } => Fault.Unless(
                held == Some(revision),
                held.IsSome ? DataReason.Conflict : DataReason.NotFound,
                (Subject: subject, Revision: revision)),
            AtVersion => Fault.Of(DataReason.Unsupported, (Subject: subject, When: this)),
        };

    internal static Op<bool> Deleting(Option<Precondition> when, Func<StoreInterpreter, Fin<IO<IO<bool>>>> hook)
        => Fault.Unless(when.ForAll(static stated => stated is not Absent), DataReason.Invalid, when).Hooked(when.IsNone, (target, _) => hook(target));
}

[MessagePackObject(true)]
public sealed record WriteOutcome<T>(T Value, bool Deduplicated);

[MessagePackObject(true)]
public sealed record Page(Option<string> Prefix = default, Option<string> After = default, Option<int> Limit = default) {
    public Seq<TRow> Over<TRow>(IEnumerable<TRow> rows, Func<TRow, string> key, StringComparison comparison = StringComparison.Ordinal)
        => toSeq(Limit.Fold(
                rows
                    .Where(row => Prefix.ForAll(stated => key(row).StartsWith(stated, comparison)) && After.ForAll(after => string.CompareOrdinal(key(row), after) > 0))
                    .OrderBy(key, StringComparer.Ordinal)
                    .AsEnumerable(),
                static (found, count) => found.Take(count)))
            .Strict();

    internal static Op<Seq<TRow>> Listed<TRow>(Option<Page> page, Func<StoreInterpreter, Page, Fin<IO<IO<Seq<TRow>>>>> hook)
        => Fault
            .Unless(page.Bind(static held => held.Limit).ForAll(static limit => limit >= 1), DataReason.Invalid, page)
            .Hooked(idempotent: true, (target, _) => hook(target, page.IfNone(static () => new Page())));
}

[MessagePackObject(true)]
[UnionTag<ReadTransaction>(0)]
[UnionTag<WriteTransaction>(1)]
[UnionTag<Batch>(2)]
public closed record Scope {
    public sealed record ReadTransaction(IsolationLevel Isolation = IsolationLevel.RepeatableRead) : Scope;

    public sealed record WriteTransaction(IsolationLevel Isolation = IsolationLevel.ReadCommitted) : Scope;

    public sealed record Batch : Scope;
}

public abstract record Op<T> : K<Op, T> {
    protected internal virtual bool IsIdempotent => false;

    protected internal virtual bool IsAtomic => true;

    protected internal abstract Fin<IO<IO<T>>> Plan(StoreInterpreter target, Option<Scope> scope);

    public Op<TOut> Map<TOut>(Func<T, TOut> map) => Op.Map(map, this).As();

    public Op<T> In(Scope scope)
        => new Planned<T>(IsIdempotent, (target, outer) => (
                Fault.Unless(outer.IsNone, DataReason.Invalid, (Outer: outer, Inner: scope)),
                target.Accepts(scope),
                Plan(target, Some(scope)))
            .Apply((_, _, _) => target.RunScope(scope, scoped => Plan(scoped, Some(scope))).Staged())
            .As()) { Atomic = IsAtomic || scope is not Scope.Batch };
}

public sealed record EngineOp<TEngine, T>(bool Idempotent, Func<TEngine, Option<Scope>, Fin<IO<IO<T>>>> Planner) : Op<T> where TEngine : StoreInterpreter {
    protected internal override bool IsIdempotent => Idempotent;

    protected internal override Fin<IO<IO<T>>> Plan(StoreInterpreter target, Option<Scope> scope)
        => target is TEngine engine ? Planner(engine, scope) : Fault.Of(DataReason.Unsupported, (Engine: target.GetType(), Expected: typeof(TEngine), Result: typeof(T)));
}

internal sealed record Planned<T>(bool Idempotent, Func<StoreInterpreter, Option<Scope>, Fin<IO<IO<T>>>> Planner) : Op<T> {
    internal bool Atomic { get; init; } = true;

    protected internal override bool IsIdempotent => Idempotent;

    protected internal override bool IsAtomic => Atomic;

    protected internal override Fin<IO<IO<T>>> Plan(StoreInterpreter target, Option<Scope> scope) => Planner(target, scope);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class Op : Applicative<Op> {
    public static K<Op, TValue> Pure<TValue>(TValue value) => new Planned<TValue>(Idempotent: true, (_, _) => IO.pure(IO.pure(value)));

    public static K<Op, TResult> Map<TSource, TResult>(Func<TSource, TResult> f, K<Op, TSource> ma)
        => new Planned<TResult>(ma.As().IsIdempotent, (target, scope) => ma.As().Plan(target, scope).Map(stage => stage.Map(read => read.Map(f)))) { Atomic = ma.As().IsAtomic };

    public static K<Op, TResult> Apply<TSource, TResult>(K<Op, Func<TSource, TResult>> mf, K<Op, TSource> ma)
        => new Planned<TResult>(mf.As().IsIdempotent && ma.As().IsIdempotent, (target, scope) => (mf.As().Plan(target, scope), ma.As().Plan(target, scope))
            .Apply(static (function, argument) =>
                from functionRead in function
                from argumentRead in argument
                select from apply in functionRead
                       from value in argumentRead
                       select apply(value))
            .As()) { Atomic = mf.As().IsIdempotent && ma.As().IsAtomic };

    public static K<Op, TResult> Apply<TSource, TResult>(K<Op, Func<TSource, TResult>> mf, Memo<Op, TSource> ma) => Apply(mf, ma.Value);
}

public static class Ops {
    public static Op<T> Transaction<T>(Func<Store, IO<T>> work, IsolationLevel isolation = IsolationLevel.ReadCommitted)
        => new Planned<T>(Idempotent: false, (target, scope) => IO.lift(() => work(new Store(target, None, scope))).Flatten().Staged()).In(new Scope.WriteTransaction(isolation));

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
