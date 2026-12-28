using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Modeling.Booleans;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class SetOperation {
    public static readonly SetOperation Union = new();
    public static readonly SetOperation Intersection = new();
    public static readonly SetOperation Difference = new();
    public static readonly SetOperation Split = new();

    internal IO<Shapes<T>> Combined<T>(IO<Shapes<T>> union, IO<Shapes<T>> intersection, IO<Shapes<T>> difference) where T : GeometryBase
        => Map(
            union: union,
            intersection: intersection,
            difference: difference,
            split: (from outside in Scopes.Acquired(difference)
                    from inside in Scopes.Acquired(intersection)
                    select new Shapes<T>(outside.Values + inside.Values) {
                        Sources = outside.Sources + inside.Sources, Findings = outside.Findings + inside.Findings,
                    }).BracketFail());
}
