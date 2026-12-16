using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [MODELS] --------------------------------------------------------------------------

public closed record MeshCombination : IOperation<Seq<Mesh>, Shapes<Mesh>> {
    public sealed record Joined : MeshCombination { public Option<Seq<Color>> MissingColors { get; init; } }

    public sealed record MatchedEdges(double Distance) : MeshCombination {
        public bool SimpleSplits { get; init; }
        public bool Ratchet { get; init; }
        public bool Average { get; init; }
        public bool Join { get; init; }
    }

    public sealed record Cleaned : MeshCombination;

    public sealed record Unwrapped(MeshUnwrapMethod Method) : MeshCombination { public Option<Plane> Symmetry { get; init; } }

    // --- [COMBINATIONS]

    public unsafe IO<Shapes<Mesh>> Run(Conditions conditions, Seq<Mesh> meshes) {
        Seq<int> indices = meshes.Map(static (_, index) => index).Strict();
        Seq<IO<Mesh>> copies = meshes.Map(static mesh => Products.Copied(mesh));
        Shapes<Mesh> Corresponding(Seq<Mesh> values) => new(values) { Sources = indices.Map(static index => Seq(index)).Strict() };

        return Products.OnGeometry(meshes.Map(static GeometryBase (mesh) => mesh), this switch {
            Joined { MissingColors: var missing } => IO.lift(() => missing.IsSome || Native.Available).Bind(native => native
                ? (from inputs in use(static () => new SimpleArrayMeshPointer())
                   from added in IO.lift(() => meshes.Iter(mesh => inputs.Add(mesh, asConst: true)))
                   let colors = missing.IfNone([]).Map(Native.Argb).Strict()
                   from joined in IO.lift(() => Native.Geometry<Mesh>(nameof(Joined), made => {
                       fixed (rhino_color* first = colors.AsSpan())
                           return ModelingNative.rhino_mesh_join_create((void*)inputs.ConstPointer(), first, (nuint)colors.Count, (void**)made);
                   }, inputs, meshes))
                   select joined).Bracket()
                : Products.Transfer(static () => new Mesh(), joined => IO.lift(() => joined.Append(meshes)).Bind(_ => Products.Of(() => joined))))
                .Map(joined => new Shapes<Mesh>(joined) { Sources = [indices] }),
            MatchedEdges match when !double.IsFinite(match.Distance) || match.Distance < 0d =>
                IO.fail<Shapes<Mesh>>(Fault.Of(RhinoReason.OutOfRange, match.Distance)),
            MatchedEdges match => Products.Acquired(Products.Transfer(copies))
                .Bind(held => Products.Many(() => Mesh.MatchEdges(held, match.Distance, match.SimpleSplits, match.Ratchet, match.Average, match.Join)))
                .Bracket()
                .Map(matched => match.Join && matched.Count is 1 ? new Shapes<Mesh>(matched) { Sources = [indices] } : new Shapes<Mesh>(matched)),
            Cleaned =>
                (from results in IO.lift(() => Mesh.CreateFromIterativeCleanup(meshes, conditions.Tolerances.Absolute) ?? new Mesh?[meshes.Count])
                 from owned in Products.Acquired(Products.Many(() => results.OfType<Mesh>(), minimum: 0))
                 from aligned in IO.lift(Fault.Unless(results.Length == meshes.Count, RhinoReason.Mismatched, (results.Length, meshes.Count)))
                 from made in Products.Each(copies.Map((copy, index) => results[index] is { } cleaned ? IO.pure(cleaned) : Products.Acquired(copy)))
                 select Corresponding(made)).BracketFail(),
            Unwrapped unwrap =>
                (from method in IO.lift(Conversions.Known(unwrap.Method))
                 from valid in IO.lift(Fault.Unless(unwrap.Symmetry.ForAll(static plane => plane.IsValid), RhinoReason.Invalid, unwrap.Symmetry))
                 from held in Products.Acquired(Products.Transfer(copies))
                 from unwrapped in (from unwrapper in use(() => new MeshUnwrapper(held))
                                    from symmetric in IO.lift(() => unwrap.Symmetry.Iter(plane => unwrapper.SymmetryPlane = plane))
                                    from accepted in Products.Accepted(() => unwrapper.Unwrap(method))
                                    select unit).Bracket()
                 select Corresponding(held)).BracketFail(),
        });
    }
}

public closed record Remesh : IOperation<Seq<GeometryBase>, Shapes<Mesh>> {
    public sealed record Quads(QuadRemeshParameters Settings) : Remesh { public Seq<Curve> Guides { get; init; } }

    public sealed record ShrinkWrap(ShrinkWrapParameters Settings) : Remesh { public Option<MeshingParameters> Meshing { get; init; } }

    // --- [REMESHING]

    public IO<Shapes<Mesh>> Run(Conditions conditions, Seq<GeometryBase> sources)
        => Products.OnGeometry(this is Quads withGuides ? sources + withGuides.Guides.Map(static GeometryBase (guide) => guide) : sources,
            cancelToken.Bind(token => (this, sources) switch {
                (Quads quads, [Brep brep]) => Products.Of(() => Mesh.QuadRemeshBrep(brep, quads.Settings, quads.Guides, Percent.Of(conditions), token)),
                (Quads quads, [Mesh mesh]) => Quadded(mesh, [], quads, conditions, token),
                (Quads quads, [_, _, ..]) when sources.ForAll(static source => source is Mesh) =>
                    (from joined in use(static () => new Mesh())
                     let meshes = toSeq(sources.OfType<Mesh>()).Strict()
                     from appended in IO.lift(() => joined.Append(meshes))
                     from remeshed in Quadded(joined, meshes.Scan(0, static (faces, part) => faces + part.Faces.Count), quads, conditions, token)
                     select remeshed).Bracket(),
                (Quads, _) => IO.fail<Mesh>(Fault.Of(RhinoReason.Mismatched, sources.Map(static source => source.ObjectType))),
                (ShrinkWrap wrap, [PointCloud cloud]) => Products.Of(() => Mesh.ShrinkWrap(cloud, wrap.Settings, token)),
                (ShrinkWrap wrap, [Mesh mesh]) => Products.Of(() => mesh.ShrinkWrap(wrap.Settings, token)),
                (ShrinkWrap wrap, _) when sources.ForAll(static source => source is Mesh) => Products.Of(() => Mesh.ShrinkWrap(sources.OfType<Mesh>(), wrap.Settings, token)),
                (ShrinkWrap wrap, _) => conditions.Meshing(wrap.Meshing, meshing => Products.Of(() => Mesh.ShrinkWrap(sources, wrap.Settings, meshing, token))),
            }).Map(mesh => new Shapes<Mesh>(mesh) { Sources = [sources.Map(static (_, index) => index).Strict()] }));

    private static IO<Mesh> Quadded(Mesh mesh, Seq<int> blocks, Quads quads, Conditions conditions, CancellationToken token)
        => (from ready in IO.lift(() => mesh.Normals.Count == mesh.Vertices.Count)
            from input in ready || !blocks.IsEmpty ? IO.pure(mesh) : Products.Acquired(Products.Copied(mesh))
            from valid in IO.lift(() => Fault.Unless(ready || (input.Normals.ComputeNormals() && input.Normals.Count == input.Vertices.Count), RhinoReason.Invalid, mesh.ObjectType))
            from made in Products.Of(() => input.QuadRemesh(blocks, quads.Settings, quads.Guides, Percent.Of(conditions), token))
            select made).Bracket();

    private sealed record Percent(IProgress<double> Target) : IProgress<int> {
        public void Report(int value) => Target.Report(value / 100d);

        public static IProgress<int>? Of(Conditions conditions) => conditions.Progress.Map(static IProgress<int> (target) => new Percent(target)).ValueUnsafe();
    }
}
