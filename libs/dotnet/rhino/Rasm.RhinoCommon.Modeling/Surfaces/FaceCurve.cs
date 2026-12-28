using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct SurfaceNode(Point2d UV, double Parameter, bool Fixed = true);

public sealed record SurfaceSolution(Seq<SurfaceNode> Nodes, Seq<(int Input, int Sample)> Anchors, params Seq<NurbsCurve> Values) : Shapes<NurbsCurve>(Values) {
    public Option<NurbsCurve> Fitted => Values.Head;
}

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
    public sealed record Geodesic(Point2d From, Point2d To) : FaceCurve;

    public sealed record Through(Seq<Point3d> Points) : FaceCurve;

    public sealed record ThroughParameters(Seq<Point2d> Points) : FaceCurve {
        public bool Closed { get; init; }
        public bool CoveringSpace { get; init; }
        public Seq<double> Refinements { get; init; }

        internal Spline Interpolant() {
            Seq<Point2d> points = Closed && !CoveringSpace && Points[0] != Points[^1] ? Points.Add(Points[0]) : Points;
            Seq<double> distances = points.Zip(points.Tail, static (start, end) => start.DistanceTo(end)).Scan(0d, static (along, chord) => along + chord);
            Seq<SurfaceNode> anchors = points.Zip(distances, static (point, along) => new SurfaceNode(point, along)).Strict();
            Seq<SurfaceNode> nodes = anchors.Zip(anchors.Tail, static (start, end) =>
                Seq(start, new SurfaceNode((start.UV + end.UV) / 2d, (start.Parameter + end.Parameter) / 2d, Fixed: false))).Flatten().Add(anchors[^1]);
            return new Spline(nodes, Refinements) { Periodic = Closed, CoveringSpace = CoveringSpace };
        }
    }

    public sealed record Spline(Seq<SurfaceNode> Nodes, params Seq<double> Refinements) : FaceCurve {
        private delegate rhino_status SolveEntry(rhino_rows samples, void** curve);

        public bool Periodic { get; init; }
        public bool CoveringSpace { get; init; }

        public Option<int> Levels { get; init; }
        public nuint MaxSamples { get; init; }

        public IO<Seq<SurfaceNode>> Solved(Surface surface) => Solve(surface).Map(static solution => solution.Nodes);

        public unsafe IO<SurfaceSolution> Solve(Surface surface, Option<double> fittingTolerance = default)
            => Prepared(surface, fittingTolerance.IfNone(0d), solve => {
                static SurfaceSolution Solution(Seq<(SurfaceNode Node, Option<int> Input)> samples, params Seq<NurbsCurve> fitted)
                    => new(samples.Map(static sample => sample.Node).Strict(),
                        samples.Map(static (sample, index) => sample.Input.Map(input => (input, index))).Somes().Strict(), fitted);

                Fin<Seq<(SurfaceNode Node, Option<int> Input)>> Read(void** curve)
                    => Native.Rows<rhino_surface_sample, (SurfaceNode, Option<int>)>(this,
                        static row => (new SurfaceNode(new Point2d(row.uv.X, row.uv.Y), row.parameter, row.node >= 0), Conversions.Present(row.node)),
                        samples => solve(*samples, curve), surface);

                return fittingTolerance.IsSome
                    ? Shapes<NurbsCurve>.Reported(Read).Map(static result => Solution(result.Report, result.Value))
                    : IO.lift(() => Read(curve: null).Map(static samples => Solution(samples)));
            });

        internal unsafe IO<Curve> Created(Surface surface, double tolerance)
            => Prepared(surface, tolerance, solve => IO.lift(() => Native.Geometry<Curve>(this, made => solve(default, (void**)made), surface)));

        private unsafe IO<T> Prepared<T>(Surface surface, double tolerance, Func<SolveEntry, IO<T>> use)
            => Calls.OnGeometry([surface],
                from levels in IO.lift(() => Fault.Unless(Refinements.IsEmpty || Levels.ForAll(count => count == Refinements.Count),
                    RhinoReason.Mismatched, (Refinements.Count, Levels)).Map(_ => Levels.IfNone(int.Max(1, Refinements.Count))))
                from nodes in IO.lift(() => Calls.Each(Nodes, (node, index) => surface.Within(node.UV, index, CoveringSpace)
                    .Map(uv => new rhino_surface_node { uv = new Vector2d(uv.X, uv.Y), parameter = node.Parameter, @fixed = node.Fixed })))
                from result in use((samples, curve) => {
                    fixed (rhino_surface_node* first = nodes.AsSpan())
                    fixed (double* tolerances = Refinements.AsSpan()) {
                        rhino_surface_curve_options options = new() {
                            tolerances = tolerances, levels = levels, max_samples = MaxSamples, periodic = Periodic, fitting_tolerance = tolerance,
                        };
                        return ModelingNative.rhino_surface_curve_solve((ON_Geometry*)Interop.NativeGeometryConstPointer(surface), first, (nuint)nodes.Count, &options, samples, (ON_Geometry**)curve);
                    }
                })
                select result);
    }

    public sealed record Fitted(Seq<Point2d> Points) : FaceCurve {
        public bool Periodic { get; init; }
        public Option<(int Insertions, int Levels, double Tolerance)> Refinement { get; init; }
    }

    public sealed record IsoCurves(SurfaceDirection Constant, Seq<double> Parameters) : FaceCurve {
        public bool Trimmed { get; init; } = true;
    }

    public sealed record Mapped(Curve Curve, SurfaceMapping Mapping) : FaceCurve {
        public Option<Interval> Domain { get; init; }
    }

    public IO<Shapes<Curve>> Run(Conditions conditions, Surface surface) {
        static IO<Shapes<Curve>> One(IO<Curve> made) => made.Map(static curve => new Shapes<Curve>(curve));
        IO<Curve> Fit(Seq<Point2d> points, bool periodic)
            => Calls.Of<Curve>(() => NurbsSurface.CreateCurveOnSurface(surface, points, conditions.Tolerances.Absolute, periodic));
        IO<Curve> Solve(Spline path) => path.Created(surface, conditions.Tolerances.Absolute);
        IO<Seq<Point2d>> Parameters(ThroughParameters path)
            => IO.lift(() => Calls.Each(path.Points, (point, index) => surface.Within(point, index, path.CoveringSpace)));
        IO<Curve> Refine(Seq<Point2d> points, bool periodic, (int Insertions, int Levels, double Tolerance) refinement)
            => from valid in IO.lift(Fault.Unless(refinement is { Levels: >= 1 and <= 3, Insertions: >= 0, Tolerance: >= 0d and < double.PositiveInfinity },
                   RhinoReason.OutOfRange, refinement))
               from solved in IO.lift(() => toSeq(NurbsSurface.CreateCurveOnSurfacePoints(
                   surface, points, refinement.Tolerance, periodic, refinement.Insertions, refinement.Levels)))
               from present in IO.lift(Fault.Unless(!solved.IsEmpty, RhinoReason.Declined, this))
               from curve in Fit(solved, periodic)
               select curve;

        return Calls.OnGeometry(this switch {
            Mapped mapped => [surface, mapped.Curve],
            Through or ThroughParameters or Spline or Geodesic or Fitted or IsoCurves => [surface],
        }, this switch {
            IsoCurves iso =>
                from domain in IO.lift(() => surface.Domain(iso.Constant.Index))
                let across = iso.Constant.Across.Index
                from pieces in Scopes.Transfer(iso.Parameters.Map(parameter => IO.lift(Conversions.Within(domain, parameter)).Bind(at => (surface, iso.Trimmed) switch {
                    (BrepFace face, true) => Calls.Many(() => face.TrimAwareIsoCurve(across, at), minimum: 0),
                    _ => Calls.Of(() => surface.IsoCurve(across, at)).Map(static curve => Seq(curve)),
                })))
                select Shapes<Curve>.Sourced(pieces, static made => new Shapes<Curve>(made)),
            Mapped { Curve: var curve, Mapping: var mapping, Domain: var domain } => IO.lift(() => curve.Subdomain(domain))
                .Bind(span => mapping.Mapped(surface, curve, span, conditions.Tolerances.Absolute)).Map(static curves => new Shapes<Curve>(curves)),
            Geodesic path => One(
                from start in IO.lift(() => surface.Within(path.From, 0))
                from end in IO.lift(() => surface.Within(path.To, 1))
                from distinct in IO.lift(Fault.Unless(start != end, RhinoReason.Repeated, end, 1))
                from shortest in Calls.Of(() => surface.ShortPath(start, end, conditions.Tolerances.Absolute))
                select shortest),
            Through through => One(Calls.Of<Curve>(() => surface.InterpolatedCurveOnSurface(through.Points, conditions.Tolerances.Absolute))),
            ThroughParameters { Points.Count: < 2 } path => IO.fail<Shapes<Curve>>(Fault.Of(RhinoReason.Mismatched, path.Points.Count)),
            ThroughParameters { Refinements.IsEmpty: true } path =>
                One(Parameters(path).Bind(points => Calls.Of<Curve>(() =>
                    surface.InterpolatedCurveOnSurfaceUV(points, conditions.Tolerances.Absolute, path.Closed, path.CoveringSpace ? 1 : 0)))),
            ThroughParameters { CoveringSpace: false, Refinements: var levels, Closed: var closed } path
                when levels.Count <= 3 && levels.ForAll(value => value == levels[0]) =>
                One(Parameters(path).Bind(points => Refine(closed && points[0] == points[^1] ? points.Init : points, closed, (1, levels.Count, levels[0])))),
            ThroughParameters path => One(IO.lift(path.Interpolant).Bind(Solve)),
            Spline path => One(Solve(path)),
            Fitted fit => One(fit.Refinement.Match(
                Some: refinement => Refine(fit.Points, fit.Periodic, refinement),
                None: () => Fit(fit.Points, fit.Periodic))),
        });
    }
}
