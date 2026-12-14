using System.Runtime.CompilerServices;
using Rasm.Traversals;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Content;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MappingFrame(Plane Plane, Interval Dx, Interval Dy, Interval Dz, bool Capped);

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None, ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record MappingPrimitive {
    public static IO<Option<MappingPrimitive>> Of(TextureMapping mapping)
        => IO.lift(() => mapping.MappingType).Bind(kind => kind switch {
            TextureMappingType.PlaneMapping or TextureMappingType.OcsMapping => Read(() =>
                (mapping.TryGetMappingPlane(out Plane plane, out Interval dx, out Interval dy, out Interval dz, out bool capped), new Planar(new(plane, dx, dy, dz, capped)))),
            TextureMappingType.BoxMapping => Read(() =>
                (mapping.TryGetMappingBox(out Plane plane, out Interval dx, out Interval dy, out Interval dz, out bool capped), new Boxed(new(plane, dx, dy, dz, capped)))),
            TextureMappingType.CylinderMapping => Read(() => (mapping.TryGetMappingCylinder(out Cylinder cylinder, out bool capped), new Cylindrical(cylinder, capped))),
            TextureMappingType.SphereMapping => Read(() => (mapping.TryGetMappingSphere(out Sphere sphere), new Spherical(sphere))),
            TextureMappingType.MeshMappingPrimitive => Read(() => (mapping.TryGetMappingMesh(out Mesh mesh), new CustomMesh(mesh))),
            TextureMappingType.None or TextureMappingType.SurfaceParameters or TextureMappingType.SurfaceMappingPrimitive
                or TextureMappingType.BrepMappingPrimitive or TextureMappingType.FalseColors
                or TextureMappingType.WcsProjection or TextureMappingType.WcsBoxProjection => IO.pure(Option<MappingPrimitive>.None),
        });

    public IO<ChannelMapping> On(int channel)
        => Products.Of(() => Switch(
                channel == ObjectAttributes.OCSMappingChannelId,
                planar: static (ocs, held) => ocs
                    ? TextureMapping.CreateOcsMapping(held.Frame.Plane)
                    : TextureMapping.CreatePlaneMapping(held.Frame.Plane, held.Frame.Dx, held.Frame.Dy, held.Frame.Dz, held.Frame.Capped),
                boxed: static (ocs, held) => ocs
                    ? TextureMapping.CreateOcsMapping(held.Frame.Plane)
                    : TextureMapping.CreateBoxMapping(held.Frame.Plane, held.Frame.Dx, held.Frame.Dy, held.Frame.Dz, held.Frame.Capped),
                cylindrical: static (_, held) => TextureMapping.CreateCylinderMapping(held.Cylinder, held.Capped),
                spherical: static (_, held) => TextureMapping.CreateSphereMapping(held.Sphere),
                customMesh: static (_, held) => TextureMapping.CreateCustomMeshMapping(held.Mesh)))
            .Map(mapping => new ChannelMapping(channel, mapping));

    private static IO<Option<MappingPrimitive>> Read<T>(Func<(bool Accepted, T Primitive)> host, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : MappingPrimitive
        => Products.Accepted(host, member, line).Map(static primitive => Some<MappingPrimitive>(primitive));

    public sealed record Planar(MappingFrame Frame) : MappingPrimitive;

    public sealed record Boxed(MappingFrame Frame) : MappingPrimitive;

    public sealed record Cylindrical(Cylinder Cylinder, bool Capped) : MappingPrimitive;

    public sealed record Spherical(Sphere Sphere) : MappingPrimitive;

    public sealed record CustomMesh(Mesh Mesh) : MappingPrimitive;
}

public sealed record ChannelMapping(int Channel, TextureMapping Mapping) {
    public Option<Transform> Local { get; init; }

    // --- [OBJECTS]

    public static IO<Seq<ChannelMapping>> Of(RhinoObject rhinoObject)
        => IO.lift(() => toSeq(rhinoObject.GetTextureChannels())).Bind(channels => channels.MapM(channel => Products.Of(() => (rhinoObject.GetTextureMapping(channel, out Transform local), local))
            .Map(read => new ChannelMapping(channel, read.Value) { Local = Some(read.Out) })));

    public IO<Unit> Assign(RhinoObject rhinoObject)
        => IO.lift(() => Fault.Unless((Mapping.MappingType is TextureMappingType.OcsMapping) == (Channel == ObjectAttributes.OCSMappingChannelId), RhinoReason.Mismatched, (Mapping.MappingType, Channel))).Bind(_ => Products.Accepted(() => Local.Match(
            Some: local => rhinoObject.SetTextureMapping(Channel, Mapping, local),
            None: () => rhinoObject.SetTextureMapping(Channel, Mapping)) is not 0));

    // --- [COORDINATES]

    public IO<Seq<(Point3d Texture, int Side)>> Evaluate(Seq<(Point3d Point, Vector3d Normal)> samples)
        => from local in Local.Traverse(static local => Products.Accepted(() => (local.TryGetInverse(out Transform points), (Points: points, Normals: local.Transpose())))).As()
           let evaluate = local.Match<Func<Point3d, Vector3d, (int Side, Point3d Texture)>>(
               Some: held => (point, normal) => (Mapping.Evaluate(point, normal, out Point3d texture, held.Points, held.Normals), texture),
               None: () => (point, normal) => (Mapping.Evaluate(point, normal, out Point3d texture), texture))
           from evaluated in IO.lift(() => Products.Each(samples, Fin<(Point3d Texture, int Side)> (sample, index) =>
               evaluate(sample.Point, sample.Normal) is { Side: not 0 } hit ? (hit.Texture, hit.Side) : Fault.Of(RhinoReason.Declined, sample.Point, index)))
           select evaluated;

    public IO<Option<Either<Seq<Point2d>, Seq<Point3d>>>> Coordinates(Mesh mesh) => IO.lift(() => Copied(mesh.GetCachedTextureCoordinates(Mapping.Id)));

    public static IO<Option<Either<Seq<Point2d>, Seq<Point3d>>>> Coordinates(Mesh mesh, RhinoObject rhinoObject, Material material, Texture texture)
        => IO.lift(() => {
            mesh.SetCachedTextureCoordinatesFromMaterial(rhinoObject, material);
            return Copied(mesh.GetCachedTextureCoordinates(rhinoObject, texture));
        });

    private static Fin<Option<Either<Seq<Point2d>, Seq<Point3d>>>> Copied(CachedTextureCoordinates? cached)
        => Optional(cached).Traverse(static held => Fault.Unless(held.Dim is 2 or 3, RhinoReason.Unsupported, held.Dim).Map(Either<Seq<Point2d>, Seq<Point3d>> (_) => Conversions.Rows(held) switch {
            var points when held.Dim is 2 => points.Map(static point => new Point2d(point.X, point.Y)),
            var points => points,
        })).As();
}
