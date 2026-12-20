using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.SubDs;

// --- [MODELS] --------------------------------------------------------------------------

public closed record SubDConversion : IOperation<Seq<GeometryBase>, Shapes<SubD>> {
    public sealed record OfMeshes : SubDConversion {
        public Option<Func<SubDCreationOptions>> Settings { get; init; }
    }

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
        => Calls.OnGeometry(sources, this switch {
            OfMeshes meshes => IO.lift(() => Shapes<Mesh>.Typed(sources)).Bind(typed => meshes.Settings.Match(
                Some: create => use(create).Bind(options => Shapes<SubD>.Converted(typed, mesh => SubD.CreateFromMesh(mesh, options), minimum: 0)).Bracket(),
                None: () => Shapes<SubD>.Converted(typed, SubD.CreateFromMesh, minimum: 0))),
            OfSurfaces surfaces => IO.lift(() => Conversions.Known(surfaces.Method)
                    .Bind(static method => Fault.Unless(method is not SubDFromSurfaceMethods.Unset, RhinoReason.Invalid, method))
                    .Bind(_ => Shapes<Surface>.Typed(sources)))
                .Bind(typed => Shapes<SubD>.Converted(typed, surface => SubD.CreateFromSurface(surface, surfaces.Method, surfaces.Corners), minimum: 0)),
            Joined join => IO.lift(() => Shapes<SubD>.Typed(sources))
                .Bind(typed => Calls.Many(() => SubD.JoinSubDs(typed, conditions.Tolerances.Absolute, join.CreaseEdges, join.PreserveSymmetry)))
                .Map(static joined => new Shapes<SubD>(joined)),
        });

}

public readonly record struct SubDRegion(uint Component, ushort Depth, Seq<ushort> Subdivisions, bool Reversed, bool Transient) {
    public bool Complete => Depth == Subdivisions.Count;

    internal static unsafe SubDRegion Read(rhino_subd_region region)
        => new(region.component, region.depth, LanguageExt.Seq.createRange(new ReadOnlySpan<ushort>(region.subdivisions, region.subdivision_count)), region.reversed, region.transient);
}

public sealed record PatchRegion(SubDRegion Face, (SubDRegion South, SubDRegion East, SubDRegion North, SubDRegion West) Edges, Seq<uint> Vertices) {
    internal static PatchRegion Read(rhino_subd_patch_region region)
        => new(SubDRegion.Read(region.face),
            (SubDRegion.Read(region.edges[0]), SubDRegion.Read(region.edges[1]), SubDRegion.Read(region.edges[2]), SubDRegion.Read(region.edges[3])),
            [region.vertices[0], region.vertices[1], region.vertices[2], region.vertices[3]]);
}

public sealed record LimitPatches(SubD.NurbsSurfaceType Size) : IOperation<SubD, LimitShapes> {
    public unsafe IO<LimitShapes> Run(Conditions conditions, SubD subject)
        => Calls.OnGeometry([subject], IO.lift(() => Native.GeometryRows<rhino_subd_patch_region, (NurbsSurface Surface, PatchRegion Region)>(
            Size,
            static (row, value) => Calls.Validated<NurbsSurface>(value.ValueUnsafe(), row.face.component).Map(surface => (surface, PatchRegion.Read(row))),
            patches => ModelingNative.rhino_subd_patches_read_owned((void*)Interop.NativeGeometryConstPointer(subject), (byte)Size, *patches), subject)
            .Map(static patches => new LimitShapes(patches.Map(static row => row.Surface).Strict()) { Regions = patches.Map(static row => row.Region).Strict() })));
}

public sealed record LimitShapes(params Seq<NurbsSurface> Values) : Shapes<NurbsSurface>(Values) {
    public Seq<PatchRegion> Regions { get; init; }

    public Seq<(uint Face, Seq<ushort> SubdivisionPath)> At => Regions.Map(static region => (region.Face.Component, region.Face.Subdivisions));
}
