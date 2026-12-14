using System.Runtime.Intrinsics;
using Rasm.Geometry;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Modeling.Curves;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record ParametricSurface {
    public sealed record Ruled(Func<double, Point3d> Directrix, Func<double, Vector3d> Ruling, Interval U, Interval V) : ParametricSurface;

    public sealed record Function(Func<Point2d, Point3d> Map, Interval U, Interval V) : ParametricSurface;

    public IO<NurbsSurface> ToNurbs(Tolerances tolerances)
        => Switch(
            tolerances,
            ruled: static (held, ruled) => Products.Acquired(Products.Transfer(Seq(ruled.V.T0, ruled.V.T1).Map(v =>
                IO.lift(ParametricCurve.Function.Validated(u => ruled.Directrix(u) + v * ruled.Ruling(u), ruled.U, []))
                    .Bind(edge => edge.ToNurbs(held)))))
                .Bind(static edges => Products.Of(() => NurbsSurface.CreateRuledSurface(edges[0], edges[1]))).Bracket(),
            function: static (held, function) =>
                (from reach in IO.lift(() => (
                     Crossed(function.V, v => CurveLowerings.Reach(u => function.Map(new Point2d(u, v)), function.U)),
                     Crossed(function.U, u => CurveLowerings.Reach(v => function.Map(new Point2d(u, v)), function.V)))
                        .Apply(static (u, v) => (U: u, V: v)).As())
                 from sheet in Products.Acquired(Products.Of<Surface>(() => NurbsSurface.CreateFromCorners(
                    Point3d.Origin, new Point3d(reach.U, 0d, 0d), new Point3d(reach.U, reach.V, 0d), new Point3d(0d, reach.V, 0d), held.Absolute)))
                 from morphed in Products.Acquired(Morphs.Morph(
                    held, Seq(sheet),
                    new MorphKind.Point(at => function.Map(new Point2d(function.U.ParameterAt(at.X / reach.U), function.V.ParameterAt(at.Y / reach.V)))),
                    preserveStructure: false, quickPreview: false))
                 from surface in (
                     from traced in Products.Acquired(Products.Of(morphed[0].ToNurbsSurface))
                     from spanned in Products.Accepted(() => traced.SetDomain(SurfaceDirection.U.Index, function.U) && traced.SetDomain(SurfaceDirection.V.Index, function.V))
                     select traced).BracketFail()
                 select surface).Bracket());

    private static Fin<double> Crossed(Interval across, Func<double, Fin<double>> reach)
        => Products.Each(Seq(0d, 0.5, 1d), (at, _) => reach(across.ParameterAt(at))).Map(static reaches => reaches.Max(0d));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SurfaceLowerings {
    extension(PolynomialPatch patch) {
        public IO<NurbsSurface> ToNurbs(Plane frame)
            => (from net in IO.lift(() => patch.Net)
                let cells = toSeq(Range(0, net.Rows)).Bind(u => toSeq(Range(0, net.Columns)).Map(v => (U: u, V: v, Place: Placed(net[u, v], frame)))).Strict()
                from surface in Products.Acquired(IO.lift(() => Conversions.Required(
                    NurbsSurface.Create(dimension: 3, isRational: cells.Exists(static cell => cell.Place.W is not 1d), net.Rows, net.Columns, net.Rows, net.Columns))))
                from shaped in Products.Accepted(() =>
                    cells.ForAll(cell => surface.Points.SetPoint(cell.U, cell.V, cell.Place))
                    && surface.KnotsU.CreateUniformKnots(1d) && surface.KnotsV.CreateUniformKnots(1d)
                    && surface.SetDomain(SurfaceDirection.U.Index, new Interval(patch.U.Start, patch.U.End))
                    && surface.SetDomain(SurfaceDirection.V.Index, new Interval(patch.V.Start, patch.V.End)))
                from valid in Products.Of(() => surface)
                select valid).BracketFail();
    }

    private static Point4d Placed(Vector256<double> cell, Plane frame)
        => new(
            cell[0] * frame.XAxis.X + cell[1] * frame.YAxis.X + cell[2] * frame.ZAxis.X + cell[3] * frame.OriginX,
            cell[0] * frame.XAxis.Y + cell[1] * frame.YAxis.Y + cell[2] * frame.ZAxis.Y + cell[3] * frame.OriginY,
            cell[0] * frame.XAxis.Z + cell[1] * frame.YAxis.Z + cell[2] * frame.ZAxis.Z + cell[3] * frame.OriginZ,
            cell[3]);
}
