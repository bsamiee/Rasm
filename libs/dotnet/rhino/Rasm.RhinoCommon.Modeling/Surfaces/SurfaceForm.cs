using System.ComponentModel.DataAnnotations;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Deformation;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

public closed record SurfaceForm : IOperation<Plane, Shapes<Surface>> {
    public abstract IO<Shapes<Surface>> Run(Conditions conditions, Plane frame);

    private static IO<Shapes<Surface>> Placed(IO<NurbsSurface> made, Plane frame)
        => (from surface in Products.Acquired(made)
            from moved in Products.Accepted(() => surface.Transform(Transform.PlaneToPlane(Plane.WorldXY, frame)))
            select new Shapes<Surface>(surface)).BracketFail();

    public sealed record Flat(Interval U, Interval V) : SurfaceForm {
        public Option<(int UDegree, int VDegree, int UPoints, int VPoints)> Control { get; init; }

        public override IO<Shapes<Surface>> Run(Conditions conditions, Plane frame)
            => Control.Match(
                    Some: control => Products.Of<Surface>(() => NurbsSurface.CreateFromPlane(frame, U, V, control.UDegree, control.VDegree, control.UPoints, control.VPoints)),
                    None: () => Products.Of<Surface>(() => new PlaneSurface(frame, U, V)))
                .Map(static surface => new Shapes<Surface>(surface));
    }

    public sealed record Sphere([property: Range(double.Epsilon, double.MaxValue)] double Radius) : SurfaceForm {
        public override IO<Shapes<Surface>> Run(Conditions conditions, Plane frame)
            => Products.Of<Surface>(() => NurbsSurface.CreateFromSphere(new Rhino.Geometry.Sphere(frame, Radius))).Map(static surface => new Shapes<Surface>(surface));
    }

    public sealed record Cylinder([property: Range(double.Epsilon, double.MaxValue)] double Radius, Interval Height) : SurfaceForm {
        public override IO<Shapes<Surface>> Run(Conditions conditions, Plane frame)
            => Products.Of<Surface>(() => NurbsSurface.CreateFromCylinder(new Rhino.Geometry.Cylinder(new Circle(frame, Radius)) { Height1 = Height.T0, Height2 = Height.T1 }))
                .Map(static surface => new Shapes<Surface>(surface));
    }

    public sealed record Cone([property: Range(double.Epsilon, double.MaxValue)] double Radius, double Height) : SurfaceForm {
        public override IO<Shapes<Surface>> Run(Conditions conditions, Plane frame)
            => Products.Of<Surface>(() => NurbsSurface.CreateFromCone(new Rhino.Geometry.Cone(frame, Height, Radius))).Map(static surface => new Shapes<Surface>(surface));
    }

    public sealed record Torus([property: Range(double.Epsilon, double.MaxValue)] double Major, [property: Range(double.Epsilon, double.MaxValue)] double Minor) : SurfaceForm {
        public override IO<Shapes<Surface>> Run(Conditions conditions, Plane frame)
            => Products.Of<Surface>(() => NurbsSurface.CreateFromTorus(new Rhino.Geometry.Torus(frame, Major, Minor))).Map(static surface => new Shapes<Surface>(surface));
    }

    public sealed record Hyperboloid([property: Range(double.Epsilon, double.MaxValue)] double Waist, double Axial, Interval Span) : SurfaceForm {
        public override IO<Shapes<Surface>> Run(Conditions conditions, Plane frame)
            => Products.Of<Surface>(() => RevSurface.Create(
                    new Line(frame.PointAt(Waist, Waist * Span.T0, Axial * Span.T0), frame.PointAt(Waist, Waist * Span.T1, Axial * Span.T1)),
                    new Line(frame.Origin, frame.ZAxis, 1d)))
                .Map(static surface => new Shapes<Surface>(surface));
    }

    public sealed record Polynomial(PolynomialPatch Patch) : SurfaceForm {
        public override IO<Shapes<Surface>> Run(Conditions conditions, Plane frame)
            => Placed(
                (from net in IO.lift(() => Patch.Net)
                 let cells = toSeq(Range(0, net.Rows)).Bind(u => toSeq(Range(0, net.Columns)).Map(v => (U: u, V: v, Point: new Point4d(net[u, v][0], net[u, v][1], net[u, v][2], net[u, v][3])))).Strict()
                 from surface in Products.Acquired(Products.Of(() => NurbsSurface.Create(
                     dimension: 3, isRational: cells.Exists(static cell => cell.Point.W is not 1d), net.Rows, net.Columns, net.Rows, net.Columns)))
                 from shaped in Products.Accepted(() =>
                     cells.ForAll(cell => surface.Points.SetPoint(cell.U, cell.V, cell.Point))
                     && surface.KnotsU.CreateUniformKnots(1d) && surface.KnotsV.CreateUniformKnots(1d)
                     && surface.SetDomain(SurfaceDirection.U.Index, new Interval(Patch.U.Start, Patch.U.End))
                     && surface.SetDomain(SurfaceDirection.V.Index, new Interval(Patch.V.Start, Patch.V.End)))
                 select surface).BracketFail(),
                frame);
    }

    public sealed record Hermite(HermiteGrid Grid) : SurfaceForm {
        public override IO<Shapes<Surface>> Run(Conditions conditions, Plane frame)
            => Placed(
                (from hermite in use(() => new HermiteSurface(Grid.U.Count, Grid.V.Count))
                 from spannedU in IO.lift(() => Grid.U.ForEach((parameter, index) => hermite.SetUParameterAt(index, parameter)))
                 from spannedV in IO.lift(() => Grid.V.ForEach((parameter, index) => hermite.SetVParameterAt(index, parameter)))
                 from stationed in IO.lift(() => Grid.Stations.ForEach((station, index) => {
                     (int u, int v) = int.DivRem(index, Grid.V.Count);
                     hermite.SetPointAt(u, v, station.Point);
                     hermite.SetUTangentAt(u, v, station.UTangent);
                     hermite.SetVTangentAt(u, v, station.VTangent);
                     hermite.SetTwistAt(u, v, station.Twist);
                 }))
                 from surface in Products.Of(hermite.ToNurbsSurface)
                 select surface).Bracket(),
                frame);
    }

    public sealed record Ruled(Func<double, Point3d> Directrix, Func<double, Vector3d> Ruling, Interval U, Interval V) : SurfaceForm {
        public override IO<Shapes<Surface>> Run(Conditions conditions, Plane frame)
            => Products.Acquired(Products.Transfer(Seq(V.T0, V.T1).Map(v =>
                    new CurveForm.Function(u => Directrix(u) + v * Ruling(u), U).Run(conditions, frame).Bind(static made => made.Only))))
                .Bind(static edges => Products.Of<Surface>(() => NurbsSurface.CreateRuledSurface(edges[0], edges[1])))
                .Map(static surface => new Shapes<Surface>(surface))
                .Bracket();
    }

    public sealed record Function(Func<Point2d, Point3d> Point, Interval U, Interval V) : SurfaceForm {
        private const int Samples = 32;

        public override IO<Shapes<Surface>> Run(Conditions conditions, Plane frame)
            => (from reach in IO.lift(() => (
                     Reached(V, v => u => Point(new Point2d(u, v)), U),
                     Reached(U, u => v => Point(new Point2d(u, v)), V))
                    .Apply(static (u, v) => (U: u, V: v)).As())
                let placement = Transform.PlaneToPlane(Plane.WorldXY, frame)
                from sheet in Products.Acquired(Products.Of<Surface>(() => NurbsSurface.CreateFromCorners(
                    Point3d.Origin, new Point3d(reach.U, 0d, 0d), new Point3d(reach.U, reach.V, 0d), new Point3d(0d, reach.V, 0d), conditions.Tolerances.Absolute)))
                from morphed in Products.Acquired(new Deformed<Surface>(new Morph.Function(at => placement * Point(new Point2d(U.ParameterAt(at.X / reach.U), V.ParameterAt(at.Y / reach.V)))))
                    .Run(conditions, sheet)
                    .Bind(static made => made.Only))
                from surface in (
                    from traced in Products.Acquired(Products.Of(morphed.ToNurbsSurface))
                    from spanned in Products.Accepted(() => traced.SetDomain(SurfaceDirection.U.Index, U) && traced.SetDomain(SurfaceDirection.V.Index, V))
                    select traced).BracketFail()
                select new Shapes<Surface>(surface)).Bracket();

        private static Fin<double> Reached(Interval across, Func<double, Func<double, Point3d>> line, Interval along)
            => Products.Each(Seq(0d, 0.5d, 1d), (at, _) => Reach(line(across.ParameterAt(at)), along)).Map(static reaches => reaches.Max(0d));

        private static Fin<double> Reach(Func<double, Point3d> line, Interval along)
            => new Polyline(Enumerable.Range(0, Samples + 1).Select(sample => line(along.ParameterAt((double)sample / Samples)))).Length switch {
                > 0d and < double.PositiveInfinity and var reach => reach,
                var reach => Fault.Of(RhinoReason.Invalid, (along, reach)),
            };
    }
}
