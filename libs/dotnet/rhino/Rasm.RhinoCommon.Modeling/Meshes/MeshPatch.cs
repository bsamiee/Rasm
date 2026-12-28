using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record MeshPatch : IOperation<Seq<Curve>, Shapes<Mesh>> {
    public static MeshPatch Polygon { get; } = new Plain(nameof(Polygon));

    private sealed record Plain(string Name) : MeshPatch { public override string ToString() => Name; }

    public sealed record Boundary : MeshPatch { public Option<MeshingParameters> Meshing { get; init; } }

    public sealed record Lines(int MaximumSides) : MeshPatch;

    public sealed record Filled : MeshPatch {
        public Option<Surface> Pullback { get; init; }
        public Seq<Curve> InnerBothSides { get; init; }
        public Seq<Point3d> InnerPoints { get; init; }
        public Seq<Curve> Holes { get; init; }
    }

    public sealed record OnPerimeter(Surface Surface, int Divisions) : MeshPatch {
        public bool Trimback { get; init; }
        public Seq<Curve> InnerBothSides { get; init; }
        public Seq<Point3d> InnerPoints { get; init; }
    }

    public sealed record Delaunay(Plane Plane) : MeshPatch {
        public Seq<Point3d> Points { get; init; }
        public bool NewVertices { get; init; }
    }

    public sealed record Pipe(double Radius, int Segments) : MeshPatch {
        public MeshPipeCapStyle Cap { get; init; } = MeshPipeCapStyle.Flat;
        public bool Faceted { get; init; }
        public int Accuracy { get; init; }
        public Seq<Interval> Within { get; init; }
    }

    public sealed record Extruded(Vector3d Direction) : MeshPatch {
        public Option<MeshingParameters> Meshing { get; init; }
        public Option<BoundingBox> Reach { get; init; }
    }

    public IO<Shapes<Mesh>> Run(Conditions conditions, Seq<Curve> curves) {
        IO<Shapes<Mesh>> Together(Func<Mesh?> create, [CallerArgumentExpression(nameof(create))] string expression = "")
            => Calls.Of(create, expression).Map(made => new Shapes<Mesh>(made) { Sources = [toSeq(Range(0, curves.Count))] });

        Fin<Seq<Polyline>> Polylines()
            => Calls.Each(curves, (curve, index) => curve.TryGetPolyline(out Polyline outline) && (this is Delaunay || outline.IsClosed)
                ? Fin.Succ(outline)
                : Fault.Of(RhinoReason.Invalid, curve.ObjectType, index));

        static Fin<Seq<Curve>> Closed(Seq<Curve> holes) => Calls.Each(holes, static (hole, index) => hole.IsClosed ? Fin.Succ(hole) : Fault.Of(RhinoReason.Invalid, hole.ObjectType, index));

        return Calls.OnGeometry([.. curves], this switch {
            Plain => IO.lift(Polylines).Bind(outlines => Shapes<Mesh>.Converted(outlines, Mesh.CreateFromClosedPolyline)),
            Boundary boundary => conditions.Meshing(boundary.Meshing, meshing =>
                Shapes<Mesh>.Converted(curves, curve => Mesh.CreateFromPlanarBoundary(curve, meshing, conditions.Tolerances.Absolute))),
            Lines lines => Together(() => Mesh.CreateFromLines([.. curves], lines.MaximumSides, conditions.Tolerances.Absolute)),
            Filled fill => Calls.OnGeometry([.. fill.Holes, .. fill.InnerBothSides, .. fill.Pullback.ToSeq()],
                IO.lift(() => (Polylines(), Closed(fill.Holes)).Apply(static (outlines, _) => outlines).As())
                    .Bind(outlines => Shapes<Mesh>.Converted(outlines, outline => Mesh.CreatePatch(outline, conditions.Tolerances.Angle,
                        fill.Pullback.ValueUnsafe(), fill.Holes, fill.InnerBothSides, fill.InnerPoints, trimback: false, divisions: 0)))),
            OnPerimeter perimeter => Calls.OnGeometry([.. perimeter.InnerBothSides, perimeter.Surface],
                IO.lift(() => Closed(curves)).Bind(holes => Together(() => Mesh.CreatePatch(outerBoundary: null, conditions.Tolerances.Angle,
                    perimeter.Surface, holes, perimeter.InnerBothSides, perimeter.InnerPoints, perimeter.Trimback, perimeter.Divisions)))),
            Delaunay delaunay => IO.lift(Polylines).Bind(edges => Together(() =>
                Mesh.CreateFromTessellation(delaunay.Points, edges, delaunay.Plane, delaunay.NewVertices))),
            Pipe pipe =>
                from cap in IO.lift(Conversions.Known(pipe.Cap))
                from valid in IO.lift(Fault.Unless(pipe is { Radius: > 0d and < double.PositiveInfinity, Segments: >= 3 }, RhinoReason.OutOfRange, pipe))
                from spans in IO.lift(() => Calls.Each(curves, (curve, index) => {
                    Interval domain = curve.Domain;
                    return Fault.Unless(pipe.Within.ForAll(span => span.IsIncreasing && domain.IncludesInterval(span)), RhinoReason.OutOfRange, (pipe.Within, domain), index);
                }))
                from made in Shapes<Mesh>.Converted(curves, curve => Mesh.CreateFromCurvePipe(curve, pipe.Radius, pipe.Segments, pipe.Accuracy, cap, pipe.Faceted,
                    pipe.Within.IsEmpty ? null : pipe.Within))
                select made,
            Extruded extruded => conditions.Meshing(extruded.Meshing, meshing => Shapes<Mesh>.Converted(curves, curve => extruded.Reach.Match(
                Some: reach => Mesh.CreateFromCurveExtrusion(curve, extruded.Direction, meshing, reach),
                None: () => Mesh.CreateExtrusion(curve, extruded.Direction, meshing)))),
        });
    }
}

public closed record MeshManifold {
    public sealed record NonManifold : MeshManifold;

    public sealed record Open(bool IsOriented) : MeshManifold;

    public sealed record Closed : MeshManifold;

    public sealed record Solid(bool Outward) : MeshManifold;

    public static IO<MeshManifold> Of(Mesh mesh)
        => Operations.Detached(Seq(mesh), static held => IO.lift(MeshManifold () => {
            bool manifold = held[0].IsManifold(topologicalTest: true, out bool oriented, out bool boundary);
            using VolumeMassProperties? mass = manifold && oriented && !boundary
                ? VolumeMassProperties.Compute(held[0], volume: true, firstMoments: false, secondMoments: false, productMoments: false)
                : null;
            return (manifold, boundary, mass?.Volume) switch {
                (false, _, _) => new NonManifold(),
                (_, true, _) => new Open(oriented),
                (_, _, > 0d) => new Solid(Outward: true),
                (_, _, < 0d) => new Solid(Outward: false),
                _ => new Closed(),
            };
        }));
}
