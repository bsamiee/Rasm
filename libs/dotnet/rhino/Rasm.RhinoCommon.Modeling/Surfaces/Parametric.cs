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
            ruled: static (held, ruled) => Products.Acquired(Products.Each(Seq(ruled.V.T0, ruled.V.T1).Map(v =>
                IO.lift(ParametricCurve.Function.Validated(u => ruled.Directrix(u) + (v * ruled.Ruling(u)), ruled.U, []))
                    .Bind(edge => edge.ToNurbs(held)))))
                .Bind(static edges => Products.Of(() => NurbsSurface.CreateRuledSurface(edges[0], edges[1]))).Bracket(),
            function: static (held, function) =>
                (from corners in Products.Acquired(Products.Of<Surface>(() => NurbsSurface.CreateFromCorners(
                    new Point3d(function.U.T0, function.V.T0, 0), new Point3d(function.U.T1, function.V.T0, 0),
                    new Point3d(function.U.T1, function.V.T1, 0), new Point3d(function.U.T0, function.V.T1, 0), held.Absolute)))
                 from morphed in Products.Acquired(Morphs.Morph(held, Seq(corners), new MorphKind.Point(p => function.Map(new Point2d(p.X, p.Y))), preserveStructure: false, quickPreview: false))
                 from surface in Products.Of(morphed[0].ToNurbsSurface)
                 select surface).Bracket());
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
            (cell[0] * frame.XAxis.X) + (cell[1] * frame.YAxis.X) + (cell[2] * frame.ZAxis.X) + (cell[3] * frame.OriginX),
            (cell[0] * frame.XAxis.Y) + (cell[1] * frame.YAxis.Y) + (cell[2] * frame.ZAxis.Y) + (cell[3] * frame.OriginY),
            (cell[0] * frame.XAxis.Z) + (cell[1] * frame.YAxis.Z) + (cell[2] * frame.ZAxis.Z) + (cell[3] * frame.OriginZ),
            cell[3]);
}
