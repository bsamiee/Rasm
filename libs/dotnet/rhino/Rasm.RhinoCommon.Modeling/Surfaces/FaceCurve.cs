using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

public closed record FaceCurve : IOperation<Surface, Shapes<Curve>> {
    public abstract IO<Shapes<Curve>> Run(Conditions conditions, Surface surface);

    public sealed record Geodesic(Point2d From, Point2d To) : FaceCurve {
        public override IO<Shapes<Curve>> Run(Conditions conditions, Surface surface)
            => Products.Of(() => surface.ShortPath(From, To, conditions.Tolerances.Absolute)).Map(static path => new Shapes<Curve>(path));
    }

    public sealed record Through(Seq<Point3d> Points) : FaceCurve {
        public override IO<Shapes<Curve>> Run(Conditions conditions, Surface surface)
            => Products.Of<Curve>(() => surface.InterpolatedCurveOnSurface(Points, conditions.Tolerances.Absolute)).Map(static curve => new Shapes<Curve>(curve));
    }

    public sealed record ThroughParameters(Seq<Point2d> Points) : FaceCurve {
        public bool Closed { get; init; }
        public Seq<double> Refinements { get; init; }

        public override unsafe IO<Shapes<Curve>> Run(Conditions conditions, Surface surface)
            => (Refinements.IsEmpty
                    ? Products.Of<Curve>(() => surface.InterpolatedCurveOnSurfaceUV(Points, conditions.Tolerances.Absolute, Closed, 0))
                    : from nodes in IO.lift(() => Points
                          .Zip(Points.Zip(Points.Tail, static (start, end) => start.DistanceTo(end)).Scan(0d, static (along, chord) => along + chord),
                              static (point, along) => new rasm_rhino_surface_node { uv = new Vector2d(point.X, point.Y), parameter = along, @fixed = true })
                          .ToArray())
                      let levels = Refinements.ToArray()
                      from solved in IO.lift(() => Native.Rows<rasm_rhino_surface_node, Point2d>(this, static row => new Point2d(row.uv.X, row.uv.Y), rows => {
                          fixed (rasm_rhino_surface_node* first = nodes)
                          fixed (double* tolerances = levels) {
                              return ModelingNative.rasm_rhino_surface_curve_solve(
                                  (void*)Interop.NativeGeometryConstPointer(surface), first, (nuint)nodes.Length, tolerances, levels.Length, Closed, *rows);
                          }
                      }, surface))
                      from curve in Products.Of<Curve>(() => NurbsSurface.CreateCurveOnSurface(surface, solved, conditions.Tolerances.Absolute, Closed))
                      select curve)
                .Map(static curve => new Shapes<Curve>(curve));
    }

    public sealed record Fitted(Seq<Point2d> Points) : FaceCurve {
        public bool Periodic { get; init; }

        public override IO<Shapes<Curve>> Run(Conditions conditions, Surface surface)
            => Products.Of<Curve>(() => NurbsSurface.CreateCurveOnSurface(surface, Points, conditions.Tolerances.Absolute, Periodic)).Map(static curve => new Shapes<Curve>(curve));
    }

    public sealed record IsoCurves(SurfaceDirection Constant, Seq<double> Parameters) : FaceCurve {
        public bool Trimmed { get; init; } = true;

        public override IO<Shapes<Curve>> Run(Conditions conditions, Surface surface)
            => Products.Transfer(Parameters.Map(parameter => IO.lift(() => Conversions.Within(Constant.Domain(surface), parameter)).Bind(at => (surface, Trimmed) switch {
                (BrepFace face, true) => Products.Many(() => face.TrimAwareIsoCurve(Constant.Across.Index, at), required: false),
                _ => Products.Of(() => surface.IsoCurve(Constant.Across.Index, at)).Map(static curve => Seq(curve)),
            })))
                .Map(static pieces => new Shapes<Curve>(pieces.Bind(static made => made)) {
                    Sources = pieces.Map(static (made, index) => made.Map(_ => Seq(index))).Bind(static rows => rows),
                });
    }

    public sealed record Lifted(Curve Parameters) : FaceCurve {
        public override IO<Shapes<Curve>> Run(Conditions conditions, Surface surface)
            => Products.Of(() => surface.Pushup(Parameters, conditions.Tolerances.Absolute)).Map(static curve => new Shapes<Curve>(curve));
    }

    public sealed record Pulled(Curve Space) : FaceCurve {
        public bool InParameters { get; init; }

        public override IO<Shapes<Curve>> Run(Conditions conditions, Surface surface)
            => (InParameters, surface) switch {
                (true, _) => Products.Of(() => surface.Pullback(Space, conditions.Tolerances.Absolute)).Map(static curve => new Shapes<Curve>(curve)),
                (false, BrepFace face) => Products.Many(() => Curve.PullToBrepFace(Space, face, conditions.Tolerances.Absolute)).Map(static curves => new Shapes<Curve>(curves)),
                (false, var other) => IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Mismatched, (other.ObjectType, typeof(BrepFace)))),
            };
    }
}
