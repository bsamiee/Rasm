using System.Collections.Generic;
using Rasm.Rhino.Document.Units;
using Rhino.Geometry.MeshRefinements;

namespace Rasm.Rhino.Modeling.Meshes;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record Refinement {
    public sealed record CatmullClark : Refinement;

    public sealed record Loop(LoopFormula Formula) : Refinement;
}

[AdHocUnion<Brep, Mesh, Seq<Mesh>>(T3Name = "Blocks", SkipToString = true, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class QuadSource;

public sealed record Meshable(Seq<GeometryBase> Items, MeshingParameters Meshing);

[AdHocUnion<Seq<Mesh>, PointCloud, Meshable, Mesh>(T1Name = "Meshes", T2Name = "Cloud", SkipToString = true, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class ShrinkWrapSource;

[SmartEnum]
public sealed partial class HullMethod {
    public static readonly HullMethod Tolerant = new(static (points, tolerances) => (Mesh.CreateConvexHull3D(points, out int[][] facets, tolerances.Absolute, tolerances.Angle), facets));
    public static readonly HullMethod Quick = new(static (points, _) => (Mesh.CreateQuickHull3D(points, out List<int[]> facets), facets));

    [UseDelegateFromConstructor]
    internal partial (Mesh? Hull, IEnumerable<int[]>? Facets) Build(Seq<Point3d> points, Tolerances tolerances);
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record PatchOuter {
    public sealed record Outline(Polyline Boundary, Option<Surface> Pullback) : PatchOuter;

    public sealed record Perimeter(Surface Surface, bool Trimback, int Divisions) : PatchOuter;
}

public sealed record PatchBoundary {
    private PatchBoundary(PatchOuter outer, Seq<Curve> holes) => (Outer, Holes) = (outer, holes);

    public PatchOuter Outer { get; }

    public Seq<Curve> Holes { get; }

    public static Fin<PatchBoundary> Validated(PatchOuter outer, Seq<Curve> holes)
        => (Fault.Unless(outer is not PatchOuter.Outline { Boundary.IsClosed: false }, RhinoReason.Invalid, outer), Products.Each(holes, static (hole, index) => Fault.Unless(hole.IsClosed, RhinoReason.Invalid, hole.IsClosed, index)))
            .Apply((_, _) => new PatchBoundary(outer, holes)).As();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MeshConstruction {

    // --- [GENERATED]

    public static IO<Mesh> QuadRemesh(QuadSource source, QuadRemeshParameters parameters, Seq<Curve> guides, Option<IProgress<int>> progress)
        => from remeshed in source.Switch(
            (Parameters: parameters, Guides: guides, Progress: progress.ValueUnsafe()),
            brep: static (state, brep) => IO.lift<Mesh?>(env => Mesh.QuadRemeshBrep(brep, state.Parameters, state.Guides, state.Progress, env.Token)),
            mesh: static (state, mesh) => QuadRemeshMesh(mesh, [], state.Parameters, state.Guides, state.Progress),
            blocks: static (state, parts) =>
                from joined in use(static () => new Mesh())
                from appended in IO.lift(() => joined.Append(parts))
                from merged in QuadRemeshMesh(joined, parts.Scan(0, static (faces, part) => faces + part.Faces.Count), state.Parameters, state.Guides, state.Progress)
                select merged)
        from mesh in Products.Of(() => remeshed)
        select mesh;

    private static IO<Mesh?> QuadRemeshMesh(Mesh mesh, Seq<int> blocks, QuadRemeshParameters parameters, Seq<Curve> guides, IProgress<int>? progress)
        => IO.lift<Mesh?>(env => {
            using Mesh? withNormals = mesh.Normals.Count == mesh.Vertices.Count ? null : mesh.DuplicateMesh();
            return from indexed in Fault.Unless(withNormals is null || (withNormals.Normals.ComputeNormals() && withNormals.Normals.Count == withNormals.Vertices.Count),
                       RhinoReason.Invalid, mesh.ObjectType)
                   select (withNormals ?? mesh).QuadRemesh(blocks, parameters, guides, progress, env.Token);
        });

    public static IO<Mesh> ShrinkWrap(ShrinkWrapSource source, ShrinkWrapParameters parameters)
        => from wrapped in IO.lift(env => source.Switch(
            (Parameters: parameters, env.Token),
            meshes: static (state, meshes) => Mesh.ShrinkWrap(meshes, state.Parameters, state.Token),
            cloud: static (state, cloud) => Mesh.ShrinkWrap(cloud, state.Parameters, state.Token),
            meshable: static (state, of) => Mesh.ShrinkWrap(of.Items, state.Parameters, of.Meshing, state.Token),
            mesh: static (state, mesh) => mesh.ShrinkWrap(state.Parameters, state.Token)))
        from mesh in Products.Of(() => wrapped)
        select mesh;

    public static IO<(Mesh Hull, Seq<Seq<int>> Facets)> Hull(Tolerances tolerances, Seq<Point3d> points, HullMethod method)
        => from answered in Products.Of(() => method.Build(points, tolerances))
        select (Hull: answered.Value, Facets: Conversions.Rows(answered.Out).Map(static facet => toSeq(facet)).Strict());

    public static IO<Mesh> CreatePatch(Tolerances tolerances, PatchBoundary boundary, Seq<Curve> innerBothSides, Seq<Point3d> innerPoints)
        => Products.Of(() => boundary.Outer.Switch(
            (boundary.Holes, tolerances.Angle, Inner: innerBothSides, Points: innerPoints),
            outline: static (at, of) => Mesh.CreatePatch(of.Boundary, at.Angle, of.Pullback.ValueUnsafe(), at.Holes, at.Inner, at.Points, trimback: false, divisions: 0),
            perimeter: static (at, of) => Mesh.CreatePatch(outerBoundary: null, at.Angle, of.Surface, at.Holes, at.Inner, at.Points, of.Trimback, of.Divisions)));

    // --- [REBUILT]

    public static IO<Seq<Option<Mesh>>> CreateFromIterativeCleanup(Tolerances tolerances, Seq<Mesh> meshes)
        => from cleaned in IO.lift(() => toSeq(Mesh.CreateFromIterativeCleanup(meshes, tolerances.Absolute) ?? new Mesh?[meshes.Count]))
        from slots in Products.Each(cleaned.Map(static mesh => Products.Maybe(() => mesh)))
        select slots;

    public static IO<Mesh> CreateFromFilteredFaceList(Mesh mesh, Seq<int> faces)
        => from held in IO.lift(() => mesh.Within(ComponentIndexType.MeshFace, faces))
        from filtered in Products.Of(() => Mesh.CreateFromFilteredFaceList(mesh, toSeq(Range(0, mesh.Faces.Count)).Map(toHashSet(held).Contains)))
        select filtered;

    public static IO<Mesh> Refine(Mesh mesh, Refinement refinement, int level, CreaseEdges nakedEdgeMode)
        => from refined in IO.lift(env => refinement.Switch(
            (Mesh: mesh, Settings: new RefinementSettings { Level = level, NakedEdgeMode = nakedEdgeMode, ContinueRequest = env.Token }),
            catmullClark: static (at, _) => Mesh.CreateRefinedCatmullClarkMesh(at.Mesh, at.Settings),
            loop: static (at, of) => at.Settings is { Level: > 0, NakedEdgeMode: CreaseEdges.NakedFixed }
                ? RefineFixedLoop(at.Mesh, of.Formula, at.Settings)
                : Mesh.CreateRefinedLoopMesh(at.Mesh, of.Formula, at.Settings)))
        from product in Products.Of(() => refined)
        select product;

    private static Mesh RefineFixedLoop(Mesh mesh, LoopFormula formula, RefinementSettings settings) {
        RefinementSettings single = new() { Level = 1, NakedEdgeMode = CreaseEdges.NakedSmooth, ContinueRequest = settings.ContinueRequest };
        return Enumerable.Range(0, settings.Level).Aggregate(mesh, (previous, _) => {
            using Mesh? intermediate = ReferenceEquals(previous, mesh) ? null : previous;
            Mesh refined = Mesh.CreateRefinedLoopMesh(previous, formula, single);
            try {
                bool[] naked = previous.GetNakedEdgePointStatus();
                bool hasTextures = refined.TextureCoordinates.Count > 0;
                foreach ((int target, int source) in Enumerable.Range(0, previous.Vertices.Count)
                    .DistinctBy(index => previous.Vertices[index]).Index().Where(pair => naked[pair.Item])) {
                    refined.Vertices[target] = previous.Vertices[source];
                    if (hasTextures)
                        refined.TextureCoordinates[target] = previous.TextureCoordinates[source];
                }

                refined.RebuildNormals();
                return refined;
            } catch {
                refined.Dispose();
                throw;
            }
        });
    }

    // --- [DERIVED]

    public static IO<(Mesh Mesh, Seq<int> WallFaces)> Offset(Mesh source, double distance, bool solidify, Option<Vector3d> direction)
        => from answered in Products.Of(() => (source.Offset(distance, solidify, Conversions.Unset(direction), out List<int> walls), walls))
        select (Mesh: answered.Value, WallFaces: toSeq(answered.Out));

    public static IO<(Mesh Mesh, Seq<ComponentIndex> Components, Seq<int> WallFaces)> Extrude(Mesh source, Seq<ComponentIndex> components, Action<MeshExtruder> configure)
        => from held in IO.lift(() => source.Within(components))
        from extruder in use(() => new MeshExtruder(source, held))
        from configured in IO.lift(() => configure(extruder))
        from answered in Products.Accepted(() => (extruder.ExtrudedMesh(out Mesh mesh, out List<ComponentIndex> map), (Mesh: mesh, Map: map)), nameof(MeshExtruder.ExtrudedMesh))
        from extruded in Products.Of(() => answered.Mesh, nameof(MeshExtruder.ExtrudedMesh))
        select (Mesh: extruded, Components: toSeq(answered.Map), WallFaces: toSeq(extruder.GetWallFaces()));
}
