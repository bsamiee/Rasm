using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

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
        => Products.OnGeometry(sources, this switch {
            OfMeshes meshes => IO.lift(() => Typed<Mesh>(sources)).Bind(typed => meshes.Settings.Match(
                Some: create => use(create).Bind(options => Converted(typed, mesh => SubD.CreateFromMesh(mesh, options))).Bracket(),
                None: () => Converted(typed, SubD.CreateFromMesh))),
            OfSurfaces surfaces => IO.lift(() => Typed<Surface>(sources)).Bind(typed =>
                Converted(typed, surface => SubD.CreateFromSurface(surface, surfaces.Method, surfaces.Corners))),
            Joined join => IO.lift(() => Typed<SubD>(sources))
                .Bind(typed => Products.Many(() => SubD.JoinSubDs(typed, conditions.Tolerances.Absolute, join.CreaseEdges, join.PreserveSymmetry)))
                .Map(static joined => new Shapes<SubD>(joined)),
        });

    private static IO<Shapes<SubD>> Converted<T>(Seq<T> sources, Func<T, SubD?> convert) where T : GeometryBase
        => Products.Many(() => sources.Map(source => convert(source)), minimum: 0)
            .Map(static made => new Shapes<SubD>(made) { Sources = made.Map(static (_, index) => Seq(index)).Strict() });

    private static Fin<Seq<T>> Typed<T>(Seq<GeometryBase> sources) where T : GeometryBase
        => Products.Each(sources, static (source, index) => source is T held
            ? Fin.Succ(held)
            : Fault.Of(RhinoReason.Mismatched, (source.ObjectType, typeof(T)), index));
}

public sealed record LimitPatches(SubD.NurbsSurfaceType Size) : IOperation<SubD, LimitShapes> {
    public unsafe IO<LimitShapes> Run(Conditions conditions, SubD subject)
        => Products.OnGeometry([subject],
            (from regions in use(static () => new SimpleArrayInt())
             from surfaces in use(static () => new SimpleArrayGeometryPointer())
             from read in IO.lift(() => Native.Value<Unit>(Size, _ => ModelingNative.rhino_subd_patches_read(
                 (void*)Interop.NativeGeometryConstPointer(subject), (byte)Size, (void*)regions.NonConstPointer(), (void*)surfaces.NonConstPointer()), subject, regions, surfaces))
             let addresses = regions.ToArray()
             from shaped in (from pieces in Products.Acquired(Products.Many(surfaces.ToNonConstArray, minimum: 0))
                             let stride = pieces.IsEmpty ? 0 : addresses.Length / pieces.Count
                             from aligned in IO.lift(Fault.Unless(stride * pieces.Count == addresses.Length && (pieces.IsEmpty || stride >= 2),
                                 RhinoReason.Mismatched, (addresses.Length, pieces.Count)))
                             from patches in IO.lift(Products.Each(pieces, (piece, index) => {
                                 int start = index * stride;
                                 int count = addresses[start + 1];
                                 return piece is not NurbsSurface patch
                                     ? Fin.Fail<NurbsSurface>(Fault.Of(RhinoReason.Mismatched, piece.ObjectType, index))
                                     : Fault.Unless(count >= 0 && count <= stride - 2, RhinoReason.OutOfRange, count, index).Map(_ => patch);
                             }))
                             select new LimitShapes(patches) {
                                 At = patches.Map((_, index) => {
                                     int start = index * stride;
                                     return (Face: unchecked((uint)addresses[start]), SubdivisionPath: toSeq(Enumerable.Range(start + 2, addresses[start + 1]))
                                         .Map(at => (ushort)addresses[at]).Strict());
                                 }).Strict(),
                             }).BracketFail()
             select shaped).Bracket());
}

public sealed record LimitShapes(params Seq<NurbsSurface> Values) : Shapes<NurbsSurface>(Values) {
    public Seq<(uint Face, Seq<ushort> SubdivisionPath)> At { get; init; }
}
