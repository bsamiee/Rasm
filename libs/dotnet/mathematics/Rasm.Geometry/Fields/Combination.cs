namespace Rasm.Geometry.Fields;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class Combination {
    public static readonly Combination Union = new(double.PositiveInfinity, double.Min, static operands =>
        from found in operands.Traverse(static bounds => bounds).As()
        from head in found.Head
        select found.Tail.Fold(head, static (held, next) => held.Union(next)));
    public static readonly Combination Intersection = new(double.NegativeInfinity, double.Max, static operands => {
        Seq<Bounds> found = operands.Somes();
        return from head in found.Head
               let extent = found.Tail.Fold((Low: head.Min, High: head.Max), static (held, next) => (held.Low.Upper(next.Min), held.High.Lower(next.Max)))
               let middle = extent.Low / 2d + extent.High / 2d
               from clamped in Bounds.Validated(extent.Low.Lower(middle), extent.High.Upper(middle)).ToOption()
               select clamped;
    });

    internal double Identity { get; }

    [UseDelegateFromConstructor]
    internal partial double Meet(double held, double next);

    [UseDelegateFromConstructor]
    internal partial Option<Bounds> Bounded(Seq<Option<Bounds>> operands);
}
