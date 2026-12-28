using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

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
        => Calls.OnGeometry(this is Quads withGuides ? [.. sources, .. withGuides.Guides] : sources,
            ((this, sources) switch {
                (Quads quads, [Brep brep]) => Shapes<Mesh>.Computed(token => Mesh.QuadRemeshBrep(brep, quads.Settings, quads.Guides, Percent.Of(conditions), token)),
                (Quads quads, [Mesh mesh]) => Quadded(mesh, [], quads, conditions),
                (Quads quads, [_, _, ..]) when sources.ForAll(static source => source is Mesh) =>
                    (from joined in use(static () => new Mesh())
                     let meshes = toSeq(sources.OfType<Mesh>()).Strict()
                     from appended in IO.lift(() => joined.Append(meshes))
                     from remeshed in Quadded(joined, meshes.Scan(0, static (faces, part) => faces + part.Faces.Count), quads, conditions)
                     select remeshed).Bracket(),
                (Quads, _) => IO.fail<Mesh>(Fault.Of(RhinoReason.Mismatched, sources.Map(static source => source.ObjectType))),
                (ShrinkWrap wrap, [PointCloud cloud]) => Shapes<Mesh>.Computed(token => Mesh.ShrinkWrap(cloud, wrap.Settings, token)),
                (ShrinkWrap wrap, [Mesh mesh]) => Shapes<Mesh>.Computed(token => mesh.ShrinkWrap(wrap.Settings, token)),
                (ShrinkWrap wrap, _) when sources.ForAll(static source => source is Mesh) => Shapes<Mesh>.Computed(token => Mesh.ShrinkWrap(sources.OfType<Mesh>(), wrap.Settings, token)),
                (ShrinkWrap wrap, _) => conditions.Meshing(wrap.Meshing, meshing => Shapes<Mesh>.Computed(token => Mesh.ShrinkWrap(sources, wrap.Settings, meshing, token))),
            }).Map(mesh => new Shapes<Mesh>(mesh) { Sources = [toSeq(Range(0, sources.Count))] }));

    private static IO<Mesh> Quadded(Mesh mesh, Seq<int> blocks, Quads quads, Conditions conditions)
        => (from ready in IO.lift(() => mesh.Normals.Count == mesh.Vertices.Count)
            from input in ready || !blocks.IsEmpty ? IO.pure(mesh) : Scopes.Acquired(Calls.Copied(mesh))
            from valid in IO.lift(() => Fault.Unless(ready || (input.Normals.ComputeNormals() && input.Normals.Count == input.Vertices.Count), RhinoReason.Invalid, mesh.ObjectType))
            from made in Shapes<Mesh>.Computed(token => input.QuadRemesh(blocks, quads.Settings, quads.Guides, Percent.Of(conditions), token))
            select made).Bracket();
}
