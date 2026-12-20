using System.Linq.Expressions;
using LinqToDB.Mapping;

namespace Rasm.Storage.Records;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CompareOp {
    Eq,
    Lt,
    Le,
    Gt,
    Ge,
    Contains,
    StartsWith,
    EndsWith,
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record Filter<T> where T : class {
    public sealed record All(Seq<Filter<T>> Terms) : Filter<T>;

    public sealed record Any(Seq<Filter<T>> Terms) : Filter<T>;

    public sealed record Not(Filter<T> Term) : Filter<T>;

    public sealed record Compare(ColumnRef<T> Column, CompareOp Op, FilterValue Value) : Filter<T>;

    public sealed record In(ColumnRef<T> Column, Seq<FilterValue> Values) : Filter<T>;

    public sealed record IsNull(ColumnRef<T> Column) : Filter<T>;

    public static Filter<T> operator &(Filter<T> left, Filter<T> right) => left is All { Terms: var terms } ? new All(terms.Add(right)) : new All([left, right]);

    public static Filter<T> operator |(Filter<T> left, Filter<T> right) => left is Any { Terms: var terms } ? new Any(terms.Add(right)) : new Any([left, right]);

    public static Filter<T> operator !(Filter<T> term) => new Not(term);

    public TResult Fold<TResult>(Func<Seq<TResult>, TResult> all, Func<Seq<TResult>, TResult> any, Func<TResult, TResult> not, Func<Compare, TResult> compare,
        Func<In, TResult> membership, Func<IsNull, TResult> isNull) {
        return Folded(this).Run();

        Trampoline<TResult> Folded(Filter<T> filter)
            => filter switch {
                All { Terms: var terms } => Folds(terms, []).Bind(results => Trampoline.More(() => Trampoline.Pure(all(results)))),
                Any { Terms: var terms } => Folds(terms, []).Bind(results => Trampoline.More(() => Trampoline.Pure(any(results)))),
                Not { Term: var term } => Trampoline.More(() => Folded(term)).Bind(result => Trampoline.More(() => Trampoline.Pure(not(result)))),
                Compare comparison => Trampoline.Pure(compare(comparison)),
                In members => Trampoline.Pure(membership(members)),
                IsNull absent => Trampoline.Pure(isNull(absent)),
            };

        Trampoline<Seq<TResult>> Folds(Seq<Filter<T>> terms, Seq<TResult> done)
            => terms.Head
                .Map(head => Trampoline.More(() => Folded(head)).Bind(result => Trampoline.More(() => Folds(terms.Tail, done.Add(result)))))
                .IfNone(() => Trampoline.Pure(done));
    }

    public Fin<Expression<Func<T, bool>>> Predicate(MappingSchema mapping) {
        EntityDescriptor entity = mapping.GetEntityDescriptor(typeof(T));
        ParameterExpression row = Expression.Parameter(typeof(T), "row");
        return Fold(
                static bodies => bodies.Traverse(identity).As()
                    .Map(static held => held.Head.Map(first => held.Tail.Fold(first, Expression.AndAlso)).IfNone(static () => Expression.Constant(true))),
                static bodies => bodies.Traverse(identity).As()
                    .Map(static held => held.Head.Map(first => held.Tail.Fold(first, Expression.OrElse)).IfNone(static () => Expression.Constant(false))),
                static body => body.Map<Expression>(Expression.Not),
                comparison => entity.Described(comparison.Column).Bind(column => comparison.Column.Compared(row, column, comparison.Op, comparison.Value, mapping)),
                members => members.Values.IsEmpty
                    ? Expression.Constant(false)
                    : entity.Described(members.Column).Bind(_ => members.Column.Membership(row, members.Values, mapping)),
                absent => entity.Described(absent.Column).Map(_ => StoreMapping.IsNull(absent.Column.Access(row))))
            .Map(body => Expression.Lambda<Func<T, bool>>(body, row));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Filter {
    extension(CompareOp op) {
        internal bool IsOrdered => op is CompareOp.Lt or CompareOp.Le or CompareOp.Gt or CompareOp.Ge;

        internal bool IsTextual => op is CompareOp.Contains or CompareOp.StartsWith or CompareOp.EndsWith;
    }

    public static Filter<T> Compare<T, TValue>(Expression<Func<T, TValue>> member, TValue value, CompareOp op = CompareOp.Eq) where T : class
        => FilterValue.Optioned(value).Match<Filter<T>>(
            Some: held => new Filter<T>.Compare(ColumnRef.Of(member), op, held),
            None: () => op is CompareOp.Eq ? new Filter<T>.IsNull(ColumnRef.Of(member)) : new Filter<T>.Any([]));

    public static Filter<T> In<T, TValue>(Expression<Func<T, TValue>> member, Seq<TValue> values) where T : class
        => (values.Map(static value => FilterValue.Optioned(value)).Strict(), ColumnRef.Of(member)) switch {
            (var lowered, var column) when lowered.Exists(static held => held.IsNone) => lowered.Somes() switch {
                { IsEmpty: true } => new Filter<T>.IsNull(column),
                var present => new Filter<T>.In(column, present) | new Filter<T>.IsNull(column),
            },
            (var lowered, var column) => new Filter<T>.In(column, lowered.Somes()),
        };

    public static Filter<T> IsNull<T, TValue>(Expression<Func<T, TValue>> member) where T : class => IsNull(ColumnRef.Of(member));

    public static Filter<T> IsNull<T>(ColumnRef<T> column) where T : class => new Filter<T>.IsNull(column);
}
