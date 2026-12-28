using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Booleans;

namespace Rasm.RhinoCommon.Modeling;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Operands<T>(Seq<T> First, Option<Seq<T>> Second = default) where T : GeometryBase {
    internal Seq<T> Others => Second.IfNone([]);
    internal Seq<T> All => First + Others;
    internal Seq<GeometryBase> Held => [.. All];

    internal Seq<Finding> Findings(SetOperation operation, Shapes<T> made) => made.Findings + made.Unused(operation == SetOperation.Union ? All.Count : First.Count);

    internal IO<TOut> Detached<TOut>(Func<Operands<T>, IO<TOut>> work)
        => Operations.Detached(All, held => work(new(held.Take(First.Count).Strict(), Second.Map(_ => held.Skip(First.Count).Strict()))));

    internal IO<Shapes<T>> PerFirst(Func<T, IO<Seq<T>>> step) => Scopes.Transfer(First.Map(step)).Map(static groups => Shapes<T>.Sourced(groups, static pieces => new Shapes<T>(pieces)));

    internal IO<Shapes<T>> Meet(IO<Seq<T>> union, Func<T, T, IO<Seq<T>>> binary)
        => (Others.Count > 1 ? Scopes.Acquired(union) : IO.pure(Others))
            .Bind(regions => PerFirst(operand => Scopes.Transfer(regions.Map(region => binary(operand, region))).Map(static rows => rows.Flatten().Strict())))
            .Bracket();
}
