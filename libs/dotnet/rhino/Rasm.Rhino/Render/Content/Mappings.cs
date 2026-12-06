using System.Runtime.CompilerServices;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.Rhino.Render.Content;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record MappingPrimitive {
    public static IO<Option<MappingPrimitive>> Of(TextureMapping mapping) =>
        IO.lift(() => mapping.MappingType).Bind(kind => kind switch {
            TextureMappingType.PlaneMapping or TextureMappingType.OcsMapping => Read(() =>
                (mapping.TryGetMappingPlane(out Plane plane, out Interval dx, out Interval dy, out Interval dz, out bool capped), new Framed(plane, dx, dy, dz, capped, Box: false))),
            TextureMappingType.BoxMapping => Read(() =>
                (mapping.TryGetMappingBox(out Plane plane, out Interval dx, out Interval dy, out Interval dz, out bool capped), new Framed(plane, dx, dy, dz, capped, Box: true))),
            TextureMappingType.CylinderMapping => Read(() => (mapping.TryGetMappingCylinder(out Cylinder cylinder, out bool capped), new Cylindrical(cylinder, capped))),
            TextureMappingType.SphereMapping => Read(() => (mapping.TryGetMappingSphere(out Sphere sphere), new Spherical(sphere))),
            TextureMappingType.MeshMappingPrimitive => Read(() => (mapping.TryGetMappingMesh(out Mesh mesh), new CustomMesh(mesh))),
            TextureMappingType.None or TextureMappingType.SurfaceParameters or TextureMappingType.SurfaceMappingPrimitive
                or TextureMappingType.BrepMappingPrimitive or TextureMappingType.FalseColors
                or TextureMappingType.WcsProjection or TextureMappingType.WcsBoxProjection => IO.pure(Option<MappingPrimitive>.None),
        });

    public IO<ChannelMapping> On(int channel) =>
        Products.Of(() => Switch(
                channel == ObjectAttributes.OCSMappingChannelId,
                framed: static (ocs, held) => ocs ? TextureMapping.CreateOcsMapping(held.Plane)
                    : held.Box ? TextureMapping.CreateBoxMapping(held.Plane, held.Dx, held.Dy, held.Dz, held.Capped)
                    : TextureMapping.CreatePlaneMapping(held.Plane, held.Dx, held.Dy, held.Dz, held.Capped),
                cylindrical: static (_, held) => TextureMapping.CreateCylinderMapping(held.Cylinder, held.Capped),
                spherical: static (_, held) => TextureMapping.CreateSphereMapping(held.Sphere),
                customMesh: static (_, held) => TextureMapping.CreateCustomMeshMapping(held.Mesh)))
            .Map(mapping => new ChannelMapping(channel, mapping));

    private static IO<Option<MappingPrimitive>> Read<T>(Func<(bool Accepted, T Primitive)> host, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : MappingPrimitive =>
        Products.Accepted(host, member, line).Map(static primitive => Some<MappingPrimitive>(primitive));

    public sealed record Framed(Plane Plane, Interval Dx, Interval Dy, Interval Dz, bool Capped, bool Box) : MappingPrimitive;

    public sealed record Cylindrical(Cylinder Cylinder, bool Capped) : MappingPrimitive;

    public sealed record Spherical(Sphere Sphere) : MappingPrimitive;

    public sealed record CustomMesh(Mesh Mesh) : MappingPrimitive;
}

public sealed record ChannelMapping(int Channel, TextureMapping Mapping) {
    public Option<Transform> Local { get; init; }

    // --- [OBJECTS]

    public static IO<Seq<ChannelMapping>> Of(RhinoObject rhinoObject) =>
        from channels in IO.lift(() => toSeq(rhinoObject.GetTextureChannels()))
        from held in channels.TraverseM(channel => Products.Of(() => (rhinoObject.GetTextureMapping(channel, out Transform local), local))
            .Map(read => new ChannelMapping(channel, read.Value) { Local = Some(read.Out) })).As()
        select held;

    public IO<Unit> Assign(RhinoObject rhinoObject) =>
        from accepted in IO.lift(() => Fault.Unless((Mapping.MappingType is TextureMappingType.OcsMapping) == (Channel == ObjectAttributes.OCSMappingChannelId), RhinoReason.Mismatched, (Mapping.MappingType, Channel)))
        from assigned in Products.Accepted(() => Local.Match(
            Some: local => rhinoObject.SetTextureMapping(Channel, Mapping, local),
            None: () => rhinoObject.SetTextureMapping(Channel, Mapping)) is not 0)
        select assigned;

    // --- [COORDINATES]

    public IO<Seq<(Point3d Texture, int Side)>> Evaluate(Seq<(Point3d Point, Vector3d Normal)> samples) =>
        from inverse in Products.Accepted(() => (Local.IfNone(Transform.Identity).TryGetInverse(out Transform points), points))
        let normals = Local.IfNone(Transform.Identity).Transpose()
        from result in IO.lift(Products.Each(samples, (sample, index) => Mapping.Evaluate(sample.Point, sample.Normal, out Point3d texture, inverse, normals) switch {
            var side => Fault.Unless(side is not 0, RhinoReason.Declined, sample.Point, index).Map(_ => (Texture: texture, Side: side)),
        }))
        select result;

    public IO<Option<Either<Seq<Point2d>, Seq<Point3d>>>> Coordinates(Mesh mesh) => IO.lift(() => Copied(mesh.GetCachedTextureCoordinates(Mapping.Id)));

    public static IO<Option<Either<Seq<Point2d>, Seq<Point3d>>>> Coordinates(Mesh mesh, RhinoObject rhinoObject, Material material, Texture texture) =>
        IO.lift(() => {
            mesh.SetCachedTextureCoordinatesFromMaterial(rhinoObject, material);
            return Copied(mesh.GetCachedTextureCoordinates(rhinoObject, texture));
        });

    private static Fin<Option<Either<Seq<Point2d>, Seq<Point3d>>>> Copied(CachedTextureCoordinates? cached) =>
        Optional(cached).Traverse(static held => Fault.Unless(held.Dim is 2 or 3, RhinoReason.Unsupported, held.Dim).Map(_ => Conversions.Rows(held) switch {
            var points when held.Dim is 2 => (Either<Seq<Point2d>, Seq<Point3d>>)new Either<Seq<Point2d>, Seq<Point3d>>.Left(points.Map(static point => new Point2d(point.X, point.Y))),
            var points => new Either<Seq<Point2d>, Seq<Point3d>>.Right(points),
        })).As();
}
