using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rhino;
using Rhino.Geometry.MeshRefinements;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union Refinement(Refinement.CatmullClark, LoopFormula) {
    public sealed record CatmullClark;

    internal IO<(Mesh Mesh, Seq<int> Vertices)> Refined(Mesh mesh, int levels, CreaseEdges nakedEdges, bool track) {
        Refinement scheme = this;
        return from valid in IO.lift(Fault.Unless(levels >= 0, RhinoReason.OutOfRange, levels))
               from mode in IO.lift(Conversions.Known(nakedEdges))
               from made in scheme switch {
                   CatmullClark => scheme.Applied(mesh, levels, mode, track, Mesh.CreateRefinedCatmullClarkMesh),
                   LoopFormula loop => IO.lift(Conversions.Known(loop))
                       .Bind(formula => scheme.Applied(mesh, levels, mode, track, (prior, pass) => Mesh.CreateRefinedLoopMesh(prior, formula, pass))),
                   null => IO.fail<(Mesh Mesh, Seq<int> Vertices)>(Fault.Of(RhinoReason.Missing, nameof(Refinement))),
               }
               select made;
    }

    private IO<(Mesh Mesh, Seq<int> Vertices)> Applied(Mesh mesh, int levels, CreaseEdges mode, bool track, Func<Mesh, RefinementSettings, Mesh> refine) {
        bool loop = this is LoopFormula;
        bool precise = mesh.Vertices.UseDoublePrecisionVertices;
        bool restore = loop || (precise && mode is CreaseEdges.NakedFixed);
        (Mesh Mesh, Seq<int> Vertices) seed = (mesh, track ? toSeq(Enumerable.Range(0, mesh.Vertices.Count)) : []);
        return levels switch {
            0 => Calls.Copied(mesh).Map(copy => (copy, seed.Vertices)),
            1 => Pass(seed, 1),
            _ => Shapes.Successive(seed, toSeq(Enumerable.Range(1, levels)), Pass, static prior => [prior.Mesh]),
        };

        IO<(Mesh Mesh, Seq<int> Vertices)> Pass((Mesh Mesh, Seq<int> Vertices) prior, int level)
            => (from token in cancelToken
                from ready in token.Active
                from folded in IO.lift(() => loop ? Welded(prior.Mesh) : (Map: Seq<int>(), Sources: Seq<int>()))
                from reply in Scopes.Captured(RefinementInput(prior.Mesh, folded)
                    .Map(input => refine(input, new RefinementSettings {
                        Level = 1, NakedEdgeMode = loop ? CreaseEdges.NakedSmooth : mode, ContinueRequest = token,
                    })).Bracket(), static made => [made])
                from active in token.Active
                from made in IO.lift(Conversions.Required(reply, level, mode))
                let vertices = loop ? folded.Map : track || restore ? toSeq(Enumerable.Range(made.Vertices.Count - prior.Mesh.Vertices.Count, prior.Mesh.Vertices.Count)) : []
                from repaired in when(restore, Restored(prior.Mesh, made, vertices, level, precise, mode)).As()
                from result in IO.lift(() => Calls.Validated<Mesh>(made, mode, level))
                select (result, prior.Vertices.Map(index => vertices[index]).Strict())).BracketFail();
    }

    private static Fin<(Seq<int> Map, Seq<int> Sources)> Welded(Mesh mesh) {
        Point3f[] points = mesh.Vertices.ToPoint3fArray();
        (int Index, IGrouping<Point3f, int> Item)[] groups = [.. points.Index().GroupBy(static row => row.Item, static row => row.Index).Index()];
        bool precise = mesh.Vertices.UseDoublePrecisionVertices;
        return from known in Calls.Each(toSeq(groups), (vertices, _) => Fault.Unless(!precise
                   || vertices.Item.Select(mesh.Vertices.Point3dAt).Distinct().Take(2).Count() is 1,
                   RhinoReason.Mismatched, toSeq(vertices.Item), vertices.Item.First()))
               let ids = groups.ToFrozenDictionary(static vertices => vertices.Item.Key, static vertices => vertices.Index)
               select (toSeq(points.Select(point => ids[point])).Strict(), toSeq(groups.Select(static vertices => vertices.Item.First())).Strict());
    }

    private static IO<Mesh> RefinementInput(Mesh source, (Seq<int> Map, Seq<int> Sources) welded)
        => welded.Map.Count == welded.Sources.Count ? IO.pure(source) :
            from compact in use(static () => new Mesh())
            from prepared in IO.lift(() => {
                Seq<int> indices = welded.Map;
                compact.Vertices.UseDoublePrecisionVertices = source.Vertices.UseDoublePrecisionVertices;
                compact.Vertices.AddVertices(welded.Sources.Map(source.Vertices.Point3dAt));
                compact.Faces.AddFaces(source.Faces.Select(face => face.IsTriangle
                    ? new MeshFace(indices[face.A], indices[face.B], indices[face.C])
                    : new MeshFace(indices[face.A], indices[face.B], indices[face.C], indices[face.D])));
                Seq<int> textured = source.TextureCoordinates.Count == source.Vertices.Count ? welded.Sources : [];
                textured.Iter(index => compact.TextureCoordinates.Add(source.TextureCoordinates[index]));
            })
            select compact;

    private static IO<Unit> Restored(Mesh prior, Mesh made, Seq<int> vertices, int level, bool precise, CreaseEdges mode)
        => from token in cancelToken
           let corners = vertices.Index().GroupBy(static pair => pair.Item).ToFrozenDictionary(static corner => corner.Key, static corner => corner.Select(static pair => pair.Index).ToArray())
           let textured = prior.TextureCoordinates.Count == prior.Vertices.Count && made.TextureCoordinates.Count == made.Vertices.Count
           let adjacent = Incidence(prior)
           from widened in IO.lift(() => made.Vertices.UseDoublePrecisionVertices |= precise)
           from restored in IO.lift(() => toSeq(corners).FoldM(unit, (_, corner) => token.IsCancellationRequested ? Errors.Cancelled :
               Corner(prior, made, corner.Key, corner.Value, adjacent, mode, textured, level)).As())
           from midpoints in when(precise || mode is CreaseEdges.Auto,
               IO.lift(() => CreaseMidpoints(prior, made, corners, adjacent, precise, mode, level, token))).As()
           from rebuilt in IO.lift(made.RebuildNormals)
           select unit;

    private static Fin<Unit> Corner(Mesh prior, Mesh made, int target, int[] sources, int[][] adjacent, CreaseEdges mode, bool textured, int level) {
        int source = sources[0];
        int vertex = prior.TopologyVertices.TopologyVertexIndex(source);
        int[] edges = prior.TopologyVertices.ConnectedEdges(vertex) ?? [];
        int[] boundary = [.. edges.Where(edge => adjacent[edge].Length is not 2)];
        bool split = mode is CreaseEdges.Auto && sources.Length > 1;
        bool fixedPoint = mode switch {
            CreaseEdges.NakedFixed => boundary.Length > 0,
            CreaseEdges.CornerFixedOtherCreased => boundary.Length > 0 && edges.Length > 2,
            CreaseEdges.Auto => edges.Length is 0 || sources.Length > 2 || (boundary.Length > 0 && (split || boundary.Length is not 2))
                || boundary.Any(edge => adjacent[edge].Length > 2) || Fans(adjacent, edges) > 1,
            CreaseEdges.NakedSmooth => false,
        };
        int[] crease = split && boundary.Length is 0 ? [.. edges.Where(prior.TopologyEdges.IsEdgeUnwelded)] : boundary;
        return !fixedPoint && crease.Length is 0 ? unit :
            from moved in Fault.Unless(made.Vertices.SetVertex(target, Position(prior.Vertices.Point3dAt)), RhinoReason.Declined, level, target)
            from mapped in Fault.Unless(!textured || Texture(), RhinoReason.Declined, level, target)
            select unit;

        Point3d Position(Func<int, Point3d> read) {
            Point3d origin = read(source);
            return fixedPoint ? origin : origin + toSeq(crease).Fold(Vector3d.Zero, (sum, edge) => {
                IndexPair ends = prior.TopologyEdges.GetTopologyVertices(edge);
                return sum + (read(prior.TopologyVertices.MeshVertexIndices(ends.I == vertex ? ends.J : ends.I)[0]) - origin);
            }) / (4d * crease.Length);
        }

        bool Texture() {
            Point3d uv = Position(index => new Point3d(prior.TextureCoordinates[index].X, prior.TextureCoordinates[index].Y, 0d));
            return made.TextureCoordinates.SetTextureCoordinate(target, uv.X, uv.Y);
        }
    }

    private static Fin<Unit> CreaseMidpoints(Mesh prior, Mesh made, FrozenDictionary<int, int[]> corners, int[][] adjacent,
        bool precise, CreaseEdges mode, int level, CancellationToken token) {
        IEnumerable<(int Mid, int Source)> childEdges =
            from face in made.Faces
            let count = face.IsTriangle ? 3 : 4
            from at in Enumerable.Range(0, count)
            let corner = corners.GetValueOrDefault(face[at])
            where corner is not null
            from step in new[] { 1, count - 1 }
            select (face[(at + step) % count], corner[0]);
        ILookup<int, int> ends = childEdges.ToLookup(static row => row.Mid, static row => row.Source);
        IEnumerable<(int Target, int[] Sources)> boundary = ends.Select(edge => (Target: edge.Key, Sources: edge.Distinct().ToArray()))
            .Where(row => row.Sources is [var a, var b] && prior.TopologyEdges.GetEdgeIndex(
                prior.TopologyVertices.TopologyVertexIndex(a), prior.TopologyVertices.TopologyVertexIndex(b)) is >= 0 and var edge
                && ((precise && adjacent[edge].Length is not 2) || (mode is CreaseEdges.Auto && prior.TopologyEdges.IsEdgeUnwelded(edge))));
        return Calls.Each(toSeq(boundary), (row, _) => token.IsCancellationRequested ? Errors.Cancelled : Midpoint(row.Target, row.Sources)).Map(static _ => unit);

        Fin<Unit> Midpoint(int target, int[] sources) {
            Point3d a = prior.Vertices.Point3dAt(sources[0]);
            Point3d b = prior.Vertices.Point3dAt(sources[1]);
            return Fault.Unless(made.Vertices.SetVertex(target, a + (b - a) * 0.5d), RhinoReason.Declined, level, target);
        }
    }

    private static int[][] Incidence(Mesh mesh)
        => [.. Enumerable.Range(0, mesh.TopologyEdges.Count).Select(edge => mesh.TopologyEdges.GetConnectedFaces(edge))];

    private static int Fans(int[][] adjacent, int[] edges)
        => TopologyGraph.Partition(edges.SelectMany(edge => adjacent[edge]).Distinct(),
            edges.SelectMany(edge => adjacent[edge].Skip(1).Select(face => (adjacent[edge][0], face)))).SetCount;
}
