using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Input;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Styling;

namespace Rasm.RhinoCommon.Widgets;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum CurveSnaps {
    None = (int)rasm_rhino_snap_curve_flags.none,
    Near = (int)rasm_rhino_snap_curve_flags.near,
    Tangent = (int)rasm_rhino_snap_curve_flags.tangent,
    Perpendicular = (int)rasm_rhino_snap_curve_flags.perpendicular,
    Quadrant = (int)rasm_rhino_snap_curve_flags.quadrant,
    Drawn = (int)rasm_rhino_snap_curve_flags.drawn,
}

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class Axes {
    public static readonly Axes X = new(1u);
    public static readonly Axes Y = new(2u);
    public static readonly Axes XY = new(X.Mask | Y.Mask);
    public static readonly Axes Z = new(4u);
    public static readonly Axes ZX = new(Z.Mask | X.Mask);
    public static readonly Axes YZ = new(Y.Mask | Z.Mask);
    public static readonly Axes XYZ = new(XY.Mask | Z.Mask);

    internal uint Mask { get; }

    internal Seq<Vector3d> Along(Plane plane)
        => Seq((X.Mask, Axis: plane.XAxis), (Y.Mask, Axis: plane.YAxis), (Z.Mask, Axis: plane.ZAxis)).Filter(row => (Mask & row.Mask) is not 0u).Map(static row => row.Axis);
}

[SmartEnum]
public sealed partial class CurveExtent {
    public static readonly CurveExtent Segment = new(rasm_rhino_snap_curve_extent.segment);
    public static readonly CurveExtent Infinite = new(rasm_rhino_snap_curve_extent.infinite);
    public static readonly CurveExtent Ray = new(rasm_rhino_snap_curve_extent.ray);

    internal rasm_rhino_snap_curve_extent Lowered { get; }
}

public sealed record Rail(Either<Curve, Primitive.Path> Shape, Scalar From, Scalar To) {
    public ScaleCurve Scaling { get; init; } = new ScaleCurve.Linear();
    public bool ByLength { get; init; } = true;

    // --- [PLACES]

    internal Fin<Curve> Shaped(ScalarScope scope)
        => Shape.Match(
            Left: static curve => curve,
            Right: path => path.Through.Map(place => place.Value(scope)).Strict() switch {
                { Count: < 2 } through => Fault.Of(RhinoReason.Missing, through.Count),
                var through when path.Degree > 1 => Optional(Curve.CreateInterpolatedCurve(through, path.Degree)).ToFin(Fault.Of(RhinoReason.Declined, path.Degree)),
                var through => new PolylineCurve(through),
            });

    internal Fin<double> Share(ScalarScope scope, double value)
        => (Scaling, From.Value(scope), To.Value(scope)) switch {
            (ScaleCurve.Log, > 0d and var from, > 0d and var to) when value > 0d && from != to => double.Log(value / from) / double.Log(to / from),
            (ScaleCurve.Linear, var from, var to) when from != to => (value - from) / (to - from),
            (ScaleCurve.Log or ScaleCurve.Linear, _, _) => 0d,
            (ScaleCurve.SymmetricLog or ScaleCurve.Power or ScaleCurve.Periodic, _, _) => Fault.Of(RhinoReason.Unsupported, Scaling),
        };

    internal Fin<double> Valued(ScalarScope scope, double share)
        => (Scaling, From.Value(scope), To.Value(scope)) switch {
            (ScaleCurve.Log, > 0d and var from, > 0d and var to) => from * double.Pow(to / from, share),
            (ScaleCurve.Linear, var from, var to) => from + (to - from) * share,
            (ScaleCurve.Log or ScaleCurve.Linear, var from, _) => from,
            (ScaleCurve.SymmetricLog or ScaleCurve.Power or ScaleCurve.Periodic, _, _) => Fault.Of(RhinoReason.Unsupported, Scaling),
        };

    internal Fin<Plane> At(ScalarScope scope, double value)
        => from curve in Shaped(scope)
           from share in Share(scope, value)
           let parameter = Parameter(curve, double.Clamp(share, 0d, 1d))
           let tangent = curve.TangentAt(parameter)
           let across = Vector3d.CrossProduct(Vector3d.ZAxis, tangent)
           select new Plane(curve.PointAt(parameter), tangent, across.IsTiny() ? Vector3d.CrossProduct(Vector3d.YAxis, tangent) : across);

    internal Fin<double> Closest(ScalarScope scope, Point3d to)
        => from curve in Shaped(scope)
           from parameter in curve.ClosestPoint(to, out double found) ? Fin.Succ(found) : Fault.Of(RhinoReason.Declined, to)
           from value in Valued(scope, ByLength ? curve.GetLength(new Interval(curve.Domain.T0, parameter)) / curve.GetLength() : curve.Domain.NormalizedParameterAt(parameter))
           select value;

    private double Parameter(Curve curve, double share) => ByLength && curve.NormalizedLengthParameter(share, out double parameter) ? parameter : curve.Domain.ParameterAt(share);
}

public closed record Motion {
    public abstract Bound By { get; init; }
    public Seq<(Scalar From, Scalar To)> Spans { get; init; }
    public Option<ScalarPoint> Origin { get; init; }
    public bool GripFrame { get; init; }

    public sealed record Translate(Bound By, Plane Plane, Axes Axes) : Motion;

    public sealed record Rotate(Bound By, Plane Plane) : Motion {
        public Axes Axes { get; init; } = Axes.Z;
    }

    public sealed record Scale(Bound By, Plane Plane, Axes Axes) : Motion;

    public sealed record Along(Bound By, Rail Rail) : Motion {
        public bool FollowsTangent { get; init; }
    }

    public Motion Times(Scalar factor)
        => this with { Spans = BoundComponents.For(By).Bind(codec => codec.Rows(By)).Map(rows => rows.Map(row => (factor * row.Range.T0, factor * row.Range.T1))).IfFail(Seq<(Scalar, Scalar)>()) };

    internal Plane Frame
        => this switch {
            Translate { Plane: var plane } => plane,
            Rotate { Plane: var plane } => plane,
            Scale { Plane: var plane } => plane,
            Along => Plane.WorldXY,
        };

    // --- [PLACEMENT]

    private Fin<Seq<(Interval Range, double Value)>> Held(ScalarScope scope)
        => BoundComponents.For(By).Bind(codec => codec.Rows(By)).Map(rows => rows.Map((row, index) => (row.Range, Value: scope.Component(By, index))));

    private double Mapped(ScalarScope scope, int index, Interval range, double value)
        => Spans.At(index).Map(span => span.From.Value(scope) + (span.To.Value(scope) - span.From.Value(scope)) * range.Length switch {
            0d => 0d,
            var length => (value - range.T0) / length,
        }).IfNone(value);

    private double Slope(ScalarScope scope, int index, Interval range)
        => Spans.At(index).Map(span => (span.To.Value(scope) - span.From.Value(scope)) / range.Length).Filter(static slope => double.IsFinite(slope) && slope is not 0d).IfNone(1d);

    internal Fin<Transform> Placed(ScalarScope scope)
        => Held(scope).Bind(held => this switch {
            Translate { Plane: var plane, Axes: var axes } => Transform.Translation(axes.Along(plane)
                .Zip(held.Map((row, index) => Mapped(scope, index, row.Range, row.Value)))
                .Fold(Vector3d.Zero, static (offset, pair) => offset + pair.First * pair.Second)),
            Rotate { Plane: var plane, Axes: var axes } => held.Head.Map(row => Transform.Rotation(
                Mapped(scope, 0, row.Range, row.Value), axes.Along(plane).Head.IfNone(plane.ZAxis), Origin.Map(origin => origin.Value(scope)).IfNone(plane.Origin)))
                .ToFin(Fault.Of(RhinoReason.Missing, By.Key)),
            Scale { Plane: var plane, Axes: var axes } => Scaled(plane, axes, held.Map((row, index) => Mapped(scope, index, row.Range, row.Value))),
            Along { Rail: var rail, FollowsTangent: true } => from row in held.Head.ToFin(Fault.Of(RhinoReason.Missing, By.Key))
                                                              from frame in rail.At(scope, Mapped(scope, 0, row.Range, row.Value))
                                                              select Transform.PlaneToPlane(Plane.WorldXY, frame),
            Along { Rail: var rail } => from row in held.Head.ToFin(Fault.Of(RhinoReason.Missing, By.Key))
                                        from frame in rail.At(scope, Mapped(scope, 0, row.Range, row.Value))
                                        select Transform.Translation(frame.Origin - Point3d.Origin),
        });

    private static Transform Scaled(Plane plane, Axes axes, Seq<double> factors)
        => Transform.Scale(plane, Factor(axes, Axes.X, factors), Factor(axes, Axes.Y, factors), Factor(axes, Axes.Z, factors));

    private static double Factor(Axes axes, Axes axis, Seq<double> factors)
        => (axes.Mask & axis.Mask) switch {
            0u => 1d,
            _ => factors.At(System.Numerics.BitOperations.PopCount(axes.Mask & (axis.Mask - 1u))).IfNone(1d),
        };

    internal Fin<Seq<double>> Moved(ScalarScope scope, Point3d start, Point3d end)
        => Held(scope).Bind(held => this switch {
            Translate { Plane: var plane, Axes: var axes } => axes.Along(plane)
                .Zip(held)
                .Map((pair, index) => pair.Second.Value + (end - start) * pair.First / Slope(scope, index, pair.Second.Range)),
            Rotate { Plane: var plane, Axes: var axes } => from row in held.Head.ToFin(Fault.Of(RhinoReason.Missing, By.Key))
                                                           let axis = axes.Along(plane).Head.IfNone(plane.ZAxis)
                                                           let center = Origin.Map(origin => origin.Value(scope)).IfNone(plane.Origin)
                                                           select Seq(row.Value + Vector3d.VectorAngle(start - center, end - center, new Plane(center, axis)) / Slope(scope, 0, row.Range)),
            Scale { Plane: var plane } => (start - plane.Origin).Length switch {
                0d => held.Map(static row => row.Value),
                var reach => held.Map(row => row.Value * (end - plane.Origin).Length / reach),
            },
            Along { Rail: var rail } => from row in held.Head.ToFin(Fault.Of(RhinoReason.Missing, By.Key))
                                        from value in rail.Closest(scope, end)
                                        let origin = Spans.At(0).Map(span => span.From.Value(scope)).IfNone(row.Range.T0)
                                        select (row.Range.T0 + (value - origin) / Slope(scope, 0, row.Range)).Cons(held.Tail.Map(static rest => rest.Value)),
        });

    // --- [TIMING]

    private static readonly Seq<(Easing Easing, rasm_rhino_easing Lowered)> s_easings = [
        (Easing.Linear, rasm_rhino_easing.linear),
        (Easing.EaseIn, rasm_rhino_easing.ease_in),
        (Easing.EaseOut, rasm_rhino_easing.ease_out),
        (Easing.EaseInOut, rasm_rhino_easing.ease_in_out),
    ];

    internal static Fin<rasm_rhino_transition> Timed(TimingCurve timing, bool lessMotion)
        => (timing, lessMotion) switch {
            (_, true) or (TimingCurve.Instant, _) => new rasm_rhino_transition(),
            (TimingCurve.Eased { Length: var length, Easing: var easing }, _) => new rasm_rhino_transition {
                seconds = length.TotalSeconds,
                easing = s_easings.Find(row => row.Easing == easing).Map(static row => row.Lowered).IfNone(rasm_rhino_easing.bezier),
                x1 = easing.X1,
                y1 = easing.Y1,
                x2 = easing.X2,
                y2 = easing.Y2,
            },
            (TimingCurve.Spring or TimingCurve.Decay, _) => Fault.Of(RhinoReason.Unsupported, timing),
        };
}

public sealed record Drag(params Seq<Motion> Motions) {
    private static readonly Guide s_guide = new();

    public Guide Guide { get; init; } = s_guide;
    public Option<ScalarPoint> Base { get; init; }
    public Option<double> Distance { get; init; }
    public Seq<(Scalar Low, Scalar High)> Limits { get; init; }
    public Seq<(Scalar When, Bound Of)> Joins { get; init; }
    public Seq<Scalar> Snaps { get; init; }
    public Seq<Point3d> SnapPoints { get; init; }
    public Seq<SnapCurve> SnapCurves { get; init; }
    public Seq<Point3d> ConstructionPoints { get; init; }
    public Seq<Guid> Previews { get; init; }
    public Option<Bound> Pressure { get; init; }

    public static implicit operator Drag(Motion motion) => new(motion);

    public Drag Under(Drag shared)
        => this with {
            Guide = Guide == s_guide ? shared.Guide : Guide,
            Base = Base | shared.Base,
            Distance = Distance | shared.Distance,
            Limits = Limits + shared.Limits,
            Joins = Joins + shared.Joins,
            Snaps = Snaps + shared.Snaps,
            SnapPoints = SnapPoints + shared.SnapPoints,
            SnapCurves = SnapCurves + shared.SnapCurves,
            ConstructionPoints = ConstructionPoints + shared.ConstructionPoints,
            Previews = Previews + shared.Previews,
            Pressure = Pressure | shared.Pressure,
        };

    // --- [WRITES]

    internal Fin<Seq<IO<Unit>>> Written(ScalarScope scope, Point3d start, Point3d end, EditPhase phase)
        => Motions.Traverse(static motion => BoundComponents.For(motion.By).Map(codec => (Motion: motion, Codec: codec))).As()
            .Bind(held => held.Zip(held.Scan(0, static (offset, row) => offset + row.Codec.Count))
                .Traverse(row => from values in row.First.Motion.Moved(scope, start, end)
                                 from rows in row.First.Codec.Rows(row.First.Motion.By)
                                 from write in row.First.Codec.Written(row.First.Motion.By, values.Map((value, index) => Limited(scope, row.Second + index, rows.At(index), value)).ToArray(), phase)
                                 select write)
                .As());

    private double Limited(ScalarScope scope, int component, Option<(Interval Range, Interval Soft, double Increment, double Origin, Option<double> Resting, ReadoutFormat Format, rasm_rhino_component_flags Flags)> row, double value)
        => Limits.At(component)
            .Map(limit => (Low: limit.Low.Value(scope), High: limit.High.Value(scope)))
            .Fold(row.Map(held => double.Clamp(value, held.Range.Min, held.Range.Max)).IfNone(value), static (held, limit) => double.Clamp(held, limit.Low, double.Max(limit.Low, limit.High)));
}

public sealed record SnapCurve(Rail Rail) {
    public CurveExtent Extent { get; init; } = CurveExtent.Segment;
    public CurveSnaps Snaps { get; init; } = CurveSnaps.Near;
    public Inference Inference { get; init; }
}
