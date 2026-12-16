using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record FaceCurve : IOperation<Surface, Shapes<Curve>> {

    // --- [CASES]

    public sealed record Geodesic(Point2d From, Point2d To) : FaceCurve;

    public sealed record Through(Seq<Point3d> Points) : FaceCurve;

    public sealed record ThroughParameters(Seq<Point2d> Points) : FaceCurve {
        public bool Closed { get; init; }
        public Seq<double> Refinements { get; init; }
    }

    public sealed record Fitted(Seq<Point2d> Points) : FaceCurve {
        public bool Periodic { get; init; }
    }

    public sealed record IsoCurves(SurfaceDirection Constant, Seq<double> Parameters) : FaceCurve {
        public bool Trimmed { get; init; } = true;
    }

    public sealed record Lifted(Curve Parameters) : FaceCurve;

    public sealed record Pulled(Curve Space) : FaceCurve {
        public bool InParameters { get; init; }
    }

    // --- [RUN]

    public unsafe IO<Shapes<Curve>> Run(Conditions conditions, Surface surface)
        => this switch {
            Geodesic { From: var from, To: var to } => Products.Of(() => surface.ShortPath(from, to, conditions.Tolerances.Absolute)).Map(static curve => new Shapes<Curve>(curve)),
            Through { Points: var points } => Products.Of<Curve>(() => surface.InterpolatedCurveOnSurface(points, conditions.Tolerances.Absolute)).Map(static curve => new Shapes<Curve>(curve)),
            ThroughParameters { Points: var points, Closed: var closed, Refinements.IsEmpty: true } =>
                Products.Of<Curve>(() => surface.InterpolatedCurveOnSurfaceUV(points, conditions.Tolerances.Absolute, closed, 0)).Map(static curve => new Shapes<Curve>(curve)),
            ThroughParameters { Points: var points, Closed: var closed, Refinements: var refinements } =>
                from anchors in IO.lift(() => points
                    .Zip(points.Zip(points.Tail, static (start, end) => start.DistanceTo(end)).Scan(0d, static (along, chord) => along + chord),
                        static (point, along) => new rasm_rhino_surface_node { uv = new Vector2d(point.X, point.Y), parameter = along, @fixed = true })
                    .Strict())
                let nodes = (anchors.Zip(anchors.Tail, static (start, end) => Seq(start, new rasm_rhino_surface_node {
                    uv = (start.uv + end.uv) / 2d, parameter = (start.parameter + end.parameter) / 2d, @fixed = false,
                })).Flatten() + anchors.Last.ToSeq()).ToArray()
                let levels = refinements.ToArray()
                from solved in IO.lift(() => Native.Rows<rasm_rhino_surface_node, Point2d>(this, static row => new Point2d(row.uv.X, row.uv.Y), rows => {
                    fixed (rasm_rhino_surface_node* first = nodes)
                    fixed (double* tolerances = levels) {
                        return ModelingNative.rasm_rhino_surface_curve_solve(
                            (void*)Interop.NativeGeometryConstPointer(surface), first, (nuint)nodes.Length, tolerances, levels.Length, closed, *rows);
                    }
                }, surface))
                from curve in Products.Of<Curve>(() => NurbsSurface.CreateCurveOnSurface(surface, solved, conditions.Tolerances.Absolute, closed))
                select new Shapes<Curve>(curve),
            Fitted { Points: var points, Periodic: var periodic } =>
                Products.Of<Curve>(() => NurbsSurface.CreateCurveOnSurface(surface, points, conditions.Tolerances.Absolute, periodic)).Map(static curve => new Shapes<Curve>(curve)),
            IsoCurves { Constant: var constant, Parameters: var parameters, Trimmed: var trimmed } =>
                Products.Transfer(parameters.Map(parameter => IO.lift(() => Conversions.Within(constant.Domain(surface), parameter)).Bind(at => (surface, trimmed) switch {
                    (BrepFace face, true) => Products.Many(() => face.TrimAwareIsoCurve(constant.Across.Index, at), required: false),
                    _ => Products.Of(() => surface.IsoCurve(constant.Across.Index, at)).Map(static curve => Seq(curve)),
                })))
                    .Map(static pieces => Shapes<Curve>.Sourced(pieces, static made => new Shapes<Curve>(made))),
            Lifted { Parameters: var parameters } => Products.Of(() => surface.Pushup(parameters, conditions.Tolerances.Absolute)).Map(static curve => new Shapes<Curve>(curve)),
            Pulled { Space: var space, InParameters: true } => Products.Of(() => surface.Pullback(space, conditions.Tolerances.Absolute)).Map(static curve => new Shapes<Curve>(curve)),
            Pulled { Space: var space } => surface switch {
                BrepFace face => Products.Many(() => Curve.PullToBrepFace(space, face, conditions.Tolerances.Absolute)).Map(static curves => new Shapes<Curve>(curves)),
                var other => IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Mismatched, (other.ObjectType, typeof(BrepFace)))),
            },
        };
}
