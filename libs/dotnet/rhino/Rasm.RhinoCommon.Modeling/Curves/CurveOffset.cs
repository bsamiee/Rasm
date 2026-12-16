using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [MODELS] --------------------------------------------------------------------------

public closed record OffsetReach {
    public sealed record Distance(double Value) : OffsetReach;

    public sealed record Through(Point3d Point) : OffsetReach;

    public sealed record Varying(Law Height, Spacing Sampling) : OffsetReach {
        internal Fin<Seq<(double Parameter, double Height)>> Heights(Tolerances tolerances, Curve curve)
            => from stations in Sampling.On(tolerances, curve)
               let domain = curve.Domain
               let interior = stations.Filter(t => domain.IncludesParameter(t, strict: true))
               from reached in Spacing.Reached(curve, domain.T0.Cons(interior).Add(domain.T1))
               let length = reached[^1].Length
               from valid in Fault.Unless(length > 0d, RhinoReason.Invalid, domain)
               from heights in Products.Each(reached, (station, index) => {
                   double value = Height.At(station.Length / length);
                   return Fault.Unless(RhinoMath.IsValidDouble(value), RhinoReason.Invalid, (station.Parameter, value), index)
                       .Map(_ => (station.Parameter, Height: value));
               })
               select heights;
    }

    internal Fin<(Point3d Toward, Point3d Foot, double Distance)> Side(Tolerances tolerances, Curve curve, Vector3d normal) {
        Fin<(Point3d, Point3d, double)> Signed(double value) {
            Vector3d left = Vector3d.CrossProduct(normal, curve.TangentAtStart);
            Point3d start = curve.PointAtStart;
            return Fault.Unless(left.Unitize() && RhinoMath.IsValidDouble(value), RhinoReason.Invalid, (normal, value))
                .Map(_ => (start + left * double.CopySign(tolerances.Absolute, value), start, double.Abs(value)));
        }

        return this switch {
            Distance distance => Signed(distance.Value),
            Through through => from closest in Fault.Unless(curve.ClosestPoint(through.Point, out double t), RhinoReason.Declined, through.Point)
                               let foot = curve.PointAt(t)
                               select (through.Point, foot, through.Point.DistanceTo(foot)),
            Varying => Fault.Of(RhinoReason.Unsupported, this),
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
            => Products.Transfer(signs.Map(sign => Products.Many(() => offset(sign))))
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
            => Products.Of(() => off.Tangent ? curve.OffsetTangentToSurface(off.Surface, height) : curve.OffsetNormalToSurface(off.Surface, height))
                .Map(static made => new OffsetCurves(made));

        return Products.OnGeometry(sources, IO.pure(this).Bind<OffsetCurves>(operation => operation switch {
            InPlane plane when !plane.Plane.IsValid => IO.fail<OffsetCurves>(Fault.Of(RhinoReason.Invalid, plane.Plane)),
            InPlane { Plane: var plane, Reach: OffsetReach.Varying varying } =>
                (from heights in IO.lift(varying.Heights(tolerances, curve))
                 let box = curve.GetBoundingBox(plane)
                 let margin = heights.Max(static row => double.Abs(row.Height)) + tolerance
                 from sheet in Products.Acquired(Products.Of(() => new PlaneSurface(plane,
                     new Interval(box.Min.X - margin, box.Max.X + margin), new Interval(box.Min.Y - margin, box.Max.Y + margin))))
                 from pieces in Variable(sheet, heights)
                 select pieces).Bracket(),
            InPlane plane => IO.lift(plane.Reach.Side(tolerances, curve, plane.Plane.ZAxis)).Bind(side => Sides(sign =>
                curve.Offset(side.Foot + (side.Toward - side.Foot) * sign, plane.Plane.ZAxis, side.Distance, tolerance, tolerances.Angle, plane.Loose, plane.Corners, plane.Ends))),
            OnSurface { Surface: var surface, Reach: OffsetReach.Through { Point: var point }, BothSides: false } =>
                Products.Accepted(() => (surface.ClosestPoint(point, out double u, out double v), new Point2d(u, v)))
                    .Bind(at => Sides(_ => surface is BrepFace face
                        ? curve.OffsetOnSurface(face, at, tolerance)
                        : curve.OffsetOnSurface(surface, at, tolerance))),
            OnSurface { Surface: var surface, Reach: OffsetReach.Through { Point: var point } } =>
                Products.Accepted(() => (curve.ClosestPoint(point, out double t), t))
                    .Bind(t => Along(surface, point.DistanceTo(curve.PointAt(t)))),
            OnSurface { Surface: var surface, Reach: OffsetReach.Distance distance } => Along(surface, distance.Value),
            OnSurface { Surface: var surface, Reach: OffsetReach.Varying varying } =>
                IO.lift(varying.Heights(tolerances, curve)).Bind(heights => Variable(surface, heights)),
            OffSurface { Reach: OffsetReach.Varying, Tangent: true } =>
                IO.fail<OffsetCurves>(Fault.Of(RhinoReason.Unsupported, (nameof(OffSurface.Tangent), nameof(OffsetReach.Varying)))),
            OffSurface { Surface: var surface, Reach: OffsetReach.Varying varying } =>
                (from heights in IO.lift(varying.Heights(tolerances, curve))
                 from path in curve.Nurbs
                 from stations in IO.lift(Products.Each(heights, (row, index) =>
                     (curve is NurbsCurve ? Fin.Succ(row.Parameter)
                         : Fault.Unless(curve.GetNurbsFormParameterFromCurveParameter(row.Parameter, out double t), RhinoReason.Declined, row.Parameter, index).Map(_ => t))
                     .Map(parameter => new rhino_height { parameter = parameter, distance = row.Height })))
                 from offset in IO.lift(() => Native.Geometry<Curve>(this, made => {
                     rhino_height[] rows = [.. stations];
                     fixed (rhino_height* first = rows) {
                         rhino_curve_edit edit = new() {
                             kind = rhino_curve_edit_kind.offset_normal,
                             data = new() { offset = new() { surface = (void*)Interop.NativeGeometryConstPointer(surface), heights = first, height_count = (nuint)rows.Length, tolerance = tolerance } },
                         };
                         return ModelingNative.rhino_curve_edit_apply((void*)Interop.NativeGeometryConstPointer(path), &edit, (void**)made);
                     }
                 }, surface, path))
                 select new OffsetCurves(offset)).Bracket(),
            OffSurface { Reach: OffsetReach.Distance distance } off => Raised(off, distance.Value),
            OffSurface { Surface: var surface, Reach: OffsetReach.Through { Point: var point } } off =>
                Products.Accepted(() => (surface.ClosestPoint(point, out double u, out double v), (U: u, V: v)))
                    .Bind(at => Raised(off, (point - surface.PointAt(at.U, at.V)) * surface.NormalAt(at.U, at.V))),
            Ribbon ribbon =>
                from side in IO.lift(ribbon.Reach.Side(tolerances, curve, ribbon.Normal))
                let fit = ribbon.Fit.Settings
                from made in Products.Many<GeometryBase, (Curve Offset, Curve[]? Rails, Curve[]? Sections, Brep[]? Ribbons)>(() => {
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
        }));
    }
}
