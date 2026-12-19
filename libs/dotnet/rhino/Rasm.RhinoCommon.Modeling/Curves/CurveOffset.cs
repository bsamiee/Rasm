using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [MODELS] --------------------------------------------------------------------------

public readonly union OffsetReach(double, Point3d, (Law Height, Spacing Sampling)) {
    internal static Fin<Seq<(double Parameter, double Height)>> Heights(Tolerances tolerances, Curve curve, Law height, Spacing sampling)
        => from stations in sampling.On(tolerances, curve)
           let domain = curve.Domain
           let interior = stations.Filter(t => domain.IncludesParameter(t, strict: true))
           from reached in Spacing.Reached(curve, domain.T0.Cons(interior).Add(domain.T1))
           let length = reached[^1].Length
           from valid in Fault.Unless(length > 0d, RhinoReason.Invalid, domain)
           from heights in Calls.Each(reached, (station, index) => {
               double value = height.At(station.Length / length);
               return Fault.Unless(RhinoMath.IsValidDouble(value), RhinoReason.Invalid, (station.Parameter, value), index)
                   .Map(_ => (station.Parameter, Height: value));
           })
           select heights;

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
        };
    }
}

public sealed record OffsetCurves(params Seq<Curve> Values) : Shapes<Curve>(Values) {
    public Seq<Curve> Rails { get; init; }

    public Seq<Curve> Sections { get; init; }

    public Seq<GeometryBase> Ribbons { get; init; }

    public override Seq<GeometryBase> Geometry => ((Values + Rails + Sections).Map(static GeometryBase (curve) => curve) + Ribbons).Strict();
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
            Ribbon ribbon => [curve, .. ribbon.SweepSections.IfNone([])],
            InPlane => [curve],
        };

        IO<OffsetCurves> Sides(Func<double, Curve[]?> offset)
            => Scopes.Transfer(signs.Map(sign => Calls.Many(() => offset(sign))))
                .Map(static sides => new OffsetCurves(sides.Flatten().Strict()));

        IO<OffsetCurves> Variable(Surface surface, Seq<(double Parameter, double Height)> heights) {
            double[] parameters = [.. heights.Map(static row => row.Parameter)];
            return Sides(sign => {
                double[] distances = [.. heights.Map(row => row.Height * sign)];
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

        return Calls.OnGeometry(sources, this switch {
            InPlane plane when !plane.Plane.IsValid => IO.fail<OffsetCurves>(Fault.Of(RhinoReason.Invalid, plane.Plane)),
            InPlane { Plane: var plane, Reach: ValueTuple<Law, Spacing> varying } =>
                (from heights in IO.lift(() => OffsetReach.Heights(tolerances, curve, varying.Item1, varying.Item2))
                 let box = curve.GetBoundingBox(plane)
                 let margin = heights.Max(static row => double.Abs(row.Height)) + tolerance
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
                IO.lift(() => OffsetReach.Heights(tolerances, curve, varying.Item1, varying.Item2)).Bind(heights => Variable(surface, heights)),
            OffSurface { Reach: ValueTuple<Law, Spacing> varying, Tangent: true } off =>
                from heights in IO.lift(() => OffsetReach.Heights(tolerances, curve, varying.Item1, varying.Item2))
                let distance = heights[0].Height
                from constant in IO.lift(Fault.Unless(heights.ForAll(row => row.Height == distance), RhinoReason.Unsupported, off))
                from tangent in Raised(off, distance)
                select tangent,
            OffSurface { Surface: var surface, Reach: ValueTuple<Law, Spacing> varying, MaxRefinements: var maxRefinements } =>
                (from limit in IO.lift(Fault.Unless(maxRefinements.ForAll(static value => value > 0), RhinoReason.OutOfRange, maxRefinements).Map(_ => (uint)maxRefinements.IfNone(0)))
                 from heights in IO.lift(() => OffsetReach.Heights(tolerances, curve, varying.Item1, varying.Item2))
                 from path in curve.Nurbs
                 from stations in IO.lift(Calls.Each(heights, (row, index) =>
                     (curve is NurbsCurve ? row.Parameter
                         : Fault.Unless(curve.GetNurbsFormParameterFromCurveParameter(row.Parameter, out double t), RhinoReason.Declined, row.Parameter, index).Map(_ => t))
                     .Map(parameter => new rhino_height { parameter = parameter, distance = row.Height })))
                 from token in cancelToken
                 from offset in IO.lift(() => Native.Cancelable(cancellation => Native.Geometry<Curve>(this, made => {
                     fixed (rhino_height* first = stations.AsSpan()) {
                         rhino_curve_offset request = new() {
                             surface = (void*)Interop.NativeGeometryConstPointer(surface),
                             heights = first,
                             height_count = (nuint)stations.Count,
                             tolerance = tolerance,
                         };
                         return ModelingNative.rhino_curve_offset_normal((void*)Interop.NativeGeometryConstPointer(path), &request, limit, cancellation, (void**)made);
                     }
                 }, surface, path), token).BindFail(error => token.IsCancellationRequested ? Errors.Cancelled : error))
                 select new OffsetCurves(offset)).Bracket(),
            OffSurface { Reach: double distance } off => Raised(off, distance),
            OffSurface { Surface: var surface, Reach: Point3d point } off =>
                Calls.Accepted(() => (surface.ClosestPoint(point, out double u, out double v), (U: u, V: v)))
                    .Bind(at => Raised(off, (point - surface.PointAt(at.U, at.V)) * surface.NormalAt(at.U, at.V))),
            Ribbon ribbon =>
                from side in IO.lift(() => ribbon.Reach.Side(tolerances, curve, ribbon.Normal))
                let fit = ribbon.Fit.Settings
                from made in Calls.Many<GeometryBase, (Curve Offset, Curve[]? Rails, Curve[]? Sections, Brep[]? Ribbons)>(() => {
                    Curve offset = curve.RibbonOffset(new RibbonOffsetParameters {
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
                    return ([offset, .. rails ?? [], .. sections ?? [], .. surfaces ?? []], (offset, rails, sections, surfaces));
                })
                select new OffsetCurves(made.Out.Offset) {
                    Rails = [.. made.Out.Rails ?? []],
                    Sections = [.. made.Out.Sections ?? []],
                    Ribbons = [.. made.Out.Ribbons ?? []],
                },
        });
    }
}
