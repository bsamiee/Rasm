using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record BrepConversion : IOperation<GeometryBase, Shapes<Brep>> {
    public bool SplitKinkyFaces { get; init; }

    public bool TrimMeshTriangles { get; init; } = true;

    public bool PackFaces { get; init; }

    public Option<SubDToBrepOptions.ExtraordinaryVertexProcessOption> ExtraordinaryVertices { get; init; }

    public IO<Shapes<Brep>> Run(Conditions conditions, GeometryBase subject) => Converted(subject).Map(static made => new Shapes<Brep>(made));

    internal static IO<Brep> Scoped(GeometryBase source) => source is Brep brep ? IO.pure(brep) : Scopes.Acquired(new BrepConversion().Converted(source));

    private IO<Brep> Converted(GeometryBase subject)
        => Calls.OnGeometry([subject], subject switch {
            Brep brep => Calls.Of(brep.DuplicateBrep),
            BrepFace face => Calls.Of(() => face.DuplicateFace(duplicateMeshes: false)),
            Extrusion extrusion => Calls.Of(() => extrusion.ToBrep(SplitKinkyFaces)),
            Surface surface => Calls.Of(surface.ToBrep),
            Mesh mesh => Calls.Of(() => Brep.CreateFromMesh(mesh, TrimMeshTriangles)),
            SubD subd => use(() => ExtraordinaryVertices.Map(process => new SubDToBrepOptions(PackFaces, process))
                    .IfNone(() => PackFaces ? SubDToBrepOptions.DefaultPacked : SubDToBrepOptions.DefaultUnpacked))
                .Bind(options => Calls.Of(() => subd.ToBrep(options)))
                .Bracket(),
            _ => Calls.Of(() => Brep.TryConvertBrep(subject)),
        });
}
