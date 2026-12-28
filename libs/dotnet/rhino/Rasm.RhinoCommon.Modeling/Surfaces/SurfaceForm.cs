using System.ComponentModel.DataAnnotations;
using Rasm.Geometry.Curves;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record SurfaceForm : ISingleOperation<Plane, Surface> {
    public sealed record Covering(params Seq<Point3d> Extent) : SurfaceForm {
        [Range(0d, double.MaxValue)] public double Padding { get; init; }
    }

    public sealed record Hyperboloid([property: Range(double.Epsilon, double.MaxValue)] double Waist, double Axial, Interval Span) : SurfaceForm;

    public sealed record Grid(Seq<Point3d> Points, int UCount) : SurfaceForm {
        [Range(1, KnotChange.MaximumDegree)] public int UDegree { get; init; } = 3;

        [Range(1, KnotChange.MaximumDegree)] public int VDegree { get; init; } = 3;

        public Option<(bool UClosed, bool VClosed)> Through { get; init; } = (false, false);
    }

    public sealed record Spline(ControlNet Net) : SurfaceForm;

    public sealed record Hermite(Seq<double> U, Seq<double> V, Seq<(Point3d Point, Vector3d UTangent, Vector3d VTangent, Vector3d Twist)> Stations) : SurfaceForm;

    public sealed record Ruled(Func<double, Point3d> Directrix, Func<double, Vector3d> Ruling, Interval U, Interval V) : SurfaceForm;

    public sealed record Function(Func<Point2d, Point3d> Point, Interval U, Interval V) : SurfaceForm;

    public IO<Surface> Run(Conditions conditions, Plane frame)
        => IO.lift(Fault.Unless(frame.IsValid, RhinoReason.Invalid, frame)).Bind(_ => this switch {
            Covering { Padding: not (>= 0d and < double.PositiveInfinity) } covering => IO.fail<Surface>(Fault.Of(RhinoReason.OutOfRange, covering.Padding)),
            Covering { Extent: var extent, Padding: var padding } => Calls.Of<Surface>(() => PlaneSurface.CreatePseudoInfinitePlane(frame, extent, padding)),
            Hyperboloid { Waist: not (> 0d and < double.PositiveInfinity) } hyperboloid => IO.fail<Surface>(Fault.Of(RhinoReason.OutOfRange, hyperboloid.Waist)),
            Hyperboloid { Axial: var axial } when axial is 0d || !RhinoMath.IsValidDouble(axial) => IO.fail<Surface>(Fault.Of(RhinoReason.OutOfRange, axial)),
            Hyperboloid { Span: { IsValid: false } or { IsSingleton: true } } hyperboloid => IO.fail<Surface>(Fault.Of(RhinoReason.OutOfRange, hyperboloid.Span)),
            Hyperboloid { Waist: var waist, Axial: var axial, Span: var span } =>
                new Line(frame.PointAt(waist, waist * span.T0, axial * span.T0), frame.PointAt(waist, waist * span.T1, axial * span.T1)) switch {
                    { IsValid: true } ruling => Calls.Of<Surface>(() => RevSurface.Create(ruling, new Line(frame.Origin, frame.ZAxis, 1d))),
                    var ruling => IO.fail<Surface>(Fault.Of(RhinoReason.Invalid, ruling)),
                },
            Grid { Points: var points, UCount: var uCount, UDegree: var uDegree, VDegree: var vDegree } grid =>
                from complete in IO.lift(Fault.Unless(uCount > 0 && points.Count % uCount is 0, RhinoReason.OutOfRange, (Points: points.Count, UCount: uCount)))
                let vCount = points.Count / uCount
                from fits in IO.lift(Degrees(uDegree, vDegree, uCount, vCount))
                from surface in Placed(frame, Calls.Of(() => grid.Through.Match(
                    Some: closed => NurbsSurface.CreateThroughPoints(points, uCount, vCount, uDegree, vDegree, closed.UClosed, closed.VClosed),
                    None: () => NurbsSurface.CreateFromPoints(points, uCount, vCount, uDegree, vDegree))))
                select surface,
            Spline { Net: { Axes.Count: not 2 } net } => IO.fail<Surface>(Fault.Of(RhinoReason.Mismatched, (nameof(ControlNet.Axes), net.Axes.Count))),
            Spline { Net: var net } => Placed(frame, Calls.Of(() => Lowered(net))),
            Hermite { U: var u, V: var v, Stations: var stations } when !Rising(u) || !Rising(v) || stations.Count != (long)u.Count * v.Count =>
                IO.fail<Surface>(Fault.Of(RhinoReason.OutOfRange, (U: u.Count, V: v.Count, Stations: stations.Count))),
            Hermite grid => Placed(frame,
                (from hermite in use(() => new HermiteSurface(grid.U.Count, grid.V.Count))
                 from spannedU in IO.lift(() => grid.U.ForEach((parameter, index) => hermite.SetUParameterAt(index, parameter)))
                 from spannedV in IO.lift(() => grid.V.ForEach((parameter, index) => hermite.SetVParameterAt(index, parameter)))
                 from assigned in IO.lift(() => grid.Stations.ForEach((station, index) => {
                     (int u, int v) = int.DivRem(index, grid.V.Count);
                     hermite.SetPointAt(u, v, station.Point);
                     hermite.SetUTangentAt(u, v, station.UTangent);
                     hermite.SetVTangentAt(u, v, station.VTangent);
                     hermite.SetTwistAt(u, v, station.Twist);
                 }))
                 from surface in Calls.Of(hermite.ToNurbsSurface)
                 select surface).Bracket()),
            Ruled { Directrix: var directrix, Ruling: var ruling, U: var u, V: var v } =>
                Scopes.Acquired(Scopes.Transfer(Seq(v.T0, v.T1)
                    .Map(at => new CurveForm.Function(t => directrix(t) + at * ruling(t), u).Run(conditions, frame))))
                    .Bind(static edges => Calls.Of<Surface>(() => NurbsSurface.CreateRuledSurface(edges[0], edges[1])))
                    .Bracket(),
            Function { Point: var point, U: var u, V: var v } =>
                (from reachU in Reach(conditions, v, u, (across, along) => point(new Point2d(along, across)))
                 from reachV in Reach(conditions, u, v, (across, along) => point(new Point2d(across, along)))
                 let placement = Transform.PlaneToPlane(Plane.WorldXY, frame)
                 from sheet in Scopes.Acquired(Calls.Of<Surface>(() => NurbsSurface.CreateFromCorners(
                     Point3d.Origin, new Point3d(reachU, 0d, 0d), new Point3d(reachU, reachV, 0d), new Point3d(0d, reachV, 0d), conditions.Tolerances.Absolute)))
                 from morphed in Scopes.Acquired(new Deformed<Surface>
                     (new Morph.Function(at => placement * point(new Point2d(u.ParameterAt(at.X / reachU), v.ParameterAt(at.Y / reachV)))))
                     .Run(conditions, sheet))
                 from surface in (
                     from traced in Scopes.Acquired(Calls.Of(morphed.ToNurbsSurface))
                     from spanned in Calls.Accepted(() => traced.SetDomain(SurfaceDirection.U.Index, u) && traced.SetDomain(SurfaceDirection.V.Index, v))
                     select (Surface)traced).BracketFail()
                 select surface).Bracket(),
        });

    internal static Fin<Unit> Degrees(int u, int v, int uPoints, int vPoints, int limit = int.MaxValue)
        => Fault.Unless(KnotChange.Fits(u, uPoints, limit) && KnotChange.Fits(v, vPoints, limit), RhinoReason.OutOfRange, (u, v, uPoints, vPoints));

    private static bool Rising(Seq<double> values) => values.Count >= 2 && values.ForAll(RhinoMath.IsValidDouble) && values.Zip(values.Tail).ForAll(static pair => pair.First < pair.Second);

    internal static NurbsSurface Lowered(ControlNet net) {
        (KnotVector u, KnotVector v) = (net.Axes[0], net.Axes[1]);
        NurbsSurface surface = NurbsSurface.Create(dimension: 3, net.IsRational, u.Degree + 1, v.Degree + 1, u.Count, v.Count);
        u.HostKnots.ForEach((knot, index) => surface.KnotsU[index] = knot);
        v.HostKnots.ForEach((knot, index) => surface.KnotsV[index] = knot);
        net.Controls.ForEach((control, index) => surface.Points.SetPoint(index % u.Count, index / u.Count, control.ToPoint4d()));
        return surface;
    }

    private static IO<Surface> Placed(Plane frame, IO<NurbsSurface> made)
        => (from surface in Scopes.Acquired(made)
            from moved in Calls.Accepted(() => surface.Transform(Transform.PlaneToPlane(Plane.WorldXY, frame)))
            select (Surface)surface).BracketFail();

    private static IO<double> Reach(Conditions conditions, Interval across, Interval along, Func<double, double, Point3d> point)
        => Calls.Each(Seq(0d, 0.5d, 1d).Map(at => Scopes.Acquired(CurveForm.Traced(conditions, t => point(across.ParameterAt(at), t), Seq(along.T0, along.T1)))
                .Map(static traced => traced.GetLength())
                .Bracket()))
            .Bind(reaches => reaches.Max(0d) switch {
                > 0d and < double.PositiveInfinity and var reach => IO.pure(reach),
                var reach => IO.fail<double>(Fault.Of(RhinoReason.Invalid, (along, reach))),
            });
}
