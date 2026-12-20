using Rasm.Storage.Records;
using SuperLinq;

namespace Rasm.Storage.Remote;

[TypeShape(InferClosedTypePolymorphism = true)]
internal closed record FilterExpression {
    internal sealed record All(Seq<FilterExpression> Terms) : FilterExpression;

    internal sealed record Any(Seq<FilterExpression> Terms) : FilterExpression;

    internal sealed record Not(FilterExpression Term) : FilterExpression;

    internal sealed record Compare(string Column, CompareOp Op, FilterValue Value) : FilterExpression;

    internal sealed record In(string Column, Seq<FilterValue> Values) : FilterExpression;

    internal sealed record IsNull(string Column) : FilterExpression;

    internal static FilterExpression From<T>(Filter<T> filter) where T : class
        => filter.Fold<FilterExpression>(
            static terms => new All(terms),
            static terms => new Any(terms),
            static term => new Not(term),
            static comparison => new Compare(comparison.Column.MemberName, comparison.Op, comparison.Value),
            static members => new In(members.Column.MemberName, members.Values),
            static absent => new IsNull(absent.Column.MemberName));

    internal Fin<Unit> Validate(RemoteLimits limits)
        => SuperEnumerable.TraverseDepthFirst((Node: this, Depth: 1), state => state.Node.Children.Map(child => (Node: child, Depth: state.Depth + 1)))
            .Select((row, index) => Refusal(limits, index, row.Depth, row.Node))
            .FirstOrDefault(static fault => fault.IsSome)
            .Match<Fin<Unit>>(Some: static fault => fault, None: static () => unit);

    private Seq<FilterExpression> Children
        => this switch {
            All { Terms: var terms } => terms,
            Any { Terms: var terms } => terms,
            Not { Term: var term } => [term],
            Compare or In or IsNull => [],
        };

    private static Option<Error> Refusal(RemoteLimits limits, int index, int depth, FilterExpression expression)
        => (index >= limits.MaxFilterNodes, depth > limits.MaxFilterDepth) switch {
            (true, _) => Some<Error>(Fault.Of(StorageReason.Invalid, (Limit: nameof(RemoteLimits.MaxFilterNodes), limits.MaxFilterNodes))),
            (false, true) => Some<Error>(Fault.Of(StorageReason.Invalid, (Limit: nameof(RemoteLimits.MaxFilterDepth), Depth: depth, limits.MaxFilterDepth))),
            (false, false) => expression switch {
                In { Values: var values } when values.Count > limits.MaxInValues
                    => Some<Error>(Fault.Of(StorageReason.Invalid, (Limit: nameof(RemoteLimits.MaxInValues), values.Count, limits.MaxInValues))),
                All or Any or Not or Compare or In or IsNull => None,
            },
        };

    internal Fin<Filter<T>> Bind<T>() where T : class
        => this switch {
            All { Terms: var terms } => terms.Traverse(static term => term.Bind<T>()).As().Map<Filter<T>>(static bound => new Filter<T>.All(bound)),
            Any { Terms: var terms } => terms.Traverse(static term => term.Bind<T>()).As().Map<Filter<T>>(static bound => new Filter<T>.Any(bound)),
            Not { Term: var term } => term.Bind<T>().Map<Filter<T>>(static bound => new Filter<T>.Not(bound)),
            Compare { Column: var column, Op: var op, Value: var value } => ColumnRef<T>.Named(column).Map<Filter<T>>(bound => new Filter<T>.Compare(bound, op, value)),
            In { Column: var column, Values: var values } => ColumnRef<T>.Named(column).Map<Filter<T>>(bound => new Filter<T>.In(bound, values)),
            IsNull { Column: var column } => ColumnRef<T>.Named(column).Map<Filter<T>>(static bound => new Filter<T>.IsNull(bound)),
        };
}
