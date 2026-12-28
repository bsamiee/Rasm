using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Surroundings;

// --- [TYPES] ---------------------------------------------------------------------------

public enum EdgeKind { Arris, InnerCorner, Boundary }

public enum EdgePlace { Elsewhere, Corner, Jamb, Sill, Head, Coping, Drip }

public sealed record SurfaceEdge(int Index, EdgeKind Kind, EdgePlace Place, double Turn);

public sealed record EdgeLines(params Seq<Curve> Values) : Shapes<Curve>(Values) {
    public Seq<Seq<SurfaceEdge>> Edges { get; init; }
}

public sealed record SurfaceEdges : IOperation<GeometryBase, EdgeLines> {
    private readonly record struct Side(int Face, Vector3d Normal, Vector3d Into);

    public Vector3d Up { get; init; } = Vector3d.ZAxis;

    public Option<double> Crease { get; init; }

    public bool Join { get; init; } = true;

    public IO<EdgeLines> Run(Conditions conditions, GeometryBase subject)
        => from up in IO.lift(() => {
            Vector3d axis = Up;
            return Fault.Unless(axis.Unitize(), RhinoReason.Invalid, Up).Map(_ => axis);
        })
           let crease = Crease.IfNone(conditions.Tolerances.Angle)
           from valid in IO.lift(Fault.Unless(crease is >= 0d and < double.Pi, RhinoReason.OutOfRange, crease))
           from lines in Operations.Detached(Seq(subject), held => held[0] switch {
               Mesh mesh => IO.lift(() => Meshed(mesh, up, crease)).Bind(rows =>
                   Drawn(conditions, rows, edge => Calls.Of<Curve>(() => new LineCurve(mesh.TopologyEdges.EdgeLine(edge))))),
               var solid => BrepConversion.Scoped(solid).Bind(brep => IO.lift(() => Solid(conditions.Tolerances, brep, up, crease)).Bind(rows =>
                   Drawn(conditions, rows, edge => Calls.Of(brep.Edges[edge].DuplicateCurve)))).Bracket(),
           })
           select lines;

    private IO<EdgeLines> Drawn(Conditions conditions, Seq<SurfaceEdge> edges, Func<int, IO<Curve>> curve)
        => Join
            ? Scopes.Transfer(toSeq(edges.GroupBy(static edge => (edge.Kind, edge.Place))).Map(group => {
                Seq<SurfaceEdge> members = toSeq(group).Strict();
                return (from pieces in Scopes.Acquired(Scopes.Transfer(members.Map(edge => curve(edge.Index))))
                        from joined in new CurveCombination.Joined().Run(conditions, pieces)
                        select new EdgeLines(joined.Values) { Edges = joined.Sources.Map(inputs => inputs.Map(input => members[input]).Strict()).Strict() }).Bracket();
            })).Map(static groups => new EdgeLines(groups.Bind(static group => group.Values).Strict()) { Edges = groups.Bind(static group => group.Edges).Strict() })
            : Scopes.Transfer(edges.Map(edge => curve(edge.Index)))
                .Map(curves => new EdgeLines(curves) { Edges = edges.Map(static edge => Seq(edge)).Strict() });

    // --- [SOLIDS]

    private static Fin<Seq<SurfaceEdge>> Solid(Tolerances tolerances, Brep brep, Vector3d up, double crease) {
        double outward = brep.SolidOrientation is BrepSolidOrientation.Inward ? -1d : 1d;
        return Calls.Each(toSeq(brep.Edges).Filter(static edge => edge.Valence is EdgeAdjacency.Naked or EdgeAdjacency.Interior), (edge, _) => {
            double middle = edge.Domain.Mid;
            Point3d at = edge.PointAt(middle);
            return Sides(edge, middle, outward).Map(sides => Told(edge.EdgeIndex, edge.TangentAt(middle), at, sides, up, crease,
                side => Opens(tolerances, brep.Faces[side.Face], edge, at, side, up)));
        }).Map(static rows => rows.Somes().Strict());
    }

    private static Fin<Seq<Side>> Sides(BrepEdge edge, double middle, double outward)
        => from inward in Fault.Unless(edge.Get3dVectorsIntoFaces(middle, out Vector3d[] vectors, out _), RhinoReason.Declined, edge.EdgeIndex).Map(_ => vectors)
           from sides in Calls.Each(toSeq(edge.TrimIndices()), (index, at) => {
               BrepTrim trim = edge.Brep.Trims[index];
               return Fault.Unless(trim.GetTrimParameter(middle, out double parameter), RhinoReason.Declined, edge.EdgeIndex, at).Map(_ => {
                   Point3d uv = trim.PointAt(parameter);
                   return new Side(trim.Face.FaceIndex, outward * trim.Face.OrientedNormalAt(uv.X, uv.Y), inward[at]);
               });
           })
           select sides;

    private static bool Opens(Tolerances tolerances, BrepFace face, BrepEdge edge, Point3d at, Side side, Vector3d up) {
        Plane level = new(at - side.Into * (10d * tolerances.Absolute), up);
        Vector3d across = Vector3d.CrossProduct(up, side.Normal);
        return face.IsPlanar(tolerances.Absolute)
            ? toSeq(face.Loops).Bind(static loop => toSeq(loop.Trims)).Choose(static trim => Optional(trim.Edge))
                .Bind(boundary => {
                    using CurveIntersections? hits = Intersection.CurvePlane(boundary, level, tolerances.Absolute);
                    return Conversions.Rows(hits).Map(hit => (hit.PointA - level.Origin) * across).Strict();
                }).Strict() is var reaches && reaches.Exists(static reach => reach > 0d) && reaches.Exists(static reach => reach < 0d)
            : edge.TrimIndices().Any(index => face.Brep.Trims[index] is var trim && trim.Face.FaceIndex == face.FaceIndex && trim.Loop.LoopType is BrepLoopType.Inner);
    }

    // --- [MESHES]

    private static Seq<SurfaceEdge> Meshed(Mesh mesh, Vector3d up, double crease)
        => toSeq(Range(0, mesh.TopologyEdges.Count)).Choose(edge => {
            Line line = mesh.TopologyEdges.EdgeLine(edge);
            Point3d at = line.PointAt(0.5d);
            Vector3d along = line.UnitTangent;
            Seq<Side> sides = toSeq(mesh.TopologyEdges.GetConnectedFaces(edge)).Map(face => {
                Vector3d reach = mesh.Faces.GetFaceCenter(face) - at;
                Vector3d into = reach - reach * along * along;
                return into.Unitize() ? new Side(face, Normal(mesh, face), into) : new Side(face, Vector3d.Unset, into);
            }).Strict();
            return sides is [{ Normal.IsValid: true }] or [{ Normal.IsValid: true }, { Normal.IsValid: true }]
                ? Told(edge, along, at, sides, up, crease, static _ => false)
                : None;
        }).Strict();

    private static Vector3d Normal(Mesh mesh, int index) {
        MeshFace face = mesh.Faces[index];
        Vector3d normal = Vector3d.CrossProduct(mesh.Vertices.Point3dAt(face.C) - mesh.Vertices.Point3dAt(face.A), mesh.Vertices.Point3dAt(face.D) - mesh.Vertices.Point3dAt(face.B));
        return normal.Unitize() ? normal : Vector3d.Unset;
    }

    // --- [KINDS]

    private static Option<SurfaceEdge> Told(int index, Vector3d along, Point3d at, Seq<Side> sides, Vector3d up, double crease, Func<Side, bool> opens) {
        double turn = sides is [var first, var second] ? Vector3d.VectorAngle(first.Normal, second.Normal) : 0d;
        EdgeKind kind = sides is [var one, var other] ? one.Into * other.Normal > 0d ? EdgeKind.InnerCorner : EdgeKind.Arris : EdgeKind.Boundary;
        return Conversions.Present(kind is EdgeKind.Boundary || turn > crease, new SurfaceEdge(index, kind, Placed(kind, along, sides, up, opens), turn));
    }

    private static EdgePlace Placed(EdgeKind kind, Vector3d along, Seq<Side> sides, Vector3d up, Func<Side, bool> opens) {
        double slope = double.Sqrt(0.5d);
        Seq<Side> upright = sides.Filter(side => double.Abs(side.Normal * up) < slope).Strict();
        return (kind, Plumb: double.Abs(along * up) > slope, upright) switch {
            (EdgeKind.InnerCorner, _, _) or (_, _, []) => EdgePlace.Elsewhere,
            (_, true, _) when upright.Count == sides.Count => upright.Exists(opens) ? EdgePlace.Jamb : EdgePlace.Corner,
            (_, false, [var only]) => (Below: only.Into * up > 0d, Opens: opens(only)) switch {
                (true, true) => EdgePlace.Head,
                (true, false) => EdgePlace.Drip,
                (false, true) => EdgePlace.Sill,
                (false, false) => EdgePlace.Coping,
            },
            _ => EdgePlace.Elsewhere,
        };
    }
}
