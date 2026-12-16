using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.SubDs;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record SubDConversion : IOperation<Seq<GeometryBase>, Shapes<SubD>> {
    public sealed record OfMeshes(SubDCreation Settings) : SubDConversion;

    public sealed record OfSurfaces : SubDConversion {
        public SubDFromSurfaceMethods Method { get; init; } = SubDFromSurfaceMethods.SubDFriendlyFit;

        public bool Corners { get; init; } = true;
    }

    public sealed record Joined : SubDConversion {
        public bool CreaseEdges { get; init; }

        public bool PreserveSymmetry { get; init; }
    }

    // --- [CONVERSIONS]

    public IO<Shapes<SubD>> Run(Conditions conditions, Seq<GeometryBase> sources)
        => this switch {
            OfMeshes { Settings: var settings } => use(() => new SubDCreationOptions {
                InteriorCreaseTest = settings.InteriorCreaseTest,
                ConvexCornerTest = settings.ConvexCornerTest,
                MaximumConvexCornerEdgeCount = settings.MaximumConvexCornerEdgeCount,
                MaximumConvexCornerAngleRadians = settings.MaximumConvexCornerAngle,
                ConcaveCornerTest = settings.ConcaveCornerTest,
                MinimumConcaveCornerEdgeCount = settings.MinimumConcaveCornerEdgeCount,
                MinimumConcaveCornerAngleRadians = settings.MinimumConcaveCornerAngle,
                TextureCoordinateTest = settings.TextureCoordinateTest,
                InterpolateMeshVertices = settings.InterpolateMeshVertices,
            })
                .Bind(options => Converted<Mesh>(sources, mesh => SubD.CreateFromMesh(mesh, options)))
                .Bracket(),
            OfSurfaces { Method: var method, Corners: var corners } => Converted<Surface>(sources, surface => SubD.CreateFromSurface(surface, method, corners)),
            Joined { CreaseEdges: var creased, PreserveSymmetry: var symmetric } =>
                from subds in IO.lift(Typed<SubD>(sources))
                from joined in Products.Many(() => SubD.JoinSubDs(subds, conditions.Tolerances.Absolute, creased, symmetric))
                select new Shapes<SubD>(joined),
        };

    private static IO<Shapes<SubD>> Converted<TSource>(Seq<GeometryBase> sources, Func<TSource, SubD?> convert) where TSource : GeometryBase
        => from typed in IO.lift(Typed<TSource>(sources))
           from made in Products.Transfer(typed.Map(source => Products.Of(() => convert(source))))
           select new Shapes<SubD>(made) { Sources = made.Map(static (_, index) => Seq(index)).Strict() };

    private static Fin<Seq<TSource>> Typed<TSource>(Seq<GeometryBase> sources) where TSource : GeometryBase
        => Products.Each(sources, static (source, index) => source is TSource held
            ? Fin.Succ(held)
            : Fault.Of(RhinoReason.Mismatched, (source.ObjectType, typeof(TSource)), index));
}

public sealed record SubDCreation(
    SubDCreationOptions.InteriorCreaseOption InteriorCreaseTest,
    SubDCreationOptions.ConvexCornerOption ConvexCornerTest,
    uint MaximumConvexCornerEdgeCount,
    double MaximumConvexCornerAngle,
    SubDCreationOptions.ConcaveCornerOption ConcaveCornerTest,
    uint MinimumConcaveCornerEdgeCount,
    double MinimumConcaveCornerAngle,
    SubDCreationOptions.TextureCoordinateOption TextureCoordinateTest,
    bool InterpolateMeshVertices) {

    // --- [PRESETS]

    public static SubDCreation Smooth => Read(SubDCreationOptions.Smooth);

    public static SubDCreation InteriorCreases => Read(SubDCreationOptions.InteriorCreases);

    public static SubDCreation ConvexCornersAndInteriorCreases => Read(SubDCreationOptions.ConvexCornersAndInteriorCreases);

    public static SubDCreation ConvexAndConcaveCornersAndInteriorCreases => Read(SubDCreationOptions.ConvexAndConcaveCornersAndInteriorCreases);

    private static SubDCreation Read(SubDCreationOptions preset) {
        using SubDCreationOptions held = preset;
        return new(
            held.InteriorCreaseTest,
            held.ConvexCornerTest,
            held.MaximumConvexCornerEdgeCount,
            held.MaximumConvexCornerAngleRadians,
            held.ConcaveCornerTest,
            held.MinimumConcaveCornerEdgeCount,
            held.MinimumConcaveCornerAngleRadians,
            held.TextureCoordinateTest,
            held.InterpolateMeshVertices);
    }
}

public sealed record LimitPatches(SubD.NurbsSurfaceType Size) : IOperation<SubD, LimitShapes> {
    public unsafe IO<LimitShapes> Run(Conditions conditions, SubD subject)
        => use(static () => new SimpleArrayInt())
            .Bind(IO<LimitShapes> (SimpleArrayInt regions) => use(static () => new SimpleArrayGeometryPointer())
                .Bind(IO<LimitShapes> (SimpleArrayGeometryPointer surfaces) => IO.lift(Fin<LimitShapes> () => Native.Value<Unit>(Size, _ => ModelingNative.rasm_rhino_subd_patches_read(
                            (void*)Interop.NativeGeometryConstPointer(subject), (byte)Size, (void*)regions.NonConstPointer(), (void*)surfaces.NonConstPointer()), subject)
                    .Bind(Fin<LimitShapes> (Unit _) => Raised(regions.ToArray(), surfaces.ToNonConstArray())))))
            .Bracket();

    private static Fin<LimitShapes> Raised(int[] regions, GeometryBase[] surfaces)
        => Products.Each(toSeq(surfaces), static (surface, index) => surface is NurbsSurface patch ? Fin.Succ(patch) : Fault.Of(RhinoReason.Mismatched, surface.ObjectType, index))
            .Map(patches => new LimitShapes(patches) {
                At = patches
                    .Map((_, index) => index * (regions.Length / patches.Count))
                    .Map(start => (Face: unchecked((uint)regions[start]), SubdivisionPath: toSeq(regions[(start + 2)..(start + 2 + regions[start + 1])]).Map(static corner => (ushort)corner).Strict()))
                    .Strict(),
            });
}

public sealed record LimitShapes(params Seq<NurbsSurface> Values) : Shapes<NurbsSurface>(Values) {
    public Seq<(uint Face, Seq<ushort> SubdivisionPath)> At { get; init; }
}
