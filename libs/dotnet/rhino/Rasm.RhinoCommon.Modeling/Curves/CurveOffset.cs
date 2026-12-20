using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [MODELS] --------------------------------------------------------------------------

public readonly union OffsetReach(double, Point3d, (Law Height, Spacing Sampling)) {
    internal Fin<(Point3d Toward, Point3d Foot, double Distance)> Side(Tolerances tolerances, Curve curve, Vector3d normal) {
        Fin<(Point3d, Point3d, double)> Signed(double value) {
            Vector3d left = Vector3d.CrossProduct(normal, curve.TangentAtStart);
            Point3d start = curve.PointAtStart;
            return Fault.Unless(left.Unitize() && RhinoMath.IsValidDouble(value), RhinoReason.Invalid, (normal, value))
                .Map(_ => (start + left * double.CopySign(tolerances.Absolute, value), start, double.Abs(value)));
        }

        return this switch {
            double value => Signed(value),
            Point3d point => from closest in Fault.Unless(curve.ClosestPoint(point, out double t), RhinoReason.Declined, point)
                             let foot = curve.PointAt(t)
                             select (point, foot, point.DistanceTo(foot)),
            ValueTuple<Law, Spacing> => Fault.Of(RhinoReason.Unsupported, this),
            null => Fault.Of(RhinoReason.Missing, nameof(OffsetReach)),
        };
    }
}

public enum OffsetStop {
    Unavailable = (int)rhino_curve_offset_stop.unavailable,
    Converged = (int)rhino_curve_offset_stop.converged,
    Cancelled = (int)rhino_curve_offset_stop.cancelled,
    RefinementLimit = (int)rhino_curve_offset_stop.refinement_limit,
    ControlPointLimit = (int)rhino_curve_offset_stop.control_point_limit,
    Stalled = (int)rhino_curve_offset_stop.stalled,
}

public sealed record OffsetCurves(params Seq<Curve> Values) : Shapes<Curve>(Values) {
    public Option<(OffsetStop Stop, double SampledDeviation, int SpineControlPoints, uint Refinements)> Report { get; init; }

    public Seq<Curve> Rails { get; init; }

    public Seq<Curve> Sections { get; init; }

    public Seq<Brep> Ribbons { get; init; }

    public override Seq<GeometryBase> Geometry => [.. Values, .. Rails, .. Sections, .. Ribbons];
}

public closed record CurveOffset : IOperation<Curve, OffsetCurves> {

    // --- [CASES]

    public sealed record InPlane(Plane Plane, OffsetReach Reach) : CurveOffset {
        public CurveOffsetCornerStyle Corners { get; init; } = CurveOffsetCornerStyle.Sharp;

        public CurveOffsetEndStyle Ends { get; init; } = CurveOffsetEndStyle.None;

        public bool Loose { get; init; }

        public bool BothSides { get; init; }
    }

    public sealed record OnSurface(Surface Surface, OffsetReach Reach) : CurveOffset {
        public bool BothSides { get; init; }
    }

    public sealed record OffSurface(Surface Surface, OffsetReach Reach) : CurveOffset {
        public bool Tangent { get; init; }

        public Option<int> MaxRefinements { get; init; }
    }

    public sealed record NormalToSurface(Surface Surface, Law Height, Spacing Sampling, uint MaxRefinements, nuint MaxControlPoints = 0) : CurveOffset;

    public sealed record Ribbon(Vector3d Normal, OffsetReach Reach) : CurveOffset {
        public double BlendRadius { get; init; }

        public CurveRebuild Fit { get; init; } = new CurveRebuild.AsIs();

        public bool AlignSections { get; init; }

        public RibbonOffsetSurfaceMethod Surfaces { get; init; }

        public Option<Seq<Curve>> SweepSections { get; init; }
    }

    // --- [RUN]

    public unsafe IO<OffsetCurves> Run(Conditions conditions, Curve curve) {
        Tolerances tolerances = conditions.Tolerances;
        double tolerance = tolerances.Absolute;
        Seq<double> signs = this is InPlane { BothSides: true } or OnSurface { BothSides: true } ? [1d, -1d] : [1d];
        Seq<GeometryBase> sources = this switch {
            OnSurface on => [curve, on.Surface],
            OffSurface off => [curve, off.Surface],
            NormalToSurface normal => [curve, normal.Surface],
            Ribbon ribbon => [curve, .. ribbon.SweepSections.IfNone([])],
            InPlane => [curve],
        };

        IO<OffsetCurves> Sides(Func<double, Curve[]?> offset)
            => Scopes.Transfer(signs.Map(sign => Calls.Many(() => offset(sign))))
                .Map(static sides => new OffsetCurves(sides.Flatten().Strict()));

        IO<Seq<(double Parameter, double Value)>> Heights((Law Height, Spacing Sampling) profile)
            => IO.lift(() => profile.Height.Sampled(tolerances, curve, profile.Sampling, includeEnds: true));

        IO<OffsetCurves> Variable(Surface surface, Seq<(double Parameter, double Value)> heights) {
            double[] parameters = [.. heights.Map(static row => row.Parameter)];
            return Sides(sign => {
                double[] distances = [.. heights.Map(row => row.Value * sign)];
                return surface is BrepFace face
                    ? curve.OffsetOnSurface(face, parameters, distances, tolerance)
                    : curve.OffsetOnSurface(surface, parameters, distances, tolerance);
            });
        }

        IO<OffsetCurves> Along(Surface surface, double distance)
            => Sides(sign => surface is BrepFace face
                ? curve.OffsetOnSurface(face, distance * sign, tolerance)
                : curve.OffsetOnSurface(surface, distance * sign, tolerance));

        IO<OffsetCurves> Raised(OffSurface off, double height)
            => Calls.Of(() => off.Tangent ? curve.OffsetTangentToSurface(off.Surface, height) : curve.OffsetNormalToSurface(off.Surface, height))
                .Map(static made => new OffsetCurves(made));

        IO<OffsetCurves> Refined(Surface surface, (Law Height, Spacing Sampling) profile, uint refinements, Option<nuint> controlPoints = default)
            => (from heights in Heights(profile)
                from path in curve.Nurbs
                from parameters in IO.lift(() => (curve is NurbsCurve ? CurveMeasure.Parameter : CurveMeasure.NurbsForm)
                    .Read(curve, curve.Domain, heights.Map(static row => row.Parameter)))
                let stations = heights.Zip(parameters, static (height, parameter) =>
                    new rhino_height { parameter = parameter.Coordinate, distance = height.Value }).Strict()
                from token in cancelToken
                from made in IO.lift(() => Native.Cancelable(cancellation => {
                    rhino_curve_offset_report report = default;
                    return Native.Geometry<Curve>(this, result => {
                        fixed (rhino_height* first = stations.AsSpan()) {
                            void* spine = (void*)Interop.NativeGeometryConstPointer(path);
                            rhino_curve_offset offset = new() {
                                surface = (void*)Interop.NativeGeometryConstPointer(surface), heights = first, height_count = (nuint)stations.Count, tolerance = tolerance,
                            };
                            rhino_curve_offset_report measured = default;
                            rhino_curve_offset_options options = new() {
                                max_refinements = refinements, max_control_points = controlPoints.IfNone(0), cancellation = cancellation,
                            };
                            rhino_status status = controlPoints.IsSome
                                ? ModelingNative.rhino_curve_offset_normal_solve(spine, &offset, &options, &measured, (void**)result)
                                : ModelingNative.rhino_curve_offset_normal(spine, &offset, refinements, cancellation, (void**)result);
                            report = measured;
                            return status;
                        }
                    }, surface, path).Map(offset => new OffsetCurves(offset) {
                        Report = controlPoints.Map(_ => ((OffsetStop)report.stop, report.sampled_deviation, report.spine_control_points, report.refinements)),
                    });
                }, token).BindFail(error => token.IsCancellationRequested ? Errors.Cancelled : error))
                select made).Bracket();

        return Calls.OnGeometry(sources, this switch {
            OnSurface { Reach: null } or OffSurface { Reach: null } => IO.fail<OffsetCurves>(Fault.Of(RhinoReason.Missing, nameof(OffsetReach))),
            InPlane plane when !plane.Plane.IsValid => IO.fail<OffsetCurves>(Fault.Of(RhinoReason.Invalid, plane.Plane)),
            InPlane { Reach: ValueTuple<Law, Spacing> } plane when plane.Loose || plane.Corners is not CurveOffsetCornerStyle.Sharp || plane.Ends is not CurveOffsetEndStyle.None =>
                IO.fail<OffsetCurves>(Fault.Of(RhinoReason.Unsupported, plane)),
            InPlane { Plane: var plane, Reach: ValueTuple<Law, Spacing> varying } =>
                (from heights in Heights(varying)
                 let box = curve.GetBoundingBox(plane)
                 let margin = heights.Max(static row => double.Abs(row.Value)) + tolerance
                 from sheet in Scopes.Acquired(Calls.Of(() => new PlaneSurface(plane,
                     new Interval(box.Min.X - margin, box.Max.X + margin), new Interval(box.Min.Y - margin, box.Max.Y + margin))))
                 from pieces in Variable(sheet, heights)
                 select pieces).Bracket(),
            InPlane plane => IO.lift(() => plane.Reach.Side(tolerances, curve, plane.Plane.ZAxis)).Bind(side => Sides(sign =>
                curve.Offset(side.Foot + (side.Toward - side.Foot) * sign, plane.Plane.ZAxis, side.Distance, tolerance, tolerances.Angle, plane.Loose, plane.Corners, plane.Ends))),
            OnSurface { Surface: var surface, Reach: Point3d point, BothSides: false } =>
                Calls.Accepted(() => (surface.ClosestPoint(point, out double u, out double v), new Point2d(u, v)))
                    .Bind(at => Calls.Many(() => surface is BrepFace face
                        ? curve.OffsetOnSurface(face, at, tolerance)
                        : curve.OffsetOnSurface(surface, at, tolerance)))
                    .Map(static made => new OffsetCurves(made)),
            OnSurface { Surface: var surface, Reach: Point3d point } =>
                Calls.Accepted(() => (curve.ClosestPoint(point, out double t), t))
                    .Bind(t => Along(surface, point.DistanceTo(curve.PointAt(t)))),
            OnSurface { Surface: var surface, Reach: double distance } => Along(surface, distance),
            OnSurface { Surface: var surface, Reach: ValueTuple<Law, Spacing> varying } =>
                Heights(varying).Bind(heights => Variable(surface, heights)),
            NormalToSurface normal => Refined(normal.Surface, (normal.Height, normal.Sampling), normal.MaxRefinements, normal.MaxControlPoints),
            OffSurface off when off.MaxRefinements.IsSome && (off.Tangent || off.Reach is not ValueTuple<Law, Spacing>) =>
                IO.fail<OffsetCurves>(Fault.Of(RhinoReason.Unsupported, off)),
            OffSurface { Reach: ValueTuple<Law, Spacing> varying, Tangent: true } off =>
                from heights in Heights(varying)
                let distance = heights[0].Value
                from constant in IO.lift(Fault.Unless(heights.ForAll(row => row.Value == distance), RhinoReason.Unsupported, off))
                from tangent in Raised(off, distance)
                select tangent,
            OffSurface { Surface: var surface, Reach: ValueTuple<Law, Spacing> varying, MaxRefinements: var maxRefinements } =>
                IO.lift(Fault.Unless(maxRefinements.ForAll(static value => value > 0), RhinoReason.OutOfRange, maxRefinements))
                    .Bind(_ => Refined(surface, varying, (uint)maxRefinements.IfNone(0))),
            OffSurface { Reach: double distance } off => Raised(off, distance),
            OffSurface { Surface: var surface, Reach: Point3d point } off =>
                Calls.Accepted(() => (surface.ClosestPoint(point, out double u, out double v), (U: u, V: v)))
                    .Bind(at => Raised(off, (point - surface.PointAt(at.U, at.V)) * surface.NormalAt(at.U, at.V))),
            Ribbon { Fit.Settings: var fit } ribbon =>
                IO.lift(() => ribbon.Reach.Side(tolerances, curve, ribbon.Normal)).Bind(side => Scopes.Transfer(IO.lift(() => {
                    Curve? offset = curve.RibbonOffset(new RibbonOffsetParameters {
                        OffsetDistance = side.Distance,
                        OffsetLocation = side.Toward,
                        OffsetTolerance = tolerance,
                        OffsetPlaneVector3d = ribbon.Normal,
                        BlendRadius = ribbon.BlendRadius,
                        RebuildPointCount = fit.Points,
                        RefitTolerance = fit.Accuracy,
                        AlignCrossSections = ribbon.AlignSections,
                        RibbonSurfaceGenerationMethod = ribbon.Surfaces,
                        SweepCrossSections = ribbon.SweepSections.IfNone([]),
                        AutomaticSweepCrossSections = ribbon.SweepSections.IsNone,
                    }, out Curve[] rails, out Curve[] sections, out Brep[] surfaces);
                    return new OffsetCurves(offset is null ? [] : [offset]) { Rails = [.. rails ?? []], Sections = [.. sections ?? []], Ribbons = [.. surfaces ?? []] };
                }), made => IO.lift(() => Assembled(made, ribbon)))),
        });

        static Fin<OffsetCurves> Assembled(OffsetCurves made, Ribbon ribbon)
            => from offset in made.Values.Head.ToFin(Fault.Of(RhinoReason.Missing, ribbon, 0))
               from valid in Calls.Each(made.Geometry, (piece, index) => Calls.Validated<GeometryBase>(piece, ribbon, index))
               select made;
    }
}
