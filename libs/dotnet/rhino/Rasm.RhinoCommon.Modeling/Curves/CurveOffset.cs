using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record OffsetReach {
    public sealed record Distance(double Value) : OffsetReach;

    public sealed record Through(Point3d Point) : OffsetReach;

    public sealed record Varying(Law Height, Spacing Sampling) : OffsetReach {
        internal Fin<Seq<(double Parameter, double Height)>> Heights(Tolerances tolerances, Curve curve)
            => Sampling.Normalized(tolerances, curve).Map(stations => (Parameter: curve.Domain.T0, Normalized: 0d)
                .Cons(stations.Filter(station => curve.Domain.IncludesParameter(station.Parameter, strict: true)))
                .Add((Parameter: curve.Domain.T1, Normalized: 1d))
                .Map(station => (station.Parameter, Height: Height.At(station.Normalized)))
                .Strict());
    }

    internal Fin<(Point3d Toward, Point3d Foot, double Distance)> Side(Tolerances tolerances, Curve curve, Vector3d normal)
        => this switch {
            Distance { Value: var value } =>
                (curve.PointAtStart + Vector3d.CrossProduct(normal / normal.Length, curve.TangentAtStart) * double.CopySign(tolerances.Absolute, value), curve.PointAtStart, double.Abs(value)),
            Through { Point: var point } => curve.ClosestPoint(point, out double t)
                ? (point, curve.PointAt(t), point.DistanceTo(curve.PointAt(t)))
                : Fault.Of(RhinoReason.Declined, point),
            Varying => Fault.Of(RhinoReason.Unsupported, this),
        };
}

public sealed record OffsetCurves(params Seq<Curve> Values) : Shapes<Curve>(Values) {
    public Seq<Curve> Rails { get; init; }

    public Seq<Curve> Sections { get; init; }

    public Seq<GeometryBase> Ribbons { get; init; }

    public override Seq<GeometryBase> Geometry => ((Values + Rails + Sections).Map(static GeometryBase (curve) => curve) + Ribbons).Strict();
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record CurveOffset : IOperation<Curve, OffsetCurves> {

    // --- [CASES]

    public sealed record InPlane(Plane Plane, OffsetReach Reach) : CurveOffset {
        public CurveOffsetCornerStyle Corners { get; init; } = CurveOffsetCornerStyle.Sharp;

        public CurveOffsetEndStyle Ends { get; init; } = CurveOffsetEndStyle.None;

        public bool Loose { get; init; }

        public bool BothSides { get; init; }
    }

    public sealed record OnSurface(BrepFace Face, OffsetReach Reach) : CurveOffset {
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

    public unsafe IO<OffsetCurves> Run(Conditions conditions, Curve curve)
        => this switch {
            InPlane { Plane: var plane, Reach: OffsetReach.Varying varying, BothSides: var both } =>
                (from heights in IO.lift(varying.Heights(conditions.Tolerances, curve))
                 let box = curve.GetBoundingBox(plane)
                 let margin = heights.Max(static row => double.Abs(row.Height)) + conditions.Tolerances.Absolute
                 from sheet in Products.Acquired(Products.Of(() => new PlaneSurface(plane, new Interval(box.Min.X - margin, box.Max.X + margin), new Interval(box.Min.Y - margin, box.Max.Y + margin))))
                 from pieces in Sides(both, sign => Products.Many(() =>
                     curve.OffsetOnSurface(sheet, [.. heights.Map(static row => row.Parameter)], [.. heights.Map(row => row.Height * sign)], conditions.Tolerances.Absolute)))
                 select pieces).Bracket(),
            InPlane { Plane: var plane, Reach: var reach, BothSides: var both, Loose: var loose, Corners: var corners, Ends: var ends } =>
                IO.lift(reach.Side(conditions.Tolerances, curve, plane.ZAxis)).Bind(side => Sides(both, sign => Products.Many(() =>
                    curve.Offset(side.Foot + (side.Toward - side.Foot) * sign, plane.ZAxis, side.Distance, conditions.Tolerances.Absolute, conditions.Tolerances.Angle, loose, corners, ends)))),
            OnSurface { Face: var face, Reach: OffsetReach.Through { Point: var point }, BothSides: false } =>
                Products.Accepted(() => (face.ClosestPoint(point, out double u, out double v), new Point2d(u, v)))
                    .Bind(at => Products.Many(() => curve.OffsetOnSurface(face, at, conditions.Tolerances.Absolute)))
                    .Map(static pieces => new OffsetCurves(pieces)),
            OnSurface { Face: var face, Reach: OffsetReach.Varying varying, BothSides: var both } =>
                IO.lift(varying.Heights(conditions.Tolerances, curve)).Bind(heights => Sides(both, sign => Products.Many(() =>
                    curve.OffsetOnSurface(face, [.. heights.Map(static row => row.Parameter)], [.. heights.Map(row => row.Height * sign)], conditions.Tolerances.Absolute)))),
            OnSurface { Face: var face, Reach: OffsetReach.Distance { Value: var value }, BothSides: var both } =>
                Sides(both, sign => Products.Many(() => curve.OffsetOnSurface(face, value * sign, conditions.Tolerances.Absolute))),
            OnSurface { Face: var face, Reach: OffsetReach.Through { Point: var point } } =>
                Products.Accepted(() => (curve.ClosestPoint(point, out double t), point.DistanceTo(curve.PointAt(t))))
                    .Bind(distance => Sides(both: true, sign => Products.Many(() => curve.OffsetOnSurface(face, distance * sign, conditions.Tolerances.Absolute)))),
            OffSurface { Reach: OffsetReach.Varying, Tangent: true } => IO.fail<OffsetCurves>(Fault.Of(RhinoReason.Unsupported, (nameof(OffSurface.Tangent), nameof(OffsetReach.Varying)))),
            OffSurface { Surface: var surface, Reach: OffsetReach.Varying varying } =>
                (from path in Products.Acquired(Products.Of(curve.ToNurbsCurve))
                 from heights in IO.lift(varying.Heights(conditions.Tolerances, path))
                 from offset in Products.OnGeometry([surface, path], IO.lift(() => Native.Geometry<Curve>(this, made => {
                     rasm_rhino_height[] rows = [.. heights.Map(static row => new rasm_rhino_height { parameter = row.Parameter, distance = row.Height })];
                     fixed (rasm_rhino_height* first = rows) {
                         rasm_rhino_curve_edit edit = new() {
                             kind = rasm_rhino_curve_edit_kind.offset_normal,
                             data = new() { offset = new() { surface = (void*)Interop.NativeGeometryConstPointer(surface), heights = first, height_count = (nuint)rows.Length, tolerance = conditions.Tolerances.Absolute } },
                         };
                         return ModelingNative.rasm_rhino_curve_edit_apply((void*)Interop.NativeGeometryConstPointer(path), &edit, (void**)made);
                     }
                 }, surface, path)))
                 select new OffsetCurves(offset)).Bracket(),
            OffSurface { Surface: var surface, Reach: OffsetReach.Distance { Value: var value }, Tangent: var tangent } =>
                Products.Of(() => tangent ? curve.OffsetTangentToSurface(surface, value) : curve.OffsetNormalToSurface(surface, value)).Map(static offset => new OffsetCurves(offset)),
            OffSurface { Surface: var surface, Reach: OffsetReach.Through { Point: var point }, Tangent: var tangent } =>
                Products.Accepted(() => (surface.ClosestPoint(point, out double u, out double v), (point - surface.PointAt(u, v)) * surface.NormalAt(u, v)))
                    .Bind(height => Products.Of(() => tangent ? curve.OffsetTangentToSurface(surface, height) : curve.OffsetNormalToSurface(surface, height)))
                    .Map(static offset => new OffsetCurves(offset)),
            Ribbon { Normal: var normal, Reach: var reach } ribbon =>
                from side in IO.lift(reach.Side(conditions.Tolerances, curve, normal))
                from made in Products.Of<Curve, (Curve[] Rails, Curve[] Sections, Brep[] Surfaces)>(() => (
                    curve.RibbonOffset(new RibbonOffsetParameters {
                        OffsetDistance = side.Distance,
                        OffsetLocation = side.Toward,
                        OffsetTolerance = conditions.Tolerances.Absolute,
                        OffsetPlaneVector3d = normal,
                        BlendRadius = ribbon.BlendRadius,
                        RebuildPointCount = ribbon.Fit.Settings.Points,
                        RefitTolerance = ribbon.Fit.Settings.Accuracy,
                        AlignCrossSections = ribbon.AlignSections,
                        RibbonSurfaceGenerationMethod = ribbon.Surfaces,
                        SweepCrossSections = ribbon.SweepSections.IfNone(Seq<Curve>()),
                        AutomaticSweepCrossSections = ribbon.SweepSections.IsNone,
                    }, out Curve[] rails, out Curve[] sections, out Brep[] breps), (rails, sections, breps)))
                from rails in Products.Many(() => made.Out.Rails, required: false)
                from sections in Products.Many(() => made.Out.Sections, required: false)
                from ribbons in Products.Many(() => made.Out.Surfaces, required: false)
                select new OffsetCurves(made.Value) { Rails = rails, Sections = sections, Ribbons = ribbons.Map(static GeometryBase (brep) => brep).Strict() },
        };

    private static IO<OffsetCurves> Sides(bool both, Func<double, IO<Seq<Curve>>> offset)
        => Products.Transfer((both ? Seq(1d, -1d) : Seq(1d)).Map(offset)).Map(static sides => new OffsetCurves(sides.Bind(static side => side)));
}
