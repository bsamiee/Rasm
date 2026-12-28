using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record WalledMeshes(params Seq<Mesh> Values) : Shapes<Mesh>(Values) {
    public Seq<int> Walls { get; init; }

    public Seq<ComponentIndex> Moved { get; init; }
}

public closed record MeshThickening : IOperation<Mesh, WalledMeshes> {
    public sealed record Offset(double Distance) : MeshThickening {
        public bool Solid { get; init; }
        public Option<Vector3d> Direction { get; init; }
    }

    public sealed record Extruded(Seq<ComponentIndex> Components, Transform By) : MeshThickening {
        public bool AlongNormals { get; init; }
        public bool EdgeFrames { get; init; }
        public bool KeepOriginalFaces { get; init; }
        public Option<MeshExtruderParameterMode> TextureCoordinates { get; init; }
        public Option<MeshExtruderParameterMode> SurfaceParameters { get; init; }
        public Option<MeshExtruderFaceDirectionMode> FaceDirection { get; init; }
    }

    public IO<WalledMeshes> Run(Conditions conditions, Mesh mesh) => Operations.Abandonable(Seq(mesh), held => Thickened(held[0]));

    private IO<WalledMeshes> Thickened(Mesh mesh)
        => this switch {
            Offset offset =>
                from made in Calls.Of(() => (mesh.Offset(offset.Distance, offset.Solid, Conversions.Unset(offset.Direction), out List<int> walls), walls))
                from turned in when(offset.Solid && made.Value.SolidOrientation() < 0, IO.lift(() =>
                    made.Value.Flip(vertexNormals: true, faceNormals: true, faceOrientation: true, ngonsBoundaryDirection: true))).As()
                select new WalledMeshes(made.Value) { Walls = toSeq(made.Out) },
            Extruded extruded =>
                (from held in IO.lift(() => mesh.Within(extruded.Components))
                 from modes in IO.lift((
                     extruded.TextureCoordinates.Traverse(static mode => Conversions.Known(mode)).As(),
                     extruded.SurfaceParameters.Traverse(static mode => Conversions.Known(mode)).As(),
                     extruded.FaceDirection.Traverse(static mode => Conversions.Known(mode)).As())
                     .Apply(static (textures, parameters, direction) => (Textures: textures, Parameters: parameters, Direction: direction)).As())
                 from extruder in use(() => new MeshExtruder(mesh, held) {
                     Transform = extruded.By,
                     UVN = extruded.AlongNormals,
                     EdgeBasedUVN = extruded.EdgeFrames,
                     KeepOriginalFaces = extruded.KeepOriginalFaces,
                 })
                 from configured in IO.lift(() => {
                     modes.Textures.Iter(mode => extruder.TextureCoordinateMode = mode);
                     modes.Parameters.Iter(mode => extruder.SurfaceParameterMode = mode);
                     modes.Direction.Iter(mode => extruder.FaceDirectionMode = mode);
                 })
                 from walled in (from result in Scopes.Captured(() => (Accepted: extruder.ExtrudedMesh(out Mesh moved, out List<ComponentIndex> map), Mesh: moved, Map: map),
                                     static answer => [answer.Mesh])
                                 from accepted in IO.lift(Fault.Unless(result.Accepted, RhinoReason.Declined, extruded.Components))
                                 from moved in Calls.Of(() => result.Mesh)
                                 select new WalledMeshes(moved) { Moved = Conversions.Rows(result.Map), Walls = Conversions.Rows(extruder.GetWallFaces()) }).BracketFail()
                 select walled).Bracket(),
        };
}
