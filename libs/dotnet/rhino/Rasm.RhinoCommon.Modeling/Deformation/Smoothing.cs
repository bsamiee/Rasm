using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Modeling.Deformation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Smoothing(double Factor) {
    public (bool X, bool Y, bool Z) Axes { get; init; } = (true, true, true);

    public bool FixBoundaries { get; init; } = true;

    public SmoothingCoordinateSystem CoordinateSystem { get; init; }

    public Plane Plane { get; init; } = Plane.WorldXY;

    public Step<Curve> Curves => Smoothed<Curve>(curve => curve.Smooth(Factor, Axes.X, Axes.Y, Axes.Z, FixBoundaries, CoordinateSystem, Plane));

    public Step<Surface> Surfaces => Smoothed<Surface>(surface => surface.Smooth(Factor, Axes.X, Axes.Y, Axes.Z, FixBoundaries, CoordinateSystem, Plane));

    public Step<Mesh> Meshes(int iterations, Seq<int> vertices)
        => Step.Write<Mesh>(mesh =>
            from valid in IO.lift(Validated)
            from count in IO.lift(Fault.Unless(iterations > 0, RhinoReason.OutOfRange, iterations))
            from held in IO.lift(() => mesh.Within(ComponentIndexType.MeshVertex, vertices))
            from smoothed in Calls.Accepted(() => held.IsEmpty
                ? mesh.Smooth(Factor, iterations, Axes.X, Axes.Y, Axes.Z, FixBoundaries, CoordinateSystem, Plane)
                : mesh.Smooth(held, Factor, iterations, Axes.X, Axes.Y, Axes.Z, FixBoundaries, CoordinateSystem, Plane))
            select unit);

    private Fin<Unit> Validated
        => from system in Conversions.Known(CoordinateSystem)
           from factor in Fault.Unless(RhinoMath.IsValidDouble(Factor), RhinoReason.OutOfRange, Factor)
           from frame in Fault.Unless(system is not SmoothingCoordinateSystem.CPlane || Plane.IsValid, RhinoReason.Invalid, Plane)
           select unit;

    private Step<T> Smoothed<T>(Func<T, T?> smooth, [CallerArgumentExpression(nameof(smooth))] string expression = "") where T : GeometryBase
        => Step.Then<T>(copy => IO.lift(Validated).Bind(_ => Calls.Of(() => smooth(copy), expression)), expression);
}
