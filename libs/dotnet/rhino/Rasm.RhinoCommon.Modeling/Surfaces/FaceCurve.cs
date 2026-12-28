using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class SurfaceMapping {
    public static readonly SurfaceMapping Pushup = new(static (surface, curve, span, tolerance) => Calls.Many<Curve>(() => [surface.Pushup(curve, tolerance, span)]));
    public static readonly SurfaceMapping Pullback = new(static (surface, curve, span, tolerance) => Calls.Many<Curve>(() => [surface.Pullback(curve, tolerance, span)]));
    public static readonly SurfaceMapping PullToFace = new(static (surface, curve, span, tolerance) => surface is BrepFace face
        ? (from piece in span == curve.Domain ? IO.pure(curve) : Scopes.Acquired(Calls.Of(() => curve.Trim(span)))
           from pulled in Calls.Many(() => Curve.PullToBrepFace(piece, face, tolerance))
           select pulled).Bracket()
        : IO.fail<Seq<Curve>>(Fault.Of(RhinoReason.Mismatched, (surface.ObjectType, ComponentIndexType.BrepFace))));

    [UseDelegateFromConstructor]
    internal partial IO<Seq<Curve>> Mapped(Surface surface, Curve curve, Interval span, double tolerance);
}

public closed record FaceCurve : IOperation<Surface, Shapes<Curve>> {
    public sealed record Geodesic(GeometryAddress From, GeometryAddress To) : FaceCurve;

    public sealed record Through(params Seq<GeometryAddress> Points) : FaceCurve {
        public bool Closed { get; init; }

        public bool CoveringSpace { get; init; }

        public Seq<double> Refinements { get; init; }

        [Range(0, int.MaxValue)] public int Insertions { get; init; } = 1;

        internal IO<Curve> Drawn(Surface surface, double tolerance) {
            return from valid in IO.lift(Fault.Unless(Points.Count >= 2, RhinoReason.Mismatched, Points.Count)
                       .Bind(_ => Fault.Unless(Insertions >= 0 && Refinements.ForAll(static accuracy => accuracy is >= 0d and < double.PositiveInfinity),
                           RhinoReason.OutOfRange, (Insertions, Refinements))))
                   from points in IO.lift(() => Calls.Each(Points, (point, index) => surface.Parameter(point, index, CoveringSpace)))
                   let ring = Closed && points[0] == points[^1] ? points.Init : points
                   from curve in Refinements switch {
                       [] => Calls.Of<Curve>(() => surface.InterpolatedCurveOnSurfaceUV(points, tolerance, Closed, CoveringSpace ? 1 : 0)),
                       [_] when !CoveringSpace && Insertions is 0 => Fitted(ring),
                       { Count: <= 3 } when !CoveringSpace && Refinements.ForAll(accuracy => accuracy == Refinements[0]) =>
                           IO.lift(() => toSeq(NurbsSurface.CreateCurveOnSurfacePoints(surface, ring, Refinements[0], Closed, Insertions, Refinements.Count)))
                               .Bind(solved => solved.IsEmpty ? IO.fail<Curve>(Fault.Of(RhinoReason.Declined, this)) : Fitted(solved)),
                       _ => Interpolant(points).Created(surface, tolerance),
                   }
                   select curve;

            IO<Curve> Fitted(Seq<Point2d> places) => Calls.Of<Curve>(() => NurbsSurface.CreateCurveOnSurface(surface, places, tolerance, Closed));
        }

        private Spline Interpolant(Seq<Point2d> points) {
            Seq<Point2d> path = Closed && !CoveringSpace && points[0] != points[^1] ? points.Add(points[0]) : points;
            Seq<double> distances = path.Zip(path.Tail, static (start, end) => start.DistanceTo(end)).Scan(0d, static (along, chord) => along + chord);
            Seq<(Point2d At, double Parameter, bool Fixed)> anchors = path.Zip(distances, static (at, along) => (At: at, Parameter: along, Fixed: true)).Strict();
            Seq<double> shares = toSeq(Range(1, Insertions)).Map(step => step / (Insertions + 1d)).Strict();
            return new Spline(anchors.Zip(anchors.Tail).Bind(span => span.First.Cons(shares.Map(share => (
                At: span.First.At + share * (span.Second.At - span.First.At), Parameter: double.Lerp(span.First.Parameter, span.Second.Parameter, share), Fixed: false)))).Add(anchors[^1]).Strict(),
                Refinements) { Periodic = Closed, CoveringSpace = CoveringSpace };
        }
    }

    public sealed record Spline(Seq<(Point2d At, double Parameter, bool Fixed)> Nodes, params Seq<double> Refinements) : FaceCurve {
        private unsafe delegate rhino_status SolveEntry(rhino_rows samples, ON_Geometry** curve);

        public bool Periodic { get; init; }

        public bool CoveringSpace { get; init; }

        public Option<int> Levels { get; init; }

        public nuint MaxSamples { get; init; }

        public unsafe IO<Seq<(Point2d At, double Parameter, Option<int> Node)>> Solved(Surface surface)
            => Prepared(surface, 0d, solve => Native.Rows<rhino_surface_node, (Point2d At, double Parameter, Option<int> Node)>(this,
                static row => (new Point2d(row.uv.X, row.uv.Y), row.parameter, Conversions.Present(row.node)), samples => solve(*samples, curve: null), surface));

        internal unsafe IO<Curve> Created(Surface surface, double tolerance)
            => Prepared(surface, tolerance, solve => Native.Geometry<Curve>(this, made => solve(default, (ON_Geometry**)made), surface));

        private unsafe IO<T> Prepared<T>(Surface surface, double tolerance, Func<SolveEntry, Fin<T>> use)
            => Calls.OnGeometry([surface], IO.lift(() =>
                from levels in Fault.Unless(Refinements.IsEmpty || Levels.ForAll(count => count == Refinements.Count), RhinoReason.Mismatched, (Refinements.Count, Levels))
                    .Map(_ => Levels.IfNone(int.Max(1, Refinements.Count)))
                from nodes in Calls.Each(Nodes, (node, index) => surface.Within(node.At, index, CoveringSpace)
                    .Map(uv => new rhino_surface_node { uv = new Vector2d(uv.X, uv.Y), parameter = node.Parameter, @fixed = node.Fixed }))
                from result in use((samples, curve) => {
                    fixed (rhino_surface_node* first = nodes.AsSpan())
                    fixed (double* tolerances = Refinements.AsSpan()) {
                        rhino_surface_curve_options options = new() {
                            tolerances = tolerances, levels = levels, max_samples = MaxSamples, periodic = Periodic, fitting_tolerance = tolerance,
                        };
                        return ModelingNative.rhino_surface_curve_solve((ON_Geometry*)Interop.NativeGeometryConstPointer(surface), first, (nuint)nodes.Count, &options, samples, curve);
                    }
                })
                select result));
    }

    public sealed record IsoCurves(SurfaceDirection Constant, Seq<double> Parameters) : FaceCurve {
        public bool Trimmed { get; init; } = true;
    }

    public sealed record Mapped(Curve Curve, SurfaceMapping Mapping) : FaceCurve {
        public Option<Interval> Domain { get; init; }
    }

    public IO<Shapes<Curve>> Run(Conditions conditions, Surface surface)
        => Calls.OnGeometry(this is Mapped { Curve: var guide } ? [surface, guide] : [surface], this switch {
            Geodesic path =>
                from start in IO.lift(() => surface.Parameter(path.From, 0))
                from end in IO.lift(() => surface.Parameter(path.To, 1))
                from distinct in IO.lift(Fault.Unless(start != end, RhinoReason.Repeated, end, 1))
                from shortest in Calls.Of(() => surface.ShortPath(start, end, conditions.Tolerances.Absolute))
                select new Shapes<Curve>(shortest),
            Through path => path.Drawn(surface, conditions.Tolerances.Absolute).Map(static curve => new Shapes<Curve>(curve)),
            Spline path => path.Created(surface, conditions.Tolerances.Absolute).Map(static curve => new Shapes<Curve>(curve)),
            IsoCurves iso =>
                from domain in IO.lift(() => surface.Domain(iso.Constant.Index))
                let across = iso.Constant.Across.Index
                from pieces in Scopes.Transfer(iso.Parameters.Map((parameter, index) => IO.lift(Conversions.Within(domain, parameter).MapFail(error => error.Indexed(index))).Bind(at => (surface, iso.Trimmed) switch {
                    (BrepFace face, true) => Calls.Many(() => face.TrimAwareIsoCurve(across, at), minimum: 0),
                    _ => Calls.Of(() => surface.IsoCurve(across, at)).Map(static curve => Seq(curve)),
                })))
                select Shapes<Curve>.Sourced(pieces, static made => new Shapes<Curve>(made)),
            Mapped { Curve: var curve, Mapping: var mapping, Domain: var domain } => IO.lift(() => curve.Subdomain(domain))
                .Bind(span => mapping.Mapped(surface, curve, span, conditions.Tolerances.Absolute)).Map(static curves => new Shapes<Curve>(curves)),
        });
}
