using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PlacementParts(Vector3d Position, Vector3d Scale, Vector3d Rotation, Vector3d Offset, Vector3d Repeat, Vector3d Turn);

public sealed record TexturePlacement(int Channel, TextureMapping Mapping) {
    public Option<Transform> Local { get; init; }

    // --- [OBJECTS]

    public static int AvailableChannel(params Seq<RhinoObject> owners)
        => Enumerable.Range(2, int.MaxValue - 1).Except(owners.Bind(static owner => toSeq(owner.GetTextureChannels())
            + Contents.Materials(owner).Bind(Contents.Tree).Choose(static content => content switch {
                RenderTexture texture when texture.GetProjectionMode() is TextureProjectionMode.MappingChannel => Some(texture.GetMappingChannel()),
                IAppearanceContent material => material.MappingChannel,
                _ => None,
            })).Add(ObjectAttributes.OCSMappingChannelId)).First();

    public static IO<Seq<TexturePlacement>> Read(RhinoObject rhinoObject)
        => IO.lift(() => toSeq(rhinoObject.GetTextureChannels())).Bind(channels => channels.MapM(channel =>
            Scopes.Acquired(Calls.Of(() => (rhinoObject.GetTextureMapping(channel, out Transform local), local)), static read => IO.lift(read.Value.Dispose))
                .Map(read => new TexturePlacement(channel, read.Value) { Local = Some(read.Out) }))).OnMainThread;

    public IO<Unit> Assign(RhinoObject rhinoObject)
        => IO.lift(() => Fault.Unless((Mapping.MappingType is TextureMappingType.OcsMapping) == (Channel == ObjectAttributes.OCSMappingChannelId),
            RhinoReason.Mismatched, (Mapping.MappingType, Channel)))
            .Bind(_ => Calls.Accepted(() => Local.Match(
                Some: local => rhinoObject.SetTextureMapping(Channel, Mapping, local),
                None: () => rhinoObject.SetTextureMapping(Channel, Mapping)) is not 0)).OnMainThread;

    public static IO<Unit> Framed(RhinoObject owner, Plane frame)
        => Scopes.Acquired(Calls.Of(() => TextureMapping.CreateOcsMapping(frame)))
            .Bind(mapping => new TexturePlacement(ObjectAttributes.OCSMappingChannelId, mapping).Assign(owner)).Bracket().OnMainThread;

    public static IO<Unit> Framed(RhinoDoc doc, string label, Seq<RhinoObject> objects)
        => Commits.Commit(doc, label, objects.IterM(static found => Framed(found, found.ObjectFrame()))).Map(static _ => unit);

    public static IO<Unit> Cleared(RhinoDoc doc, string label, Seq<RhinoObject> objects, int channel)
        => Commits.Commit(doc, label, objects.IterM(found => Calls.Accepted(() => found.SetTextureMapping(channel, tm: null) is not 0))).Map(static _ => unit);

    // --- [PARTS]

    public IO<PlacementParts> Parts
        => IO.lift(() => {
            Mapping.Decompose(
                Local.IfNone(Transform.Identity), out Vector3d position, out Vector3d scale, out Vector3d rotation, out Vector3d offset, out Vector3d repeat, out Vector3d turn);
            return new PlacementParts(position, scale, rotation, offset, repeat, turn);
        });

    public IO<Seq<(Point3d Texture, int Side)>> Evaluate(Seq<(Point3d Point, Vector3d Normal)> samples)
        => IO.lift(() => {
            Transform local = Local.IfNone(Transform.Identity);
            Transform normals = local.Transpose();
            return local.TryGetInverse(out Transform points) switch {
                true => Calls.Each(samples, Fin<(Point3d Texture, int Side)> (sample, index) =>
                    Mapping.Evaluate(sample.Point, sample.Normal, out Point3d texture, points, normals) switch {
                        0 => Fault.Of(RhinoReason.Declined, sample.Point, index),
                        var side => (texture, side),
                    }),
                false => Fault.Of(RhinoReason.Declined, local),
            };
        });

    // --- [COORDINATES]

    public IO<Seq<Mesh>> Projected(RhinoObject owner, GeometryBase shape)
        => Scopes.Acquired((from parameters in use(Calls.Of(() => owner.GetRenderMeshParameters()))
                            from meshes in IO.lift(() => MeshRequest.Tessellate(shape, MeshType.Render, Some(parameters)))
                            select toSeq(meshes)).Bracket())
            .Map(meshes => {
                Transform local = Local.IfNone(Transform.Identity);
                _ = meshes.Iter(mesh => mesh.SetTextureCoordinates(Mapping, local, lazy: false, seamCheck: true));
                return meshes;
            }).OnMainThread;

    public IO<(Mesh Mesh, int Dimension, Seq<Point3d> Coordinates)> Prepare(Mesh source)
        => Prepared(source, mesh => {
            Transform local = Local.IfNone(Transform.Identity);
            mesh.SetCachedTextureCoordinates(Mapping, ref local);
        }, mesh => mesh.GetCachedTextureCoordinates(Mapping.Id));

    public static IO<(Mesh Mesh, int Dimension, Seq<Point3d> Coordinates)> Prepare(Mesh source, RhinoObject owner, Material material, Texture texture)
        => Prepared(source, mesh => mesh.SetCachedTextureCoordinatesFromMaterial(owner, material), mesh => mesh.GetCachedTextureCoordinates(owner, texture))
            .OnMainThread;

    private static IO<(Mesh Mesh, int Dimension, Seq<Point3d> Coordinates)> Prepared(
        Mesh source, Action<Mesh> prepare, Func<Mesh, CachedTextureCoordinates?> read)
        => Scopes.Transfer(Calls.Copied(source, prepare), mesh =>
            Scopes.Acquired(Calls.Of(() => read(mesh)))
                .Map(cache => (mesh, cache.Dim, toSeq(cache).Strict()))
                .Bracket());
}
