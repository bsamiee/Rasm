using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [MODELS] --------------------------------------------------------------------------

public closed record OffsetReach {
    public sealed record Distance(double Value) : OffsetReach;

    public sealed record Through(Point3d Point) : OffsetReach;

    public sealed record Varying(Law Height, Spacing Sampling) : OffsetReach {
        internal Fin<Seq<(double Parameter, double Height)>> Heights(Tolerances tolerances, Curve curve)
            => from stations in Sampling.On(tolerances, curve)
               from whole in Fault.Unless(curve.GetLength() > 0d, RhinoReason.Declined, curve.Domain).Map(_ => curve.GetLength())
               select toSeq(curve.Domain.T0.Cons(stations).Add(curve.Domain.T1).Distinct().Order())
                   .Map(t => (Parameter: t, Height: Height.At(curve.GetLength(new Interval(curve.Domain.T0, t)) / whole)))
                   .Strict();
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
                 from pieces in Products.Transfer((both ? Seq(1d, -1d) : Seq(1d)).Map(sign => Products.Many(() =>
                     curve.OffsetOnSurface(sheet, [.. heights.Map(static row => row.Parameter)], [.. heights.Map(row => row.Height * sign)], conditions.Tolerances.Absolute))))
                 select new OffsetCurves(pieces.Bind(static piece => piece))).Bracket(),
            InPlane { Plane: var plane, Reach: var reach, BothSides: var both, Loose: var loose, Corners: var corners, Ends: var ends } =>
                from side in IO.lift(reach.Side(conditions.Tolerances, curve, plane.ZAxis))
                from pieces in Products.Transfer((both ? Seq(side.Toward, side.Foot + (side.Foot - side.Toward)) : Seq(side.Toward)).Map(toward => Products.Many(() =>
                    curve.Offset(toward, plane.ZAxis, side.Distance, conditions.Tolerances.Absolute, conditions.Tolerances.Angle, loose, corners, ends))))
                select new OffsetCurves(pieces.Bind(static piece => piece)),
            OnSurface { Face: var face, Reach: var reach, BothSides: var both } => ((reach, both) switch {
                (OffsetReach.Through { Point: var point }, false) =>
                    Products.Accepted(() => (face.ClosestPoint(point, out double u, out double v), new Point2d(u, v)))
                        .Bind(at => Products.Many(() => curve.OffsetOnSurface(face, at, conditions.Tolerances.Absolute))),
                (OffsetReach.Through { Point: var point }, true) =>
                    Products.Accepted(() => (curve.ClosestPoint(point, out double t), point.DistanceTo(curve.PointAt(t))))
                        .Bind(distance => Products.Transfer(Seq(distance, -distance).Map(signed => Products.Many(() => curve.OffsetOnSurface(face, signed, conditions.Tolerances.Absolute)))))
                        .Map(static pieces => pieces.Bind(static piece => piece)),
                (OffsetReach.Distance { Value: var value }, _) =>
                    Products.Transfer((both ? Seq(value, -value) : Seq(value)).Map(signed => Products.Many(() => curve.OffsetOnSurface(face, signed, conditions.Tolerances.Absolute))))
                        .Map(static pieces => pieces.Bind(static piece => piece)),
                (OffsetReach.Varying varying, _) =>
                    IO.lift(varying.Heights(conditions.Tolerances, curve))
                        .Bind(heights => Products.Transfer((both ? Seq(1d, -1d) : Seq(1d)).Map(sign => Products.Many(() =>
                            curve.OffsetOnSurface(face, [.. heights.Map(static row => row.Parameter)], [.. heights.Map(row => row.Height * sign)], conditions.Tolerances.Absolute)))))
                        .Map(static pieces => pieces.Bind(static piece => piece)),
            }).Map(static pieces => new OffsetCurves(pieces)),
            OffSurface { Surface: var surface, Reach: var reach, Tangent: var tangent } => (reach, tangent) switch {
                (OffsetReach.Varying, true) => IO.fail<OffsetCurves>(Fault.Of(RhinoReason.Unsupported, (nameof(OffSurface.Tangent), nameof(OffsetReach.Varying)))),
                (OffsetReach.Varying varying, false) =>
                    (from path in Products.Acquired(Products.Of(curve.ToNurbsCurve))
                     from heights in IO.lift(varying.Heights(conditions.Tolerances, path))
                     from offset in Products.OnGeometry([surface, path], IO.lift(() => Native.Geometry<Curve>(this, made => {
                         rasm_rhino_height[] rows = [.. heights.Map(static row => new rasm_rhino_height { parameter = row.Parameter, distance = row.Height })];
                         fixed (rasm_rhino_height* first = rows) {
                             rasm_rhino_curve_edit edit = new() {
                                 kind = rasm_rhino_curve_edit_kind.offset_normal,
                                 data = new() { offset = new() { surface = (void*)Interop.NativeGeometryConstPointer(surface), heights = first, height_count = (nuint)rows.Length } },
                             };
                             return ModelingNative.rasm_rhino_curve_edit_apply((void*)Interop.NativeGeometryConstPointer(path), &edit, (void**)made);
                         }
                     }, surface, path)))
                     select new OffsetCurves(offset)).Bracket(),
                (OffsetReach.Distance { Value: var value }, _) =>
                    Products.Of(() => tangent ? curve.OffsetTangentToSurface(surface, value) : curve.OffsetNormalToSurface(surface, value)).Map(static offset => new OffsetCurves(offset)),
                (OffsetReach.Through { Point: var point }, _) =>
                    Products.Accepted(() => (surface.ClosestPoint(point, out double u, out double v), (point - surface.PointAt(u, v)) * surface.NormalAt(u, v)))
                        .Bind(height => Products.Of(() => tangent ? curve.OffsetTangentToSurface(surface, height) : curve.OffsetNormalToSurface(surface, height)))
                        .Map(static offset => new OffsetCurves(offset)),
            },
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
}
