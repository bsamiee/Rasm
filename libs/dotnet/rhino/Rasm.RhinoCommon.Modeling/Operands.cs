namespace Rasm.RhinoCommon.Modeling;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Operands<T>(Seq<T> First, Option<Seq<T>> Second = default) where T : GeometryBase {
    internal Seq<T> Others => Second.IfNone([]);
    internal Seq<T> All => First + Others;
    internal Seq<GeometryBase> Held => [.. All];

    internal IO<TOut> Detached<TOut>(Func<Operands<T>, IO<TOut>> work)
        => Operations.Detached(All, held => work(new(held.Take(First.Count).Strict(), Second.Map(_ => held.Skip(First.Count).Strict()))));
}
