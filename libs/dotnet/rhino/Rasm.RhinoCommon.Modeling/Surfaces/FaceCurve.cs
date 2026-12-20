using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

public closed record FaceCurve : IOperation<Surface, Shapes<Curve>> {

    // --- [CASES]

    public sealed record Geodesic(Point2d From, Point2d To) : FaceCurve;

    public sealed record Through(Seq<Point3d> Points) : FaceCurve;

    public sealed record ThroughParameters(Seq<Point2d> Points) : FaceCurve {
        public bool Closed { get; init; }
        public bool CoveringSpace { get; init; }
        public Seq<double> Refinements { get; init; }
    }

    public sealed record Fitted(Seq<Point2d> Points) : FaceCurve {
        public bool Periodic { get; init; }
        public Option<(int Insertions, int Levels, double Tolerance)> Refinement { get; init; }
    }

    public sealed record IsoCurves(SurfaceDirection Constant, Seq<double> Parameters) : FaceCurve {
        public bool Trimmed { get; init; } = true;
    }

    public sealed record Lifted(Curve Parameters) : FaceCurve {
        public Option<Interval> Domain { get; init; }
    }

    public sealed record Pullback(Curve Space) : FaceCurve {
        public Option<Interval> Domain { get; init; }
    }

    public sealed record Pulled(Curve Space) : FaceCurve;

    // --- [RUN]

    public unsafe IO<Shapes<Curve>> Run(Conditions conditions, Surface surface) {
        static IO<Shapes<Curve>> One(IO<Curve> made) => made.Map(static curve => new Shapes<Curve>(curve));
        IO<Curve> Fit(Seq<Point2d> points, bool periodic)
            => Calls.Of<Curve>(() => NurbsSurface.CreateCurveOnSurface(surface, points, conditions.Tolerances.Absolute, periodic));
        IO<Curve> Refine(Seq<Point2d> points, bool periodic, (int Insertions, int Levels, double Tolerance) refinement)
            => from valid in IO.lift(Fault.Unless(refinement is { Levels: >= 1 and <= 3, Insertions: >= 0, Tolerance: >= 0d and < double.PositiveInfinity },
                   RhinoReason.OutOfRange, refinement))
               from solved in IO.lift(() => toSeq(NurbsSurface.CreateCurveOnSurfacePoints(
                   surface, points, refinement.Tolerance, periodic, refinement.Insertions, refinement.Levels)))
               from present in IO.lift(Fault.Unless(!solved.IsEmpty, RhinoReason.Declined, this))
               from curve in Fit(solved, periodic)
               select curve;

        return Calls.OnGeometry(this switch {
            Lifted lifted => [surface, lifted.Parameters],
            Pullback pulled => [surface, pulled.Space],
            Pulled pulled => [surface, pulled.Space],
            Through or ThroughParameters or Geodesic or Fitted or IsoCurves => [surface],
        }, this switch {
            IsoCurves iso =>
                from domain in IO.lift(() => surface.Domain(iso.Constant.Index))
                let across = iso.Constant.Across.Index
                from pieces in Scopes.Transfer(iso.Parameters.Map(parameter => IO.lift(Conversions.Within(domain, parameter)).Bind(at => (surface, iso.Trimmed) switch {
                    (BrepFace face, true) => Calls.Many(() => face.TrimAwareIsoCurve(across, at), minimum: 0),
                    _ => Calls.Of(() => surface.IsoCurve(across, at)).Map(static curve => Seq(curve)),
                })))
                select Shapes<Curve>.Sourced(pieces, static made => new Shapes<Curve>(made)),
            Pulled pulled => surface is BrepFace face
                ? Calls.Many(() => Curve.PullToBrepFace(pulled.Space, face, conditions.Tolerances.Absolute)).Map(static curves => new Shapes<Curve>(curves))
                : IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Mismatched, (surface.ObjectType, ComponentIndexType.BrepFace))),
            Geodesic path => One(Calls.Of(() => surface.ShortPath(path.From, path.To, conditions.Tolerances.Absolute))),
            Through through => One(Calls.Of<Curve>(() => surface.InterpolatedCurveOnSurface(through.Points, conditions.Tolerances.Absolute))),
            Lifted lifted => One(Calls.Of(() => surface.Pushup(lifted.Parameters, conditions.Tolerances.Absolute, lifted.Domain.IfNone(Interval.Unset)))),
            Pullback pull => One(Calls.Of(() => surface.Pullback(pull.Space, conditions.Tolerances.Absolute, pull.Domain.IfNone(Interval.Unset)))),
            ThroughParameters { Points.Count: < 2 } path => IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Mismatched, path.Points.Count)),
            ThroughParameters { Refinements.IsEmpty: true } path =>
                One(Calls.Of<Curve>(() => surface.InterpolatedCurveOnSurfaceUV(path.Points, conditions.Tolerances.Absolute, path.Closed, path.CoveringSpace ? 1 : 0))),
            ThroughParameters { CoveringSpace: false, Refinements: var levels, Points: var points, Closed: var closed }
                when levels.Count <= 3 && levels.ForAll(value => value == levels[0]) =>
                One(Refine(closed && points[0] == points[^1] ? points.Init : points, closed, (1, levels.Count, levels[0]))),
            ThroughParameters path => One(
                from points in IO.lift(() => path.Closed && !path.CoveringSpace && path.Points[0] != path.Points[^1] ? path.Points.Add(path.Points[0]) : path.Points)
                let distances = points.Zip(points.Tail, static (start, end) => start.DistanceTo(end)).Scan(0d, static (along, chord) => along + chord)
                let anchors = points.Zip(distances, static (point, along) => new rhino_surface_node { uv = new Vector2d(point.X, point.Y), parameter = along, @fixed = true }).Strict()
                let nodes = anchors.Zip(anchors.Tail, static (start, end) => Seq(start, new rhino_surface_node {
                    uv = (start.uv + end.uv) / 2d, parameter = (start.parameter + end.parameter) / 2d,
                })).Flatten().Add(anchors[^1])
                from solved in IO.lift(() => Native.Rows<rhino_surface_node, Point2d>(this, static row => new Point2d(row.uv.X, row.uv.Y), rows => {
                    fixed (rhino_surface_node* first = nodes.AsSpan())
                    fixed (double* tolerances = path.Refinements.AsSpan()) {
                        return ModelingNative.rhino_surface_curve_solve(
                            (void*)Interop.NativeGeometryConstPointer(surface), first, (nuint)nodes.Count, tolerances, path.Refinements.Count, path.Closed, *rows);
                    }
                }, surface))
                from curve in Fit(solved, path.Closed)
                select curve),
            Fitted fit => One(fit.Refinement.Match(
                Some: refinement => Refine(fit.Points, fit.Periodic, refinement),
                None: () => Fit(fit.Points, fit.Periodic))),
        });
    }
}
