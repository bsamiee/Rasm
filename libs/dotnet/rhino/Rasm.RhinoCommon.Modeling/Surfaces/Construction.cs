using Rasm.RhinoCommon.Modeling.Curves;
using Rhino.Geometry.Collections;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class SurfaceDirection {
    public static readonly SurfaceDirection U = new(0, static surface => surface.KnotsU, static (surface, degree) => surface.IncreaseDegreeU(degree));
    public static readonly SurfaceDirection V = new(1, static surface => surface.KnotsV, static (surface, degree) => surface.IncreaseDegreeV(degree));

    public int Index { get; }

    public SurfaceDirection Across => this == U ? V : U;

    public Interval Domain(Surface surface) => surface.Domain(Index);

    [UseDelegateFromConstructor]
    public partial NurbsSurfaceKnotList Knots(NurbsSurface surface);

    [UseDelegateFromConstructor]
    public partial bool IncreaseDegree(NurbsSurface surface, int degree);
}

[ComplexValueObject]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class PointGrid {
    public Seq<Point3d> Points { get; }

    public int UCount { get; }

    public int VCount => Points.Count / UCount;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref Seq<Point3d> points, ref int uCount)
        => validationError = uCount >= 2 && points.Count / uCount >= 2 && points.Count % uCount is 0
            ? null
            : Fault.Of(RhinoReason.OutOfRange, (Points: points.Count, UCount: uCount));
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record PointSurface {
    public sealed record Through(bool UClosed, bool VClosed) : PointSurface;

    public sealed record ControlPoints : PointSurface;
}

[ComplexValueObject(SkipToString = true)]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class HermiteGrid {
    public AscendingParameters U { get; }

    public AscendingParameters V { get; }

    public Seq<(Point3d Point, Vector3d UTangent, Vector3d VTangent, Vector3d Twist)> Stations { get; }

    static partial void ValidateFactoryArguments(
        ref Fault<RhinoReason>? validationError, ref AscendingParameters u, ref AscendingParameters v, ref Seq<(Point3d Point, Vector3d UTangent, Vector3d VTangent, Vector3d Twist)> stations)
        => validationError = stations.Count == (long)u.Values.Count * v.Values.Count
            ? null
            : Fault.Of(RhinoReason.OutOfRange, (Stations: stations.Count, UCount: u.Values.Count, VCount: v.Values.Count));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SurfaceConstruction {

    // --- [FROM_POINTS]

    public static IO<NurbsSurface> FromPoints(PointGrid grid, int uDegree, int vDegree, PointSurface method)
        => method.Switch(
            (Grid: grid, U: uDegree, V: vDegree),
            through: static (at, through) => Products.Of(() => NurbsSurface.CreateThroughPoints(at.Grid.Points, at.Grid.UCount, at.Grid.VCount, at.U, at.V, through.UClosed, through.VClosed)),
            controlPoints: static (at, _) => Products.Of(() => NurbsSurface.CreateFromPoints(at.Grid.Points, at.Grid.UCount, at.Grid.VCount, at.U, at.V)));

    // --- [HERMITE]

    public static IO<NurbsSurface> Hermite(HermiteGrid grid)
        => (from hermite in use(() => new HermiteSurface(grid.U.Values.Count, grid.V.Values.Count))
            from filled in IO.lift(() => {
                grid.U.Values.ForEach((parameter, index) => hermite.SetUParameterAt(index, parameter));
                grid.V.Values.ForEach((parameter, index) => hermite.SetVParameterAt(index, parameter));
                grid.Stations.ForEach((station, index) => {
                    (int u, int v) = int.DivRem(index, grid.V.Values.Count);
                    hermite.SetPointAt(u, v, station.Point);
                    hermite.SetUTangentAt(u, v, station.UTangent);
                    hermite.SetVTangentAt(u, v, station.VTangent);
                    hermite.SetTwistAt(u, v, station.Twist);
                });
            })
            from surface in Products.Of(hermite.ToNurbsSurface)
            select surface).Bracket();

    // --- [REFITTING]

    public static IO<(NurbsSurface A, NurbsSurface B)> MakeCompatible(Surface a, Surface b)
        => from answered in Products.Accepted(() => (NurbsSurface.MakeCompatible(a, b, out NurbsSurface first, out NurbsSurface second), (First: first, Second: second)), nameof(NurbsSurface.MakeCompatible))
           from pair in Products.Transfer(Seq(Products.Of(() => answered.First, nameof(NurbsSurface.MakeCompatible)), Products.Of(() => answered.Second, nameof(NurbsSurface.MakeCompatible))))
           select (pair[0], pair[1]);

    // --- [REVOLUTION]

    public static IO<RevSurface> Hyperboloid(Plane frame, double waist, double axial, Interval span)
        => Products.Of(() => RevSurface.Create(
            new Line(frame.PointAt(waist, waist * span.T0, axial * span.T0), frame.PointAt(waist, waist * span.T1, axial * span.T1)),
            new Line(frame.Origin, frame.ZAxis, 1d)));
}
