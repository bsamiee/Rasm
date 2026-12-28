using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.SubDs;

// --- [TYPES] ---------------------------------------------------------------------------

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
        => Scopes.Acquired(Calls.Copied(subject)).Bind(own => IO.lift(() => Native.GeometryRows<rhino_subd_patch_region, (NurbsSurface Surface, PatchRegion Region)>(
            Size,
            static (row, value) => Calls.Validated<NurbsSurface>(value.ValueUnsafe(), row.face.component).Map(surface => (surface, PatchRegion.Read(row))),
            patches => ModelingNative.rhino_subd_patches_read((void*)Interop.NativeGeometryConstPointer(own), (byte)Size, *patches), own)
            .Map(static patches => new LimitShapes(patches.Map(static row => row.Surface).Strict()) { Regions = patches.Map(static row => row.Region).Strict() }))).Bracket();
}

public sealed record LimitShapes(params Seq<NurbsSurface> Values) : Shapes<NurbsSurface>(Values) {
    public Seq<PatchRegion> Regions { get; init; }

    public Seq<(uint Face, Seq<ushort> SubdivisionPath)> At => Regions.Map(static region => (region.Face.Component, region.Face.Subdivisions));
}
