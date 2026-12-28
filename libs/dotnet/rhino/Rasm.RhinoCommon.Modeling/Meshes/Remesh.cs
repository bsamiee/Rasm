using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Solids;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Geometry.MeshRefinements;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Remesh : IOperation<Seq<GeometryBase>, Shapes<Mesh>> {
    public sealed record Quads(QuadRemeshParameters Settings) : Remesh { public Seq<Curve> Guides { get; init; } }

    public sealed record ShrinkWrap(ShrinkWrapParameters Settings) : Remesh { public Option<MeshingParameters> Meshing { get; init; } }

    private sealed record Percent(IProgress<double> Target) : IProgress<int> {
        public void Report(int value) => Target.Report(value / 100d);

        public static IProgress<int>? Of(Conditions conditions) => conditions.Progress.Map(static IProgress<int> (target) => new Percent(target)).ValueUnsafe();
    }

    public IO<Shapes<Mesh>> Run(Conditions conditions, Seq<GeometryBase> sources)
        => Operations.Detached(this is Quads guided ? [.. sources, .. guided.Guides] : sources, held =>
            Remeshed(conditions, held.Take(sources.Count).Strict(), toSeq(held.Skip(sources.Count).OfType<Curve>()).Strict()));

    private IO<Shapes<Mesh>> Remeshed(Conditions conditions, Seq<GeometryBase> sources, Seq<Curve> guides) {
        IO<Mesh> Quadded(Mesh mesh, QuadRemeshParameters settings, Seq<int> blocks)
            => (from ready in IO.lift(() => mesh.Normals.Count == mesh.Vertices.Count)
                from input in ready || !blocks.IsEmpty ? IO.pure(mesh) : Scopes.Acquired(Calls.Copied(mesh))
                from valid in IO.lift(() => Fault.Unless(ready || (input.Normals.ComputeNormals() && input.Normals.Count == input.Vertices.Count), RhinoReason.Invalid, mesh.ObjectType))
                from made in Shapes<Mesh>.Computed(token => input.QuadRemesh(blocks, settings, guides, Percent.Of(conditions), token))
                select made).Bracket();

        return ((this, sources) switch {
            (Quads quads, [Brep brep]) => Shapes<Mesh>.Computed(token => Mesh.QuadRemeshBrep(brep, quads.Settings, guides, Percent.Of(conditions), token)),
            (Quads quads, [Mesh mesh]) => Quadded(mesh, quads.Settings, []),
            (Quads quads, [_, _, ..]) when sources.ForAll(static source => source is Mesh) =>
                (from joined in use(static () => new Mesh())
                 let meshes = toSeq(sources.OfType<Mesh>()).Strict()
                 from appended in IO.lift(() => joined.Append(meshes))
                 from remeshed in Quadded(joined, quads.Settings, meshes.Scan(0, static (faces, part) => faces + part.Faces.Count))
                 select remeshed).Bracket(),
            (Quads, _) => IO.fail<Mesh>(Fault.Of(RhinoReason.Mismatched, sources.Map(static source => source.ObjectType))),
            (ShrinkWrap wrap, [PointCloud cloud]) => Shapes<Mesh>.Computed(token => Mesh.ShrinkWrap(cloud, wrap.Settings, token)),
            (ShrinkWrap wrap, [Mesh mesh]) => Shapes<Mesh>.Computed(token => mesh.ShrinkWrap(wrap.Settings, token)),
            (ShrinkWrap wrap, _) when sources.ForAll(static source => source is Mesh) => Shapes<Mesh>.Computed(token => Mesh.ShrinkWrap(sources.OfType<Mesh>(), wrap.Settings, token)),
            (ShrinkWrap wrap, _) => conditions.Meshing(wrap.Meshing, meshing => Shapes<Mesh>.Computed(token => Mesh.ShrinkWrap(sources, wrap.Settings, meshing, token))),
        }).Map(mesh => new Shapes<Mesh>(mesh) { Sources = [toSeq(Range(0, sources.Count))] });
    }
}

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

public closed record Tessellation : IOperation<GeometryBase, Shapes<Mesh>> {
    public sealed record Meshed : Tessellation {
        public Option<MeshingParameters> Meshing { get; init; }
        public bool Join { get; init; }

        internal IO<Seq<Mesh>> Joined(Conditions conditions, Seq<Mesh> faces)
            => faces.Count < 2 || !Join ? IO.pure(faces) :
                (from parts in Scopes.Acquired(IO.pure(faces))
                 from whole in Scopes.Transfer(static () => new Mesh(), joined =>
                     from appended in IO.lift(() => joined.Append(parts))
                     from aligned in Calls.Accepted(() => joined.Vertices.Align(conditions.Tolerances.Absolute, onlyNaked: true, average: false) >= 0)
                     select joined)
                 select Seq(whole)).Bracket();
    }

    public sealed record Density(int Level) : Tessellation;

    public sealed record ControlNet : Tessellation { public bool TextureCoordinates { get; init; } }

    public sealed record Curvature(CurvatureAnalysisSettingsState Settings) : Tessellation { public Option<MeshingParameters> Meshing { get; init; } }

    public IO<Shapes<Mesh>> Run(Conditions conditions, GeometryBase source)
        => Calls.OnGeometry([source], ((this, source) switch {
            (Meshed meshed, _) => conditions.Meshing(meshed.Meshing, meshing => source switch {
                Brep or BrepFace => BrepConversion.Scoped(source).Bind(brep => Calls.Many(() => Mesh.CreateFromBrep(brep, meshing))).Bracket(),
                Extrusion extrusion => Calls.Of(() => Mesh.CreateFromExtrusion(extrusion, meshing)).Map(static mesh => Seq(mesh)),
                Surface surface => Calls.Of(() => Mesh.CreateFromSurface(surface, meshing)).Map(static mesh => Seq(mesh)),
                SubD subd => use(meshing.SubDDisplayParameters)
                    .Bind(display => Calls.Of(() => Mesh.CreateFromSubD(subd, (int)display.DisplayDensity(subd))))
                    .Bracket()
                    .Map(static mesh => Seq(mesh)),
                _ => IO.fail<Seq<Mesh>>(Fault.Of(RhinoReason.Mismatched, source.ObjectType)),
            }).Bind(faces => meshed.Joined(conditions, faces)),
            (Curvature curvature, _) =>
                (from brep in BrepConversion.Scoped(source)
                 from meshing in curvature.Meshing.Match(Some: static parameters => IO.pure(parameters), None: static () => use(static () => MeshingParameters.DefaultAnalysisMesh))
                 from meshes in Calls.Many(() => Brep.CreateCurvatureAnalysisMesh(brep, curvature.Settings, meshing))
                 select meshes).Bracket(),
            (Density density, SubD subd) => IO.lift(Fault.Unless(density.Level >= 0, RhinoReason.OutOfRange, density.Level))
                .Bind(_ => Calls.Of(() => Mesh.CreateFromSubD(subd, density.Level))).Map(static mesh => Seq(mesh)),
            (ControlNet { TextureCoordinates: true }, SubD subd) => Calls.Of(() => Mesh.CreateFromSubDControlNetWithTextureCoordinates(subd)).Map(static mesh => Seq(mesh)),
            (ControlNet, SubD subd) => Calls.Of(() => Mesh.CreateFromSubDControlNet(subd)).Map(static mesh => Seq(mesh)),
            (ControlNet, Surface surface) => Calls.Of(() => Mesh.CreateFromSurfaceControlNet(surface)).Map(static mesh => Seq(mesh)),
            (Density or ControlNet, _) => IO.fail<Seq<Mesh>>(Fault.Of(RhinoReason.Mismatched, source.ObjectType)),
        }).Map(static meshes => new Shapes<Mesh>(meshes)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MeshingFidelity {
    extension(Conditions conditions) {
        internal IO<T> Meshing<T>(Option<MeshingParameters> given, Func<MeshingParameters, IO<T>> work)
            => given.Match(
                Some: work,
                None: () => use(() => conditions.Fidelity == Fidelity.Draft ? MeshingParameters.FastRenderMesh : MeshingParameters.Default).Bind(work).Bracket());
    }
}
