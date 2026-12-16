namespace Rasm.Geometry;

// --- [ERRORS] --------------------------------------------------------------------------

public abstract record GeometryError : Expected, IValidationError<GeometryError> {
    private GeometryError(FormattableString description, Option<int> index = default, Option<Error> inner = default)
        : base(FormattableString.Invariant(description) + index.Match(Some: static at => FormattableString.Invariant($" at index {at}"), None: static () => string.Empty), 0, inner)
        => Index = index;

    public Option<int> Index { get; }

    public sealed record Cardinality<T>(T Value, Option<int> Index = default) : GeometryError($"{Value} has the wrong element count", Index);

    public sealed record Order<T>(T Start, T End) : GeometryError($"{Start} and {End} are out of order");

    public sealed record Shape<T>(T Value, Option<int> Index = default) : GeometryError($"{Value} has the wrong shape", Index);

    public sealed record Range<T>(T Value, Option<int> Index = default) : GeometryError($"{Value} is out of range", Index);

    public sealed record Degenerate<T>(T Value, Option<int> Index = default) : GeometryError($"{Value} is degenerate", Index);

    public sealed record Singular(Vector3D<double> X, Vector3D<double> Y, Vector3D<double> Z, Vector3D<double> Translation)
        : GeometryError($"The map {(X, Y, Z, Translation)} has no finite inverse");

    public sealed record Distortion(AffineMap Map, double Tolerance) : GeometryError($"The stretch of {Map} varies by more than {Tolerance}");

    public sealed record Unstable<T>(T Value, Option<Error> Cause = default) : GeometryError($"No line of thrust fits {Value}", inner: Cause);

    public sealed record Unsolved<T>(T Value, Option<Error> Cause = default) : GeometryError($"The solver stopped without an answer for {Value}", inner: Cause);

    public static GeometryError Create(string message) => new Range<string>(message);
}
