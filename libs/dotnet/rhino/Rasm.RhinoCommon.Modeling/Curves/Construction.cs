using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document.Units;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record NurbsCurveFit(NurbsCurve Curve, Option<Line> MaximumSeparation, Option<(double Source, double Fit)> SeparationParameters);

public sealed record Ribbon(Curve Offset, Seq<Curve> Rails, Seq<Curve> CrossSections, Seq<GeometryBase> Surfaces);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CurveConstruction {

    // --- [FITS]

    public static IO<NurbsCurveFit> CreateNurbsCurveFit(Curve curve, Interval domain, NurbsCurveFitParameters rebuildOptions)
        => from answered in Products.Of(() => (
            Curve.CreateNurbsCurveFit(curve, domain, rebuildOptions, out Line separation, out double source, out double fit), (Separation: separation, Source: source, Fit: fit)))
           select new NurbsCurveFit(answered.Value, Conversions.Present(answered.Out.Separation),
               from source in Conversions.Present(answered.Out.Source)
               from fit in Conversions.Present(answered.Out.Fit)
               select (Source: source, Fit: fit));

    // --- [RIBBONS]

    public static IO<Ribbon> RibbonOffset(Curve curve, RibbonOffsetParameters parameters)
        => from answered in Products.Of(() => parameters.RibbonSurfaceGenerationMethod is RibbonOffsetSurfaceMethod.None
            ? (curve.RibbonOffset(parameters.OffsetDistance, parameters.BlendRadius, parameters.OffsetLocation, parameters.OffsetPlaneVector3d, parameters.OffsetTolerance,
                out Curve[] sections, out Surface[] ruled), (Rails: System.Array.Empty<Curve>(), Sections: sections, Surfaces: ruled))
            : (curve.RibbonOffset(parameters, out Curve[] rails, out Curve[] crossSections, out Brep[] breps), (Rails: rails, Sections: crossSections, Surfaces: (GeometryBase[])breps)))
           from rails in Products.Many(() => answered.Out.Rails, required: false)
           from sections in Products.Many(() => answered.Out.Sections, required: false)
           from surfaces in Products.Many(() => answered.Out.Surfaces, required: false)
           select new Ribbon(answered.Value, rails, sections, surfaces);

    // --- [OFFSETS]

    [SupportedOSPlatform("macos")]
    public static unsafe IO<NurbsCurve> OffsetNormal(Tolerances tolerances, Surface surface, Curve curve, Law height, Spacing sampling)
        => (from converted in Products.Acquired(Native.WithGeometry([curve], () => Conversions.Required(curve.ToNurbsCurve())))
            from path in Products.Of(() => converted)
            from stations in IO.lift(height.Sampling(sampling).Along(tolerances, path))
            let interior = stations.Filter(station => station.Parameter > path.Domain.T0 && station.Parameter < path.Domain.T1)
            let heights = (Parameter: path.Domain.T0, Normalized: 0d).Cons(interior).Add((Parameter: path.Domain.T1, Normalized: 1d))
                .Map(station => new rasm_rhino_radius_spline_data { t = station.Parameter, distance = height.At(station.Normalized) }).Strict()
            from offset in Native.Made<NurbsCurve>(nameof(OffsetNormal), [surface, path], (_, made) => {
                fixed (rasm_rhino_radius_spline_data* first = heights.AsSpan())
                    return NativeMethods.rasm_rhino_modeling_curve_offset_normal((void*)Interop.NativeGeometryConstPointer(surface),
                        (void*)Interop.NativeGeometryConstPointer(path), first, (nuint)heights.Count, (void**)made);
            })
            select offset).Bracket();

    // --- [TANGENCY]

    public static Fin<Circle> TangentCircle(Curve first, CurveAddress nearFirst, Curve second, CurveAddress nearSecond)
        => from circle in (CurveEvaluation.Resolve(first, nearFirst), CurveEvaluation.Resolve(second, nearSecond)).Apply((t1, t2) => Circle.TryFitCircleTT(first, second, t1, t2)).As()
           from valid in Fault.Unless(circle.IsValid, RhinoReason.Declined, circle)
           select circle;

    public static Fin<Circle> TangentCircle(Curve first, CurveAddress nearFirst, Curve second, CurveAddress nearSecond, Curve third, CurveAddress nearThird)
        => from circle in (CurveEvaluation.Resolve(first, nearFirst), CurveEvaluation.Resolve(second, nearSecond), CurveEvaluation.Resolve(third, nearThird))
            .Apply((t1, t2, t3) => Circle.TryFitCircleTTT(first, second, third, t1, t2, t3)).As()
           from valid in Fault.Unless(circle.IsValid, RhinoReason.Declined, circle)
           select circle;

    // --- [JOINS]

    public static IO<Curve> Joined(Tolerances tolerances, Seq<Curve> pieces, bool preserveDirection)
        => Products.Acquired(Products.Many(() => Curve.JoinCurves(pieces, tolerances.Absolute, preserveDirection)))
            .Bind(static joined => IO.lift(joined switch {
                [var only] => Fin.Succ(only),
                _ => Fault.Of(RhinoReason.Declined, joined.Count),
            })).BracketFail();

    // --- [CHAMFERS]

    public static Step<Curve> Chamfer(Tolerances tolerances, double before, double after)
        => Step.Derived<Curve>(curve =>
            from valid in IO.lift(Fault.Unless((before, after) is ( > 0d and < double.PositiveInfinity, > 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, (before, after)))
            from kinks in IO.lift(() => CurveEvaluation.Kinks(tolerances, curve, Continuity.G1_continuous))
            from corners in IO.lift(curve.IsClosed && kinks.Exists(t => t >= curve.Domain.T1)
                ? Reseated(curve, kinks.Filter(t => t < curve.Domain.T1).Last.IfNone(curve.Domain.T0), after / (before + after)).Map(_ => CurveEvaluation.Kinks(tolerances, curve, Continuity.G1_continuous))
                : kinks)
            from cuts in IO.lift(Cuts(curve, corners.Filter(t => t > curve.Domain.T0 && t < curve.Domain.T1), before, after))
            from chamfered in cuts.IsEmpty ? IO.pure(curve) : Cut(tolerances, curve, cuts)
            select chamfered);

    private static Fin<Unit> Reseated(Curve curve, double last, double share)
        => from whole in Conversions.Required(Some(curve.GetLength()).Filter(static length => length > 0d))
           from before in CurveEvaluation.Measured(curve, curve.Domain.T0, last)
           from seam in CurveMeasure.Length.Resolve(curve, double.Lerp(before, whole, share))
           from moved in Fault.Unless(curve.ChangeClosedCurveSeam(seam), RhinoReason.Declined, seam)
           select moved;

    private static Fin<Seq<Interval>> Cuts(Curve curve, Seq<double> corners, double before, double after)
        => from reached in CurveEvaluation.Reached(curve, corners.Add(curve.Domain.T1))
           let spans = reached.Init.Map(corner => new Interval(corner.Length - before, corner.Length + after)).Strict()
           let edges = 0d.Cons(spans.Map(static span => span.T1)).Zip(spans.Map(static span => span.T0).Add(reached[^1].Length), static (start, end) => new Interval(start, end))
           from apart in Products.Each(edges, static (edge, index) => Fault.Unless(edge.T0 < edge.T1, RhinoReason.OutOfRange, edge, index))
           from cuts in Products.Each(spans, (span, _) =>
               (CurveMeasure.Length.Resolve(curve, span.T0), CurveMeasure.Length.Resolve(curve, span.T1)).Apply(static (start, end) => new Interval(start, end)).As())
           select cuts;

    private static IO<Curve> Cut(Tolerances tolerances, Curve curve, Seq<Interval> cuts)
        => (from pieces in Products.Acquired(Products.Many(() => curve.Split(cuts.Bind(static cut => Seq(cut.T0, cut.T1)))))
            from lines in Products.Acquired(Products.Many<Curve>(() => cuts.Map(cut => new LineCurve(curve.PointAt(cut.T0), curve.PointAt(cut.T1)))))
            from joined in Joined(tolerances, pieces.Filter(piece => !cuts.Exists(cut => cut.IncludesParameter(piece.Domain.Mid))) + lines, preserveDirection: true)
            select joined).Bracket();
}
