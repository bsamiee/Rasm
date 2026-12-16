using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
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

    public unsafe IO<Shapes<Mesh>> Run(Conditions conditions, Seq<Mesh> meshes)
        => this switch {
            Joined { MissingColors: var missing } => iff(
                    IO.lift(() => missing.IsSome || Native.Available),
                    Products.OnGeometry(meshes.Map(static GeometryBase (mesh) => mesh).Strict(),
                        (from inputs in use(static () => new SimpleArrayMeshPointer())
                         from added in IO.lift(() => meshes.Iter(mesh => inputs.Add(mesh, asConst: true)))
                         let colors = missing.IfNone([]).Map(Native.Argb).Strict()
                         from joined in IO.lift(() => Native.Geometry<Mesh>(nameof(Joined), made => {
                             fixed (rasm_rhino_color* first = colors.AsSpan())
                                 return ModelingNative.rasm_rhino_mesh_join_create((void*)inputs.ConstPointer(), first, (nuint)colors.Count, (void**)made);
                         }, inputs))
                         select joined).Bracket()),
                    Products.Transfer(static () => new Mesh(), joined => IO.lift(() => joined.Append(meshes)).Bind(_ => Products.Of(() => joined))))
                .As()
                .Map(joined => new Shapes<Mesh>(joined) { Sources = [meshes.Map(static (_, index) => index)] }),
            MatchedEdges match => Products.Transfer(meshes.Map(static mesh => Products.Copied(mesh)))
                .Bind(copies => Products.Many(() => Mesh.MatchEdges(copies, match.Distance, match.SimpleSplits, match.Ratchet, match.Average, match.Join)))
                .Bracket()
                .Map(static matched => new Shapes<Mesh>(matched)),
            Cleaned => IO.lift(() => toSeq(Mesh.CreateFromIterativeCleanup(meshes, conditions.Tolerances.Absolute) ?? new Mesh?[meshes.Count]))
                .Bind(cleaned => Products.Transfer(meshes.Zip(cleaned, static (input, made) => made is null ? Products.Copied(input) : Products.Of(() => made))))
                .Map(static made => new Shapes<Mesh>(made) { Sources = made.Map(static (_, index) => Seq(index)) }),
            Unwrapped unwrap => Products.Transfer(meshes.Map(static mesh => Products.Copied(mesh)))
                .Bind(copies => (
                    from unwrapper in use(() => new MeshUnwrapper(copies))
                    from symmetric in IO.lift(() => unwrap.Symmetry.Iter(plane => unwrapper.SymmetryPlane = plane))
                    from unwrapped in Products.Accepted(() => unwrapper.Unwrap(unwrap.Method))
                    select copies).Bracket())
                .BracketFail()
                .Map(static unwrapped => new Shapes<Mesh>(unwrapped) { Sources = unwrapped.Map(static (_, index) => Seq(index)) }),
        };
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record Remesh : IOperation<Seq<GeometryBase>, Shapes<Mesh>> {
    public sealed record Quads(QuadRemeshParameters Settings) : Remesh { public Seq<Curve> Guides { get; init; } }

    public sealed record ShrinkWrap(ShrinkWrapParameters Settings) : Remesh { public Option<MeshingParameters> Meshing { get; init; } }

    // --- [REMESHING]

    public IO<Shapes<Mesh>> Run(Conditions conditions, Seq<GeometryBase> sources)
        => ((this, sources, Meshes: toSeq(sources.OfType<Mesh>()).Strict()) switch {
            (Quads quads, [Brep brep], _) => cancelToken.Bind(token => Products.Of(() => Mesh.QuadRemeshBrep(brep, quads.Settings, quads.Guides, Percent.Of(conditions), token))),
            (Quads quads, [Mesh mesh], _) => Quadded(conditions, quads, mesh, []),
            (Quads quads, _, var meshes) when meshes.Count > 1 && meshes.Count == sources.Count =>
                (from joined in use(static () => new Mesh())
                 from appended in IO.lift(() => joined.Append(meshes))
                 from merged in Quadded(conditions, quads, joined, meshes.Scan(0, static (faces, part) => faces + part.Faces.Count))
                 select merged).Bracket(),
            (Quads, _, _) => IO.fail<Mesh>(Fault.Of(RhinoReason.Mismatched, sources.Map(static source => source.ObjectType))),
            (ShrinkWrap wrap, [PointCloud cloud], _) => cancelToken.Bind(token => Products.Of(() => Mesh.ShrinkWrap(cloud, wrap.Settings, token))),
            (ShrinkWrap wrap, [Mesh mesh], _) => cancelToken.Bind(token => Products.Of(() => mesh.ShrinkWrap(wrap.Settings, token))),
            (ShrinkWrap wrap, _, var meshes) when meshes.Count == sources.Count => cancelToken.Bind(token => Products.Of(() => Mesh.ShrinkWrap(meshes, wrap.Settings, token))),
            (ShrinkWrap wrap, _, _) => conditions.Meshing(wrap.Meshing, meshing => cancelToken.Bind(token => Products.Of(() => Mesh.ShrinkWrap(sources, wrap.Settings, meshing, token)))),
        }).Map(mesh => new Shapes<Mesh>(mesh) { Sources = [sources.Map(static (_, index) => index)] });

    private static IO<Mesh> Quadded(Conditions conditions, Quads quads, Mesh mesh, Seq<int> blocks)
        => iff(
                IO.lift(() => mesh.Normals.Count == mesh.Vertices.Count),
                cancelToken.Bind(token => Products.Of(() => mesh.QuadRemesh(blocks, quads.Settings, quads.Guides, Percent.Of(conditions), token))),
                use(() => mesh.DuplicateMesh())
                    .Bind(copy => IO.lift(() => Fault.Unless(copy.Normals.ComputeNormals() && copy.Normals.Count == copy.Vertices.Count, RhinoReason.Invalid, mesh.ObjectType))
                        .Bind(_ => Quadded(conditions, quads, copy, blocks)))
                    .Bracket())
            .As();

    private sealed record Percent(IProgress<double> Target) : IProgress<int> {
        public void Report(int value) => Target.Report(value / 100d);

        public static IProgress<int>? Of(Conditions conditions) => conditions.Progress.Map(static IProgress<int> (target) => new Percent(target)).ValueUnsafe();
    }
}
