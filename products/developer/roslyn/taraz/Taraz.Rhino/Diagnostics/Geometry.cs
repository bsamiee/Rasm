using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [MODELS] --------------------------------------------------------------------------

internal static partial class Descriptors {
    private const string GeometryCategory = "Geometry";

    public static readonly DiagnosticDescriptor LocationBeforeTwoPoint = Create(
        "TRH0301", GeometryCategory,
        "Set the camera location after switching to two-point perspective",
        "`{0}.ChangeToTwoPointPerspectiveProjection` can adjust the camera position, set the intended location after the projection changes",
        "Changing to two-point perspective can adjust the frustum, camera location and direction. When the position matters, restore it on the same " +
        "viewport on every successful path.");

    public static readonly DiagnosticDescriptor UnsetSentinel = Create(
        "TRH0302", GeometryCategory,
        "Rhino unset values are finite sentinels",
        "`{0}` treats `{1}` as {2}, test for the Rhino sentinel before using it",
        "A finite sentinel can pass a floating-point finiteness test, and `Point3d.DistanceTo` returns zero for an unset point. Recognize the SDK's unset " +
        "result before doing arithmetic or comparing magnitudes. It is valid to test or pass an explicit sentinel.");

    public static readonly DiagnosticDescriptor VectorAngle = Create(
        "TRH0303", GeometryCategory,
        "Use `Vector3d.VectorAngle` for the equivalent angle calculation",
        Replacement,
        "`VectorAngle` unitizes copies of both vectors, returns `RhinoMath.UnsetValue` if either fails and clamps the dot product before taking its arc " +
        "cosine. A bare arc cosine has a different contract.",
        [Fixable]);

    public static readonly DiagnosticDescriptor CurveDirection = Create(
        "TRH0304", GeometryCategory,
        "Compare curve directions with `Curve.DoDirectionsMatch`",
        "Use `{1}` to compare curve directions where `{0}` compares endpoint distances",
        "A closed curve starts and ends at one point, so its matched and crossed endpoint distances are equal and their comparison ignores direction. " +
        "`DoDirectionsMatch` also compares closed curves.");
}
