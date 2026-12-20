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

public sealed record LimitPatches(SubD.NurbsSurfaceType Size) : IOperation<SubD, LimitShapes> {
    public unsafe IO<LimitShapes> Run(Conditions conditions, SubD subject)
        => Calls.OnGeometry([subject],
            (from regions in use(static () => new SimpleArrayInt())
             from surfaces in use(static () => new SimpleArrayGeometryPointer())
             let read = Shapes<NurbsSurface>.Created(() => Native.Value<Unit>(Size, _ => ModelingNative.rhino_subd_patches_read(
                 (void*)Interop.NativeGeometryConstPointer(subject), (byte)Size, (void*)regions.NonConstPointer(), (void*)surfaces.NonConstPointer()),
                 subject, regions, surfaces), surfaces.ToNonConstArray, minimum: 0)
             from shaped in (from pieces in Scopes.Acquired(read)
                             let addresses = regions.ToArray()
                             let stride = pieces.IsEmpty ? 0 : addresses.Length / pieces.Count
                             from aligned in IO.lift(Fault.Unless(stride * pieces.Count == addresses.Length && (pieces.IsEmpty || stride >= 2),
                                 RhinoReason.Mismatched, (addresses.Length, pieces.Count)))
                             from entries in IO.lift(Calls.Each(pieces, (_, index) => {
                                 int start = index * stride;
                                 int count = addresses[start + 1];
                                 return Fault.Unless(count >= 0 && count <= stride - 2, RhinoReason.OutOfRange, count, index)
                                     .Map(_ => (Face: unchecked((uint)addresses[start]), SubdivisionPath: toSeq(Enumerable.Range(start + 2, count)).Map(at => (ushort)addresses[at]).Strict()));
                             }))
                             select new LimitShapes(pieces) { At = entries }).BracketFail()
             select shaped).Bracket());
}

public sealed record LimitShapes(params Seq<NurbsSurface> Values) : Shapes<NurbsSurface>(Values) {
    public Seq<(uint Face, Seq<ushort> SubdivisionPath)> At { get; init; }
}
