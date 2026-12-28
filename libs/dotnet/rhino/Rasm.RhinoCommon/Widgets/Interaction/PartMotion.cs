using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Skia.Motion;
using Rasm.Skia.Styling;

namespace Rasm.RhinoCommon.Widgets.Interaction;

// --- [TYPES] ---------------------------------------------------------------------------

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

    internal bool Single => uint.IsPow2(Mask);

    internal Seq<T> Of<T>(T x, T y, T z) => toSeq(Seq(x, y, z).AsEnumerable().Where((_, index) => (Mask & (1u << index)) is not 0u)).Strict();

    internal Seq<Vector3d> Along(Plane plane) => Of(plane.XAxis, plane.YAxis, plane.ZAxis);
}

public closed record PartMotion {
    public sealed record Translate(Bound By, Plane Plane, Axes Axes) : PartMotion;

    public sealed record Rotate(Bound By, Plane Plane) : PartMotion {
        public Axes Axes { get; init; } = Axes.Z;

        internal Option<Circle> Turning(ScalarScope scope, Point3d at)
            => Framed(scope).ToOption().Bind<Circle>(frame => Orbit(new Line(frame.Origin, Axes.Along(frame)[0]), at)
                is GuideConstraint.OnCircle circle ? circle.Circle : None);
    }

    public sealed record Scale(Bound By, Plane Plane, Axes Axes) : PartMotion;

    public sealed record Along(Bound By, Track Track) : PartMotion {
        public bool FollowsTangent { get; init; }
    }

    public sealed record Outward(Bound By, Track Track, Plane Plane) : PartMotion {
        public bool FollowsTangent { get; init; }

        internal Fin<Plane> Station(ScalarScope scope, Option<Point3d> touched)
            => Track.OnCurve(scope, curve => {
                Point3d anchor = (touched || Origin.Map(at => at.Value(scope))).IfNone(Plane.Origin);
                return from parameter in curve.ClosestPoint(anchor, out double at) ? Fin.Succ(at) : Fault.Of(RhinoReason.Declined, anchor)
                       let tangent = curve.TangentAt(parameter)
                       let across = Vector3d.CrossProduct(tangent, Plane.ZAxis).IsTiny() ? Plane.XAxis : Plane.ZAxis
                       from station in Conversions.Present(new Plane(curve.PointAt(parameter), tangent, across)).ToFin(Fault.Of(RhinoReason.Declined, anchor))
                       select station;
            });
    }

    private static readonly FrozenDictionary<Easing, rhino_easing> s_easings = Seq<(Easing Curve, rhino_easing Style)>(
        (Easing.Linear, rhino_easing.linear),
        (Easing.EaseIn, rhino_easing.ease_in),
        (Easing.EaseOut, rhino_easing.ease_out),
        (Easing.EaseInOut, rhino_easing.ease_in_out)).ToFrozenDictionary(static named => named.Curve, static named => named.Style);

    private static readonly TimingCurve s_reduced = new Timing().At(MotionLevel.Less).Fade;

    public abstract Bound By { get; init; }
    public Seq<(Scalar From, Scalar To)> Spans { get; init; }
    public Option<ScalarPoint> Origin { get; init; }
    public bool GripFrame { get; init; }
    public bool Ruled { get; init; } = true;

    public PartMotion Times(Scalar factor)
        => factor is Scalar.Constant { Amount: 1d } ? this : this with {
            Spans = (Spans + By.Rows.Map(rows => rows.Skip(Spans.Count).Map(static row => (From: (Scalar)row.Finite.T0, To: (Scalar)row.Finite.T1))).IfFail([]))
                .Map(span => (From: factor * span.From, To: factor * span.To)).Strict(),
        };

    internal IO<PartMotion> Captured(ScalarScope scope) {
        PartMotion stable = this with {
            Origin = Origin.Map(place => (ScalarPoint)place.Value(scope)),
            Spans = Spans.Map(span => (From: (Scalar)span.From.Value(scope), To: (Scalar)span.To.Value(scope))).Strict(),
        };
        return stable switch {
            Along along => along.Track.Captured(scope).Map<PartMotion>(track => along with { Track = track }),
            Outward outward => outward.Track.Captured(scope).Map<PartMotion>(track => outward with { Track = track }),
            Translate or Rotate or Scale => IO.pure(stable),
        };
    }

    private (Plane Frame, Axes Axes) Basis
        => this switch {
            Translate move => (move.Plane, move.Axes),
            Rotate turn => (turn.Plane, turn.Axes),
            Scale scale => (scale.Plane, scale.Axes),
            Along => (Plane.WorldXY, Axes.X),
            Outward outward => (outward.Plane, Axes.Z),
        };

    internal Plane Frame => Basis.Frame;

    internal bool MovesPlane => By is Bound<Plane> && this is Translate or Rotate or Scale;

    internal bool TurnsAboutOrigin => By is Bound<Plane> && this is Rotate { Origin.IsSome: true };

    // --- [TRACKS]

    private Option<TrackMapping> Map(ComponentRow row, int index)
        => Spans.At(index).Map(span => new TrackMapping(row.Scale.Curve, row.Finite, span.From, span.To));

    internal Scalar Mapped(ComponentRow row, Scalar value, int index = 0)
        => Map(row, index).Map(mapping => mapping.Forward(value)).IfNone(value);

    internal Option<Track> Calibration(Track track, ComponentRow row)
        => Map(row, 0).Match(Some: map => Conversions.Present(map.Variable, track.Calibrated(map)), None: () => Some(track));

    internal Scalar Pace
        => (from span in Spans.Head
            from row in By.Rows.ToOption().Bind(static rows => rows.Head)
            where double.IsNormal(row.Finite.Length)
            let slope = (span.To - span.From) / row.Finite.Length
            let pace = slope.Max(-slope)
            select (pace > 0d).Choose(pace, 1d)).IfNone(1d);

    // --- [PLACEMENT]

    private Fin<Seq<(int Index, Option<TrackMapping> Mapping, double Value, double Amount)>> Held(ScalarScope scope)
        => By.Rows.Map(rows => rows.Map((row, index) => {
            double value = scope.Component(By, index);
            Option<TrackMapping> mapping = Map(row, index);
            return (Index: index, Mapping: mapping, Value: value, Amount: mapping.Map(map => map.Forward(value).Value(scope)).IfNone(value));
        }).Strict());

    private Plane Stated(ScalarScope scope) => Origin.Map(origin => Frame with { Origin = origin.Value(scope) }).IfNone(() => Frame);

    private Fin<Plane> Posed(ScalarScope scope)
        => By.Rows.Bind(rows => BoundComponents.With(Plane.WorldXY, rows.Map((_, index) => scope.Component(By, index))));

    internal Fin<Plane> Framed(ScalarScope scope)
        => MovesPlane && this is not Scale
            ? Posed(scope).Map(pose => Origin.Filter(_ => TurnsAboutOrigin).Map(pivot => pose with { Origin = pivot.Value(scope) }).IfNone(pose))
            : Stated(scope);

    private Vector3d Spread(Seq<double> amounts) {
        double neutral = this is Scale ? 1d : 0d;
        uint mask = Basis.Axes.Mask;
        return new(Amount(Axes.X), Amount(Axes.Y), Amount(Axes.Z));

        double Amount(Axes axis) => (mask & axis.Mask) is 0u ? neutral : (amounts.At(System.Numerics.BitOperations.PopCount(mask & (axis.Mask - 1u))) || amounts.Last).IfNone(neutral);
    }

    private static Transform InverseRotation(Vector3d angles) => Transform.RotationZYX(-angles.Z, -angles.Y, -angles.X);

    private Fin<Transform> Composed(ScalarScope scope, Plane frame, Vector3d amounts)
        => this switch {
            Translate => Transform.Translation(Transform.PlaneToPlane(Plane.WorldXY, frame) * amounts),
            Rotate => Transform.PlaneToPlane(Plane.WorldXY, frame) * InverseRotation(amounts).Transpose() * Transform.PlaneToPlane(frame, Plane.WorldXY),
            Scale => Transform.Scale(frame, amounts.X, amounts.Y, amounts.Z),
            Along { Track: var track, FollowsTangent: var follows } => track.At(amounts.X, scope).Map(station =>
                Transform.Translation(station.Origin - frame.Origin) * (follows ? Transform.Rotation(frame.XAxis, station.XAxis, frame.Origin) : Transform.Identity)),
            Outward { FollowsTangent: var follows } outward => outward.Station(scope, None).Map(station =>
                Transform.Translation(amounts.Z * station.ZAxis) * (follows ? Transform.PlaneToPlane(Plane.WorldXY, station) : Transform.Identity)),
        };

    internal Fin<Transform> Placed(ScalarScope scope)
        => MovesPlane ? Posed(scope).Map(pose => Transform.PlaneToPlane(Frame, pose))
            : Held(scope).Bind(held => Composed(scope, Stated(scope), Spread(held.Map(static row => row.Amount))));

    internal static Fin<Transform> Placement(ScalarScope scope, Seq<PartMotion> motions)
        => motions.FoldM(Transform.Identity, (outer, motion) => motion.Placed(scope).Map(inner => outer * inner)).As();

    // --- [SOLVING]

    private Fin<Seq<double>> Solved(ScalarScope scope, Plane frame, Seq<double> amounts, Point3d start, Point3d end, bool snapped, Seq<double> near, Option<Point3d> basis) {
        Transform local = Transform.PlaneToPlane(frame, Plane.WorldXY);
        Vector3d held = Spread(amounts);
        Vector3d pressed = local * (start - frame.Origin);
        Vector3d reached = local * (end - frame.Origin);
        return this switch {
            Translate => Components(basis.Map(point => local * (end - point)).IfNone(held + reached - pressed)),
            Rotate { Axes: { Single: true } axes } =>
                Conversions.Present(Vector3d.VectorAngle(pressed, reached, new Plane(Point3d.Origin, axes.Along(Plane.WorldXY)[0])))
                    .Map(angle => Components(held).Map(current => Winding(current + angle, near.Head.IfNone(current))))
                    .ToFin(Fault.Of(RhinoReason.Declined, (start, end, frame))),
            Rotate => from _ in Fault.Unless(!pressed.IsTiny() && !reached.IsTiny(), RhinoReason.Declined, (start, end, frame))
                      from angles in Angles(InverseRotation(held) * Transform.Rotation(pressed, reached, Point3d.Origin).Transpose(),
                          near.IsEmpty ? held : Spread(near))
                      select Components(angles),
            Scale { Axes: var axes } when amounts is [var factor] => axes.Along(Plane.WorldXY).Fold(Vector3d.Zero, (sum, axis) => sum + pressed * axis * axis) switch {
                var radial when radial.Length > Rhino.RhinoMath.ZeroTolerance => Seq(factor * (reached * radial / radial.SquareLength)),
                _ => Fault.Of(RhinoReason.Declined, (start, frame)),
            },
            Scale => Components(new Vector3d(Stretched(held.X, pressed.X, reached.X), Stretched(held.Y, pressed.Y, reached.Y), Stretched(held.Z, pressed.Z, reached.Z))),
            Along { Track: var track } => track.Moved(scope, held.X, start, end, snapped, near.Head).Map(static at => Seq(at)),
            Outward outward => outward.Station(scope, Some(start)).Map(station => Seq(
                basis.Map(point => (end - point) * station.ZAxis).IfNone(held.Z + (end - start) * station.ZAxis))),
        };

        Seq<double> Components(Vector3d solved) => Basis.Axes.Of(solved.X, solved.Y, solved.Z);

        static double Stretched(double factor, double from, double to) => double.Abs(from) > Rhino.RhinoMath.ZeroTolerance ? factor * (to / from) : factor;
    }

    private static double Winding(double angle, double near) => near + double.Ieee754Remainder(angle - near, double.Tau);

    private static Fin<Vector3d> Angles(Transform inverse, Vector3d held) {
        return inverse.GetYawPitchRoll(out double yaw, out double pitch, out double roll)
            ? Nearer(Near(-roll, -pitch, -yaw), Near(double.Pi - roll, double.Pi + pitch, double.Pi - yaw))
            : Fault.Of(RhinoReason.Declined, inverse);

        Vector3d Near(double x, double y, double z)
            => new(Winding(x, held.X), Winding(y, held.Y), Winding(z, held.Z));

        Vector3d Nearer(Vector3d first, Vector3d second) => (second - held).SquareLength < (first - held).SquareLength ? second : first;
    }

    public Fin<Seq<double>> Moved(ScalarScope scope, Point3d start, Point3d end, bool snapped = false)
        => Moved(scope, start, end, snapped, []);

    internal Fin<Seq<double>> Moved(ScalarScope scope, Point3d start, Point3d end, bool snapped, Seq<double> near, Option<Point3d> basis = default)
        => MovesPlane
            ? from pose in Posed(scope)
              from frame in Framed(scope)
              from amounts in Solved(scope, frame, [], start, end, snapped, [], None)
              from change in Composed(scope, frame, Spread(amounts))
              from moved in Carried(pose, change)
              from values in BoundComponents.Of(moved)
              select values
            : from held in Held(scope)
              let seeds = held.Zip(near).Map(pair => pair.First.Mapping.Map(map => map.Forward(pair.Second).Value(scope)).IfNone(pair.Second))
              from amounts in Solved(scope, Stated(scope), held.Map(static row => row.Amount), start, end, snapped, seeds, basis)
              from values in held.TraverseM(row => amounts.At(row.Index).Match(
                  Some: amount => Conversions.Present(row.Mapping.Map(map => map.Reverse(amount).Value(scope)).IfNone(amount))
                      .ToFin(Fault.Of(RhinoReason.OutOfRange, (By.Key, row.Index, amount))),
                  None: () => row.Value)).As()
              select values;

    private static Fin<Plane> Carried(Plane pose, Transform change) => pose.Transform(change) ? pose : Fault.Of(RhinoReason.Declined, change);

    // --- [CONSTRAINTS]

    public IO<Option<GuideConstraint>> Path(ScalarScope scope, Point3d at)
        => this is Along { Track: var track }
            ? IO.lift(() => Held(scope).Bind(rows => rows.Head.ToFin(Fault.Of(RhinoReason.Missing, By.Key))))
                .Bind(row => track.Constraint(scope, row.Amount, at))
            : IO.lift(() => Framed(scope).ToOption().Bind(frame => Constrained(scope, frame, at)));

    private Option<GuideConstraint> Constrained(ScalarScope scope, Plane frame, Point3d at)
        => this switch {
            Translate { Axes: var axes } => Spanned(at, axes.Along(frame)),
            Rotate { Axes: { Single: true } axes } => Orbit(new Line(frame.Origin, axes.Along(frame)[0]), at),
            Rotate => at.DistanceTo(frame.Origin) is > Rhino.RhinoMath.ZeroTolerance and var radius
                ? Some<GuideConstraint>(new GuideConstraint.OnSphere(new Sphere(frame.Origin, radius))) : None,
            Scale { Axes.Single: false } when BoundComponents.For(By).ToOption().Exists(static codec => codec.Count is 1)
                => Conversions.Present<GuideConstraint>(at.DistanceTo(frame.Origin) > Rhino.RhinoMath.ZeroTolerance, new GuideConstraint.OnLine(new Line(frame.Origin, at))),
            Scale { Axes: var axes } => Spanned(frame.Origin, axes.Along(frame)),
            Outward outward => outward.Station(scope, Some(at)).ToOption().Map<GuideConstraint>(station => new GuideConstraint.OnLine(new Line(at, station.ZAxis))),
            Along => None,
        };

    private static GuideConstraint Orbit(Line axis, Point3d at) {
        Point3d center = axis.ClosestPoint(at, limitToFiniteSegment: false);
        Vector3d radius = at - center;
        return radius.Length > Rhino.RhinoMath.ZeroTolerance
            ? new GuideConstraint.OnCircle(new Circle(new Plane(center, radius, Vector3d.CrossProduct(axis.Direction, radius)), radius.Length))
            : new GuideConstraint.OnPlane(new Plane(axis.From, axis.Direction));
    }

    internal static Option<GuideConstraint> Spanned(Point3d at, Seq<Vector3d> axes)
        => axes.Head.Bind(first => axes.Find(along => along.IsParallelTo(first) is 0).Match(
            Some: second => Conversions.Present(new Plane(at, first, second)).Filter(plane => axes.ForAll(axis => axis.IsPerpendicularTo(plane.ZAxis)))
                .Map<GuideConstraint>(static plane => new GuideConstraint.OnPlane(plane)),
            None: () => Some<GuideConstraint>(new GuideConstraint.OnLine(new Line(at, first)))));

    // --- [TIMING]

    internal static Fin<rhino_transition> Timed(TimingCurve timing, bool lessMotion, bool fades = true)
        => (timing, lessMotion, fades) switch {
            ( { Animates: false }, _, _) or (_, true, false) => new rhino_transition(),
            (TimingCurve.Spring or TimingCurve.Decay, true, true) => Timed(s_reduced, lessMotion: false),
            (TimingCurve.Eased { Length: var length, Easing: var easing }, _, _) => new rhino_transition {
                seconds = length.TotalSeconds,
                easing = s_easings.TryGetValue(easing, out rhino_easing style) ? style : rhino_easing.bezier,
                x1 = easing.X1,
                y1 = easing.Y1,
                x2 = easing.X2,
                y2 = easing.Y2,
            },
            (TimingCurve.Spring { Response: var response, Bounce: var bounce, Rest: var rest, Initial: var initial }, _, _) => new rhino_transition {
                seconds = response.TotalSeconds,
                easing = rhino_easing.spring,
                bounce = (float)bounce,
                velocity = initial,
                rest = (float)rest,
            },
            (TimingCurve.Decay { HalfLife: var half, Rest: var rest, Initial: var initial }, _, _) => new rhino_transition {
                seconds = half.TotalSeconds,
                easing = rhino_easing.decay,
                velocity = initial,
                rest = (float)rest,
            },
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ScaleCurves {
    extension(ScaleCurve curve) {
        internal Scalar Warped(Scalar value)
            => value is Scalar.Constant constant ? curve.Warped(constant.Amount) : curve switch {
                ScaleCurve.Linear or ScaleCurve.Periodic => value,
                ScaleCurve.Log { Base: var radix } => value.Logarithm(radix),
                ScaleCurve.SymmetricLog { Threshold: var threshold } => (value < 0d).Choose(-1d, 1d) * (1d + value.Max(-value) / threshold).Logarithm(double.E),
                ScaleCurve.Power { Exponent: var exponent } => (value < 0d).Choose(-1d, 1d) * value.Max(-value).Power(exponent),
            };

        internal Scalar Unwarped(Scalar value)
            => value is Scalar.Constant constant ? curve.Unwarped(constant.Amount) : curve switch {
                ScaleCurve.Linear or ScaleCurve.Periodic => value,
                ScaleCurve.Log { Base: var radix } => ((Scalar)radix).Power(value),
                ScaleCurve.SymmetricLog { Threshold: var threshold } => (value < 0d).Choose(-1d, 1d) * threshold * (((Scalar)double.E).Power(value.Max(-value)) - 1d),
                ScaleCurve.Power { Exponent: var exponent } => (value < 0d).Choose(-1d, 1d) * value.Max(-value).Power(1d / exponent),
            };

        internal rhino_scale_curve Lowered
            => curve switch {
                ScaleCurve.Linear => new rhino_scale_curve { kind = rhino_scale_curve_kind.linear },
                ScaleCurve.Log { Base: var radix } => new rhino_scale_curve { kind = rhino_scale_curve_kind.logarithmic, parameter = radix },
                ScaleCurve.SymmetricLog { Threshold: var threshold } => new rhino_scale_curve { kind = rhino_scale_curve_kind.symmetric_logarithmic, parameter = threshold },
                ScaleCurve.Power { Exponent: var exponent } => new rhino_scale_curve { kind = rhino_scale_curve_kind.power, parameter = exponent },
                ScaleCurve.Periodic { Period: var period } => new rhino_scale_curve { kind = rhino_scale_curve_kind.periodic, parameter = period },
            };
    }
}
