using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SeamHandling { Fundamental, Covering }

// --- [MODELS] --------------------------------------------------------------------------

public closed record FaceCurve : IOperation<Surface, Shapes<Curve>> {

    // --- [CASES]

    public closed record Path : FaceCurve;

    public sealed record Geodesic(Point2d From, Point2d To) : Path;

    public sealed record Through(Seq<Point3d> Points) : Path;

    public sealed record ThroughParameters(Seq<Point2d> Points) : Path {
        public bool Closed { get; init; }
        public SeamHandling Seams { get; init; }
        public Seq<double> Refinements { get; init; }
    }

    public sealed record Fitted(Seq<Point2d> Points) : Path {
        public bool Periodic { get; init; }
        public Option<(int Insertions, int Levels, double Tolerance)> Refinement { get; init; }
    }

    public sealed record IsoCurves(SurfaceDirection Constant, Seq<double> Parameters) : FaceCurve {
        public bool Trimmed { get; init; } = true;
    }

    public sealed record Lifted(Curve Parameters) : Path {
        public Option<Interval> Domain { get; init; }
    }

    public sealed record Pullback(Curve Space) : Path {
        public Option<Interval> Domain { get; init; }
    }

    public sealed record Pulled(Curve Space) : FaceCurve;

    // --- [RUN]

    public unsafe IO<Shapes<Curve>> Run(Conditions conditions, Surface surface)
        => Products.OnGeometry(this switch {
            Lifted lifted => [surface, lifted.Parameters],
            Pullback pulled => [surface, pulled.Space],
            Pulled pulled => [surface, pulled.Space],
            Through or ThroughParameters or Geodesic or Fitted or IsoCurves => [surface],
        }, this switch {
            IsoCurves iso =>
                from domain in IO.lift(() => surface.Domain(iso.Constant.Index))
                let across = iso.Constant.Across.Index
                from pieces in Products.Transfer(iso.Parameters.Map(parameter => IO.lift(Conversions.Within(domain, parameter)).Bind(at => (surface, iso.Trimmed) switch {
                    (BrepFace face, true) => Products.Many(() => face.TrimAwareIsoCurve(across, at), minimum: 0),
                    _ => Products.Of(() => surface.IsoCurve(across, at)).Map(static curve => Seq(curve)),
                })))
                select Shapes<Curve>.Sourced(pieces, static made => new Shapes<Curve>(made)),
            Pulled pulled => surface is BrepFace face
                ? Products.Many(() => Curve.PullToBrepFace(pulled.Space, face, conditions.Tolerances.Absolute)).Map(static curves => new Shapes<Curve>(curves))
                : IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Mismatched, (surface.ObjectType, typeof(BrepFace)))),
            Path operation => (operation switch {
                Geodesic path => Products.Of(() => surface.ShortPath(path.From, path.To, conditions.Tolerances.Absolute)),
                Through through => Products.Of<Curve>(() => surface.InterpolatedCurveOnSurface(through.Points, conditions.Tolerances.Absolute)),
                Lifted lifted => Products.Of(() => surface.Pushup(lifted.Parameters, conditions.Tolerances.Absolute, lifted.Domain.IfNone(Interval.Unset))),
                Pullback pull => Products.Of(() => surface.Pullback(pull.Space, conditions.Tolerances.Absolute, pull.Domain.IfNone(Interval.Unset))),
                ThroughParameters { Points.Count: < 2 } path => IO.fail<Curve>(Fault.Of(RhinoReason.Mismatched, path.Points.Count)),
                ThroughParameters { Refinements.IsEmpty: true } path =>
                    Products.Of<Curve>(() => surface.InterpolatedCurveOnSurfaceUV(path.Points, conditions.Tolerances.Absolute, path.Closed, (int)path.Seams)),
                ThroughParameters { Seams: SeamHandling.Covering } path => IO.fail<Curve>(Fault.Of(RhinoReason.Unsupported, path)),
                ThroughParameters { Points: var points, Closed: var closed, Refinements: var refinements } =>
                    from anchors in IO.lift(() => points
                        .Zip(points.Zip(points.Tail, static (start, end) => start.DistanceTo(end)).Scan(0d, static (along, chord) => along + chord),
                            static (point, along) => new rhino_surface_node { uv = new Vector2d(point.X, point.Y), parameter = along, @fixed = true })
                        .Strict())
                    let nodes = (anchors.Zip(anchors.Tail, static (start, end) => Seq(start, new rhino_surface_node {
                        uv = (start.uv + end.uv) / 2d, parameter = (start.parameter + end.parameter) / 2d, @fixed = false,
                    })).Flatten() + anchors.Last.ToSeq()).ToArray()
                    let levels = refinements.ToArray()
                    from solved in IO.lift(() => Native.Rows<rhino_surface_node, Point2d>(operation, static row => new Point2d(row.uv.X, row.uv.Y), rows => {
                        fixed (rhino_surface_node* first = nodes)
                        fixed (double* tolerances = levels) {
                            return ModelingNative.rhino_surface_curve_solve(
                                (void*)Interop.NativeGeometryConstPointer(surface), first, (nuint)nodes.Length, tolerances, levels.Length, closed, *rows);
                        }
                    }, surface))
                    from curve in Products.Of<Curve>(() => NurbsSurface.CreateCurveOnSurface(surface, solved, conditions.Tolerances.Absolute, closed))
                    select curve,
                Fitted fit => fit.Refinement.Match(
                    Some: refinement =>
                        from valid in IO.lift(Fault.Unless(refinement is { Levels: >= 1 and <= 3, Insertions: >= 0, Tolerance: >= 0d and < double.PositiveInfinity },
                            RhinoReason.OutOfRange, refinement))
                        from solved in IO.lift(() => Conversions.Required(NurbsSurface.CreateCurveOnSurfacePoints(
                            surface, fit.Points, refinement.Tolerance, fit.Periodic, refinement.Insertions, refinement.Levels)))
                        from made in Products.Of<Curve>(() => NurbsSurface.CreateCurveOnSurface(surface, solved, conditions.Tolerances.Absolute, fit.Periodic))
                        select made,
                    None: () => Products.Of<Curve>(() => NurbsSurface.CreateCurveOnSurface(surface, fit.Points, conditions.Tolerances.Absolute, fit.Periodic))),
            }).Map(static curve => new Shapes<Curve>(curve)),
        });
}
