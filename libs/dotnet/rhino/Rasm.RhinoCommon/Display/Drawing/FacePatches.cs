using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class FacePatches {
    extension(GeometryBase geometry) {
        public IO<GeometryBase> DuplicateFaces(Seq<ComponentIndex> faces)
            => geometry switch {
                _ when faces.IsEmpty => IO.pure(geometry),
                Mesh mesh => Scopes.Acquired(Calls.Copied(mesh)).Bind(copy => Scopes.Acquired(Calls.Of(() => copy.Faces.ExtractFaces(faces.Map(static face => face.Index)))))
                    .Map<GeometryBase>(static part => part),
                Brep brep => Cut(brep, faces),
                Extrusion extrusion => Scopes.Acquired(Calls.Of(() => extrusion.ToBrep(splitKinkyFaces: false)))
                    .Bind(brep => Cut(brep, faces.Map(extrusion.GetBrepFormComponentIndex))),
                SubD subd => use(static () => SubDToBrepOptions.DefaultUnpacked).Bind(options => Scopes.Acquired(Calls.Of(() => subd.ToBrep(options))))
                    .Bind(brep => Cut(brep, toSeq(brep.Faces).Filter(face => face.ProxyBrepSubDFaceId switch {
                        0 => subd.ClosestPoint(face.PointAt(face.Domain(0).Mid, face.Domain(1).Mid), out Point3d _, out SubDComponentParameter parameter)
                            && faces.Exists(part => part.Index == parameter.ActiveFaceId),
                        var id => faces.Exists(part => part.Index == id),
                    }).Map(static face => face.ComponentIndex()).Strict())),
                _ => IO.fail<GeometryBase>(Fault.Of(RhinoReason.Unsupported, geometry.ObjectType)),
            };
    }

    private static IO<GeometryBase> Cut(Brep source, Seq<ComponentIndex> faces)
        => Scopes.Acquired(Calls.Of(() => source.DuplicateSubBrep(faces.Map(static face => face.Index)))).Map<GeometryBase>(static brep => brep);
}
