using QuikGraph;
using QuikGraph.Algorithms;
using QuikGraph.Collections;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rhino;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record UnfoldedMesh(Mesh Source, Mesh Flat, Seq<Plane> Frames, Seq<int> Seams, double Unit) : Shapes {
    public override Seq<GeometryBase> Geometry => [Flat];

    public Point2d At(int face, Point3d point) => Frames[face].ClosestParameter(point, out double along, out double up) ? new Point2d(along / Unit, up / Unit) : Point2d.Unset;

    public Option<Point3d> PointAt(Point2d sheet, double within = 0d) => On(Source, sheet, within);

    private Option<Point3d> On(Mesh source, Point2d sheet, double within)
        => Optional(Flat.ClosestMeshPoint(new Point3d(sheet.X, sheet.Y, 0d), double.Max(within / Unit, RhinoMath.ZeroTolerance)))
            .Map(found => source.PointAt(found.FaceIndex, found.T[0], found.T[1], found.T[2], found.T[3]));

    public IO<Shapes<Curve>> Curves(Conditions conditions, Seq<Curve> sheet)
        => Operations.Detached(Seq(Source), held =>
            (from tolerances in IO.lift(Tolerances.Validated(conditions.Tolerances.Absolute / Unit, conditions.Tolerances.Relative, conditions.Tolerances.Angle))
             from cut in Scopes.Acquired(new Projection(Seq(Flat)) { Along = Vector3d.ZAxis }.Run(tolerances, sheet))
             from lines in IO.lift(() => Calls.Each(cut.Values, (curve, index) =>
                 Fault.Unless(curve.TryGetPolyline(out Polyline line), RhinoReason.Mismatched, curve.ObjectType, index).Bind(_ => Calls.Each(toSeq(line), (point, _) =>
                     On(held[0], new Point2d(point.X, point.Y), conditions.Tolerances.Absolute).ToFin(Fault.Of(RhinoReason.Missing, point, index))))))
             from curves in Calls.Many<Curve>(() => lines.Map(static points => new PolylineCurve(points)), minimum: 0)
             select new Shapes<Curve>(curves) { Sources = cut.Sources }).Bracket());
}

public sealed record Unfolding : IOperation<Mesh, UnfoldedMesh> {
    public Vector3d Up { get; init; } = Vector3d.ZAxis;

    public Option<Point3d> Origin { get; init; }

    public Option<double> Crease { get; init; }

    public double Unit { get; init; } = 1d;

    public IO<UnfoldedMesh> Run(Conditions conditions, Mesh mesh)
        => Operations.Detached(Seq(mesh), held =>
            from up in IO.lift(() => {
                Vector3d axis = Up;
                return Fault.Unless(axis.Unitize(), RhinoReason.Invalid, Up).Map(_ => axis);
            })
            from sized in IO.lift(Fault.Unless(Unit is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, Unit))
            from present in IO.lift(() => Fault.Unless(held[0].Faces.Count > 0, RhinoReason.Missing, nameof(Mesh.Faces)))
            from token in cancelToken
            from unfolded in IO.lift(() => Unfolded(conditions.Tolerances, held[0], up, token))
            from framed in IO.lift(Calls.Each(unfolded.Frames, static (frame, index) => Fault.Unless(frame.IsValid, RhinoReason.Invalid, frame, index)))
            from flat in Calls.Of(() => Flattened(held[0], unfolded.Frames))
            select new UnfoldedMesh(mesh, flat, unfolded.Frames, unfolded.Seams, Unit));

    // --- [FOLDS]

    private (Seq<Plane> Frames, Seq<int> Seams) Unfolded(Tolerances tolerances, Mesh mesh, Vector3d up, CancellationToken token) {
        double crease = Crease.IfNone(tolerances.Angle);
        double slope = double.Sqrt(0.5d);
        Point3d origin = Origin.IfNone(mesh.GetBoundingBox(accurate: true).Min);
        Point3d[] points = mesh.Vertices.ToPoint3dArray();
        Vector3d[] areas = [.. mesh.Faces.Select(face => Vector3d.CrossProduct(points[face.C] - points[face.A], points[face.D] - points[face.B]))];
        Vector3d[] normals = [.. areas.Select(static area => area.Unitize() ? area : Vector3d.Zero)];
        Line[] edges = [.. Enumerable.Range(0, mesh.TopologyEdges.Count).Select(mesh.TopologyEdges.EdgeLine)];
        double longest = edges.Max(static edge => edge.Length);

        double Cost(int edge, int first, int second)
            => (Turn: Vector3d.VectorAngle(normals[first], normals[second]), Plumb: double.Abs(edges[edge].UnitTangent * up) > slope) switch {
                ( > 0d and var turn, true) when turn > crease => 1d,
                ( > 0d and var turn, false) when turn > crease => 2d,
                _ => 0d,
            } + (1d - edges[edge].Length / longest) / 2d;

        STaggedUndirectedEdge<int, (int Edge, double Cost)>[] folds = [.. Enumerable.Range(0, edges.Length)
            .Select(edge => (Edge: edge, Faces: mesh.TopologyEdges.GetConnectedFaces(edge)))
            .Where(static row => row.Faces is [var first, var second] && first != second)
            .Select(row => new STaggedUndirectedEdge<int, (int Edge, double Cost)>(
                int.Min(row.Faces[0], row.Faces[1]), int.Max(row.Faces[0], row.Faces[1]), (row.Edge, Cost(row.Edge, row.Faces[0], row.Faces[1]))))];
        STaggedUndirectedEdge<int, (int Edge, double Cost)>[] forest = [.. folds
            .ToUndirectedGraph<int, STaggedUndirectedEdge<int, (int Edge, double Cost)>>()
            .MinimumSpanningTreeKruskal(static fold => fold.Tag.Cost)];
        ForestDisjointSet<int> pieces = TopologyGraph.Partition(Enumerable.Range(0, normals.Length), forest.Select(static fold => (fold.Source, fold.Target)));
        ILookup<int, (int To, int Edge)> tree = forest
            .SelectMany(static fold => Seq((From: fold.Source, To: fold.Target, fold.Tag.Edge), (From: fold.Target, To: fold.Source, fold.Tag.Edge)))
            .ToLookup(static step => step.From, static step => (step.To, step.Edge));

        Plane Rooted(int face) {
            Plane plane = new(points[mesh.Faces[face].A], normals[face]);
            Vector3d right = Vector3d.CrossProduct(up, normals[face]);
            Plane upright = right.Length > RhinoMath.SqrtEpsilon ? new Plane(plane.Origin, right, Vector3d.CrossProduct(normals[face], right)) : plane;
            return upright with { Origin = upright.ClosestPoint(origin) };
        }

        Plane Turned(Plane frame, int edge, int face) {
            Vector3d along = edges[edge].UnitTangent;
            Vector3d normal = normals[face];
            return normal.IsZero ? frame
                : frame.Rotate(double.Atan2(Vector3d.CrossProduct(frame.ZAxis, normal) * along, frame.ZAxis * normal), along, edges[edge].From) ? frame
                : Plane.Unset;
        }

        Plane[] frames = Enumerable.Range(0, normals.Length).GroupBy(pieces.FindSet)
            .Select(piece => piece.MaxBy(face => (Upright: double.Abs(normals[face] * up) < slope, Area: areas[face].Length)))
            .SelectMany(root => SuperEnumerable.TraverseDepthFirst((Face: root, Parent: -1, Frame: Rooted(root)), node => {
                token.ThrowIfCancellationRequested();
                return tree[node.Face].Where(next => next.To != node.Parent).Select(next => (Face: next.To, Parent: node.Face, Frame: Turned(node.Frame, next.Edge, next.To)));
            }))
            .ToArrayByIndex(normals.Length, static node => node.Face, static node => node.Frame);

        bool Parts(int edge, int first, int second)
            => Seq(edges[edge].From, edges[edge].To).Exists(point => On(frames[first], point).DistanceTo(On(frames[second], point)) > tolerances.Absolute);

        return (toSeq(frames).Strict(), toSeq(folds.Where(fold => Parts(fold.Tag.Edge, fold.Source, fold.Target)).Select(static fold => fold.Tag.Edge)).Strict());
    }

    private static Point2d On(Plane frame, Point3d point) => frame.ClosestParameter(point, out double along, out double up) ? new Point2d(along, up) : Point2d.Unset;

    private Mesh Flattened(Mesh mesh, Seq<Plane> frames) {
        Mesh flat = new();
        flat.Vertices.UseDoublePrecisionVertices = true;
        mesh.Faces.ForEach((face, index) => {
            int[] corners = [.. Enumerable.Range(0, face.IsTriangle ? 3 : 4)
                .Select(at => On(frames[index], mesh.Vertices.Point3dAt(face[at])))
                .Select(at => flat.Vertices.Add(at.X / Unit, at.Y / Unit, 0d))];
            _ = flat.Faces.AddFace(corners[0], corners[1], corners[2], corners[^1]);
        });
        return flat;
    }
}
