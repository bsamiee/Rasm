using System.ComponentModel.DataAnnotations;
using MathNet.Numerics;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Station(double Parameter, double Normalized, Plane Frame);

public closed record FrameArray {
    public sealed record Through(Seq<Plane> At) : FrameArray;

    public sealed record Grid(Plane Start, Seq<(Vector3d Step, int Count)> Axes) : FrameArray;

    public sealed record Polar(Plane Start, Line Axis, [property: Range(1, int.MaxValue)] int Count, double Sweep) : FrameArray {
        internal Plane At(double angle) {
            Plane frame = Start;
            return frame.Rotate(angle, Axis.UnitTangent, Axis.From) ? frame : Plane.Unset;
        }
    }

    public sealed record Along(Rail Rail, Spacing Spacing) : FrameArray;

    public sealed record OnSurface(Surface Surface, Seq<GeometryAddress> At) : FrameArray;

    internal Seq<GeometryBase> Guides => this switch {
        Along along => along.Rail.Guides,
        OnSurface grid => [grid.Surface],
        Through or Grid or Polar => [],
    };

    public Fin<Seq<Station>> Stations(Tolerances tolerances)
        => this switch {
            Through through => Indexed(through.At),
            Grid grid =>
                from axes in Calls.Each(grid.Axes, static (axis, index) =>
                    Fault.Unless(axis.Count > 0, RhinoReason.OutOfRange, axis.Count, index)
                        .Bind(_ => Fault.Unless(axis.Step.IsValid, RhinoReason.Invalid, axis.Step, index)).Map(_ => axis))
                let offsets = axes.Fold(Seq(Vector3d.Zero), static (prior, axis) =>
                    toSeq(Range(0, axis.Count)).Bind(at => prior.Map(offset => offset + axis.Step * at)))
                from stations in Indexed(offsets.Map(offset => grid.Start with { Origin = grid.Start.Origin + offset }).Strict())
                select stations,
            Polar polar =>
                from validSweep in Fault.Unless(polar.Count > 0 && RhinoMath.IsValidDouble(polar.Sweep), RhinoReason.OutOfRange, polar)
                from valid in Fault.Unless(polar.Axis.IsValid && polar.Start.IsValid, RhinoReason.Invalid, polar)
                let closed = double.Abs(polar.Sweep) >= double.Tau - tolerances.Angle && tolerances.Matches(polar.Start, polar.At(polar.Sweep % double.Tau))
                let divisions = closed ? polar.Count : polar.Count - 1
                let turn = divisions > 0 ? polar.Sweep / divisions : 0d
                from stations in Indexed(toSeq(Range(0, polar.Count)).Map(index => polar.At(turn * index)).Strict())
                select stations,
            Along { Rail: var rail, Spacing: var spacing } =>
                from at in spacing.Coordinates(tolerances, rail.Path, CurveMeasure.NormalizedLength)
                from frames in rail.Frames(at.Map(static row => row.Parameter))
                from stations in Indexed(frames, at)
                select stations,
            OnSurface { Surface: var surface, At: var at } => Calls.Each(at, (place, index) => surface.Parameter(place, index)
                .Bind(uv => Fault.Unless(surface.FrameAt(uv.X, uv.Y, out Plane frame), RhinoReason.Declined, uv, index).Map(_ => frame))).Bind(static frames => Indexed(frames)),
        };

    public Fin<Seq<(Station Station, Transform Xform)>> Placements(Tolerances tolerances, Plane basis, LawPlacement placement)
        => Stations(tolerances).Bind(stations => Calls.Each(stations, (station, index) => {
            Transform xform = placement.At(basis, station.Frame, station.Normalized);
            return Fault.Unless(xform.IsValid, RhinoReason.Invalid, xform, index).Map(_ => (station, xform));
        }));

    private static Fin<Seq<Station>> Indexed(Seq<Plane> planes, Seq<(double Parameter, double Coordinate)> at = default)
        => Calls.Each(planes, (plane, index) => Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane, index)
            .Map(_ => at.IsEmpty ? new Station(index, planes.Count > 1 ? index / (planes.Count - 1d) : 0d, plane) : new Station(at[index].Parameter, at[index].Coordinate, plane)));
}

public sealed record Arrayed(FrameArray Frames, Plane Basis) : IOperation<GeometryBase, Shapes<GeometryBase>> {
    public LawPlacement Placement { get; init; } = new();

    public IO<Shapes<GeometryBase>> Run(Conditions conditions, GeometryBase subject) => Run(conditions, Seq(subject));

    public IO<Shapes<T>> Run<T>(Conditions conditions, Seq<T> subjects) where T : GeometryBase
        => Calls.OnGeometry([.. subjects, .. Frames.Guides],
            IO.lift(() => Frames.Placements(conditions.Tolerances, Basis, Placement))
                .Bind(placements => Transformed.Copies(subjects, placements.Map(static placed => placed.Xform))));
}

[SmartEnum]
public sealed partial class PointGroup {
    private static readonly Seq<Seq<int>> s_orders = toSeq(Enumerable.Range(0, 4).Permutations()).Map(static order => toSeq(order)).Strict();

    public static readonly PointGroup T = new(Rotations([[1d, 0d, 0d, 0d], [0.5d, 0.5d, 0.5d, 0.5d]], s_orders));
    public static readonly PointGroup Td = new(Reflected(T.Elements, new(1d, -1d, 0d)));
    public static readonly PointGroup Th = new(Reflected(T.Elements, Vector3d.XAxis));
    public static readonly PointGroup O = new(T.Elements + Rotations([[Constants.Sqrt1Over2, Constants.Sqrt1Over2, 0d, 0d]], s_orders));
    public static readonly PointGroup Oh = new(Reflected(O.Elements, Vector3d.XAxis));
    public static readonly PointGroup I = new(T.Elements + Rotations(
        [[Constants.GoldenRatio / 2d, 0d, 1d / (2d * Constants.GoldenRatio), 0.5d]],
        s_orders.Filter(static order => int.IsEvenInteger(new Permutation([.. order]).ToInversions().Index().Count(static step => step.Index != step.Item)))));
    public static readonly PointGroup Ih = new(Reflected(I.Elements, Vector3d.XAxis));

    public Seq<Transform> Elements { get; }

    public Seq<Point3d> Orbit(Tolerances tolerances, Seq<Point3d> seeds) => Conversions.Rows(Point3d.CullDuplicates(from map in Elements from seed in seeds select map * seed, tolerances.Absolute));

    private static Seq<Transform> Rotations(Seq<Seq<double>> seeds, Seq<Seq<int>> orders)
        => (from seed in seeds
            from signs in seed.Traverse(static value => value is 0d ? Seq(0d) : Seq(-value, value)).As()
            from order in orders
            let components = order.Map(index => signs[index]).Strict()
            where components.Find(static component => component is not 0d).Exists(static component => component > 0d)
            select new Quaternion(components[0], components[1], components[2], components[3]))
        .Distinct()
        .Map(static root => Decomposition.Turned(root).ThrowIfFail())
        .Strict();

    private static Seq<Transform> Reflected(Seq<Transform> rotations, Vector3d normal) {
        Transform mirror = Transform.Mirror(Point3d.Origin, normal);
        return rotations + rotations.Map(rotation => mirror * rotation).Strict();
    }
}
