using System.Runtime.CompilerServices;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.Rhino.Render.Content;

// --- [MODELS] --------------------------------------------------------------------------

[Union(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record MappingPrimitive {
    public sealed record Framed(Plane Plane, Interval Dx, Interval Dy, Interval Dz, bool Capped) : MappingPrimitive;

    public sealed record Cylindrical(Cylinder Cylinder, bool Capped) : MappingPrimitive;

    public sealed record Spherical(Sphere Sphere) : MappingPrimitive;

    public sealed record CustomMesh(Mesh Mesh) : MappingPrimitive;
}

public sealed record ChannelMapping(int Channel, Transform Local, TextureMapping Mapping);

public sealed record MappingFrame(Vector3d Position, Vector3d Scale, Vector3d Rotation, Vector3d UvwOffset, Vector3d UvwRepeat, Vector3d UvwRotation);

public sealed record MappingSample(Point3d Point, Vector3d Normal);

public sealed record MappedPoint(Point3d Texture, int Side);

public sealed record MeshTextureCoordinates(int Dimension, Seq<Point3d> Points);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Mappings {

    // --- [DECODING]

    public static IO<Option<MappingPrimitive>> Primitive(TextureMapping mapping) =>
        IO.lift(() => mapping.MappingType).Bind(kind => kind switch {
            TextureMappingType.PlaneMapping or TextureMappingType.OcsMapping => Read(() =>
                (mapping.TryGetMappingPlane(out Plane plane, out Interval dx, out Interval dy, out Interval dz, out bool capped), new MappingPrimitive.Framed(plane, dx, dy, dz, capped))),
            TextureMappingType.BoxMapping => Read(() =>
                (mapping.TryGetMappingBox(out Plane plane, out Interval dx, out Interval dy, out Interval dz, out bool capped), new MappingPrimitive.Framed(plane, dx, dy, dz, capped))),
            TextureMappingType.CylinderMapping => Read(() =>
                (mapping.TryGetMappingCylinder(out Cylinder cylinder, out bool capped), new MappingPrimitive.Cylindrical(cylinder, capped))),
            TextureMappingType.SphereMapping => Read(() => (mapping.TryGetMappingSphere(out Sphere sphere), new MappingPrimitive.Spherical(sphere))),
            TextureMappingType.MeshMappingPrimitive => Read(() => (mapping.TryGetMappingMesh(out Mesh mesh), new MappingPrimitive.CustomMesh(mesh))),
            TextureMappingType.None or TextureMappingType.SurfaceParameters or TextureMappingType.SurfaceMappingPrimitive
                or TextureMappingType.BrepMappingPrimitive or TextureMappingType.FalseColors => IO.pure(Option<MappingPrimitive>.None),
        });

    public static IO<MappingFrame> Decompose(TextureMapping mapping, Transform localTransform) =>
        IO.lift(() => {
            mapping.Decompose(localTransform, out Vector3d position, out Vector3d scale, out Vector3d rotation, out Vector3d offset, out Vector3d repeat, out Vector3d uvwRotation);
            return new MappingFrame(position, scale, rotation, offset, repeat, uvwRotation);
        });

    private static IO<Option<MappingPrimitive>> Read<T>(Func<(bool Accepted, T Primitive)> host, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : MappingPrimitive =>
        Products.Accepted(host, member, line).Map(static primitive => Some<MappingPrimitive>(primitive));

    // --- [EVALUATION]

    public static IO<Seq<MappedPoint>> Evaluate(TextureMapping mapping, Seq<MappingSample> samples, Transform objectTransform) =>
        from inverse in Products.Accepted(() => (objectTransform.TryGetInverse(out Transform points), points))
        let normals = objectTransform.Transpose()
        from result in IO.lift(Products.Each(samples, (sample, index) => mapping.Evaluate(sample.Point, sample.Normal, out Point3d texture, inverse, normals) switch {
            var side => Fault.Unless(side is not 0, RhinoReason.Declined, sample.Point, index).Map(_ => new MappedPoint(texture, side)),
        }))
        select result;

    // --- [CHANNELS]

    public static IO<Seq<ChannelMapping>> Channels(RhinoObject rhinoObject) =>
        from channels in IO.lift(() => toSeq(rhinoObject.GetTextureChannels()))
        from held in channels.TraverseM(channel => Products.Of(() => (rhinoObject.GetTextureMapping(channel, out Transform objectTransform), objectTransform))
            .Map(mapping => new ChannelMapping(channel, mapping.Out, mapping.Value))).As()
        select held;

    public static IO<Unit> Assign(RhinoObject rhinoObject, int channel, TextureMapping mapping, Option<Transform> objectTransform = default) =>
        from accepted in IO.lift(() => Fault.Unless((mapping.MappingType is TextureMappingType.OcsMapping) == (channel == ObjectAttributes.OCSMappingChannelId), RhinoReason.Mismatched, (mapping.MappingType, channel)))
        from assigned in Products.Accepted(() => objectTransform.Match(
            Some: local => rhinoObject.SetTextureMapping(channel, mapping, local),
            None: () => rhinoObject.SetTextureMapping(channel, mapping)) is not 0)
        select assigned;

    // --- [COORDINATES]

    public static IO<Option<MeshTextureCoordinates>> Coordinates(Mesh mesh, Guid mappingId) =>
        IO.lift(() => Copied(mesh.GetCachedTextureCoordinates(mappingId)));

    public static IO<Option<MeshTextureCoordinates>> Coordinates(Mesh mesh, RhinoObject rhinoObject, Material material, Texture texture) =>
        IO.lift(() => {
            mesh.SetCachedTextureCoordinatesFromMaterial(rhinoObject, material);
            return Copied(mesh.GetCachedTextureCoordinates(rhinoObject, texture));
        });

    private static Option<MeshTextureCoordinates> Copied(CachedTextureCoordinates? cached) =>
        Optional(cached).Map(static held => new MeshTextureCoordinates(held.Dim, Conversions.Rows(held)));
}
