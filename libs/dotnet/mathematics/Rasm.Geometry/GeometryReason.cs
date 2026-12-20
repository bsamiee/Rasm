using System.Globalization;
using System.Runtime.CompilerServices;

namespace Rasm.Geometry;

// --- [ERRORS] --------------------------------------------------------------------------

public abstract record GeometryReason : Expected, IValidationError<GeometryReason> {
    private GeometryReason(FormattableString description, Option<int> index = default, Option<Error> inner = default)
        : base(string.Format(CultureInfo.InvariantCulture, description.Format, [.. description.GetArguments().Select(Invariant)])
            + index.Map(static at => string.Create(CultureInfo.InvariantCulture, $" at index {at}")).IfNone(""), 0, inner) => Index = index;

    public Option<int> Index { get; }

    private static object? Invariant(object? value)
        => value is ITuple parts
            ? $"({string.Join(", ", Enumerable.Range(0, parts.Length).Select(at => Convert.ToString(Invariant(parts[at]), CultureInfo.InvariantCulture)))})"
            : value;

    public sealed record Cardinality<T>(T Value, Option<int> Index = default) : GeometryReason($"{Value} has the wrong element count", Index);

    public sealed record Order<T>(T Start, T End) : GeometryReason($"{Start} and {End} are out of order");

    public sealed record Shape<T>(T Value, Option<int> Index = default) : GeometryReason($"{Value} has the wrong shape", Index);

    public sealed record Range<T>(T Value, Option<int> Index = default) : GeometryReason($"{Value} is out of range", Index);

    public sealed record Degenerate<T>(T Value, Option<int> Index = default) : GeometryReason($"{Value} is degenerate", Index);

    public sealed record Singular(Vector3D<double> X, Vector3D<double> Y, Vector3D<double> Z, Vector3D<double> Translation)
        : GeometryReason($"The map {(X, Y, Z, Translation)} has no finite inverse");

    public sealed record Distortion(AffineMap Map, double Tolerance) : GeometryReason($"The stretch of {Map} varies by more than {Tolerance}");

    public sealed record Unstable<T>(T Value, Option<Error> Cause = default) : GeometryReason($"No line of thrust fits {Value}", inner: Cause);

    public sealed record Unsolved<T>(T Value, Option<Error> Cause = default) : GeometryReason($"The solver stopped without an answer for {Value}", inner: Cause);

    public static GeometryReason Create(string message) => new Range<string>(message);
}
