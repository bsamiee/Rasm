using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [VALUES] --------------------------------------------------------------------------

internal static partial class Descriptors {
    public static readonly SuppressionDescriptor ForeignNull = new(
        "TNETS0001",
        "MA0191",
        "A delegate, base or interface member another assembly declares annotates its result or `out` parameter as never null, and `!` is the one form that returns null there.");

    public static readonly SuppressionDescriptor GeneratedStatic = new(
        "TNETS0002",
        "CA1000",
        "Thinktecture emits static members on generic types and calls the static validation error factory. Unrelated handwritten members retain the design diagnostic.");

    public static readonly SuppressionDescriptor StaticContract = new(
        "TNETS0003",
        "CA1033",
        "A static abstract method, property or event implemented explicitly is reached through the constrained type parameter.");

    public static readonly SuppressionDescriptor NestedUnionCase = new(
        "TNETS0004",
        "CA1034",
        "The nested type is a declared case of its enclosing union or closed hierarchy.");

    public static readonly SuppressionDescriptor InContract = new(
        "TNETS0005",
        "RCS1242",
        "An override or interface implementation must preserve the in parameter of a contract declared in another assembly.");

    public static readonly SuppressionDescriptor UnionArm = new(
        "TNETS0006",
        "CA1508",
        "A case test reads the value held by a union. Dataflow analysis can treat the test as always matching.");

    public static readonly SuppressionDescriptor NullResult = new(
        "TNETS0007",
        "CA1508",
        "The called member returns null for input it rejects, and dataflow analysis assumes its result is never null.");
}
