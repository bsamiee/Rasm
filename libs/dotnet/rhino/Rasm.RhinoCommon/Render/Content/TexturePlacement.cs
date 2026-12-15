using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rasm.UI.Editing.Values;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Content;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MappingFrame(Plane Plane, Interval Dx, Interval Dy, Interval Dz, bool Capped);

public sealed record PlacementParts(Vector3d Position, Vector3d Scale, Vector3d Rotation, Vector3d Offset, Vector3d Repeat, Vector3d Turn);

public closed record TextureShape {
    public sealed record Surface : TextureShape;

    public sealed record Planar(MappingFrame Frame) : TextureShape;

    public sealed record Box(MappingFrame Frame) : TextureShape;

    public sealed record Cylinder(Rhino.Geometry.Cylinder Value, bool Capped) : TextureShape;

    public sealed record Sphere(Rhino.Geometry.Sphere Value) : TextureShape;

    public sealed record Mesh(Rhino.Geometry.Mesh Value) : TextureShape;

    public sealed record Coordinates(Plane Frame) : TextureShape;

    public sealed record Stored(TextureMapping Mapping) : TextureShape;

    public static IO<TextureShape> Of(TextureMapping mapping)
        => IO.lift(() => mapping.MappingType).Bind(kind => kind switch {
            TextureMappingType.PlaneMapping => Products.Accepted<TextureShape>(() => (
                mapping.TryGetMappingPlane(out Plane plane, out Interval dx, out Interval dy, out Interval dz, out bool capped),
                new Planar(new MappingFrame(plane, dx, dy, dz, capped)))),
            TextureMappingType.BoxMapping => Products.Accepted<TextureShape>(() => (
                mapping.TryGetMappingBox(out Plane plane, out Interval dx, out Interval dy, out Interval dz, out bool capped),
                new Box(new MappingFrame(plane, dx, dy, dz, capped)))),
            TextureMappingType.CylinderMapping => Products.Accepted<TextureShape>(() => (
                mapping.TryGetMappingCylinder(out Rhino.Geometry.Cylinder cylinder, out bool capped), new Cylinder(cylinder, capped))),
            TextureMappingType.SphereMapping => Products.Accepted<TextureShape>(() => (mapping.TryGetMappingSphere(out Rhino.Geometry.Sphere sphere), new Sphere(sphere))),
            TextureMappingType.MeshMappingPrimitive => Products.Accepted<TextureShape>(() => (mapping.TryGetMappingMesh(out Rhino.Geometry.Mesh mesh), new Mesh(mesh))),
            TextureMappingType.OcsMapping => Products.Accepted<TextureShape>(() => (
                mapping.TryGetMappingPlane(out Plane plane, out Interval _, out Interval _, out Interval _, out bool _), new Coordinates(plane))),
            TextureMappingType.SurfaceParameters => IO.pure<TextureShape>(new Surface()),
            TextureMappingType.None or TextureMappingType.SurfaceMappingPrimitive or TextureMappingType.BrepMappingPrimitive or TextureMappingType.FalseColors
                or TextureMappingType.WcsProjection or TextureMappingType.WcsBoxProjection => IO.pure<TextureShape>(new Stored(mapping)),
        });

    internal IO<TextureMapping> Mapping
        => this switch {
            Stored { Mapping: var held } => IO.pure(held),
            Surface => Made(TextureMapping.CreateSurfaceParameterMapping),
            Planar { Frame: var frame } => Made(() => TextureMapping.CreatePlaneMapping(frame.Plane, frame.Dx, frame.Dy, frame.Dz, frame.Capped)),
            Box { Frame: var frame } => Made(() => TextureMapping.CreateBoxMapping(frame.Plane, frame.Dx, frame.Dy, frame.Dz, frame.Capped)),
            Cylinder { Value: var cylinder, Capped: var capped } => Made(() => TextureMapping.CreateCylinderMapping(cylinder, capped)),
            Sphere { Value: var sphere } => Made(() => TextureMapping.CreateSphereMapping(sphere)),
            Mesh { Value: var mesh } => Made(() => TextureMapping.CreateCustomMeshMapping(mesh)),
            Coordinates { Frame: var plane } => Made(() => TextureMapping.CreateOcsMapping(plane)),
        };

    private static IO<TextureMapping> Made(Func<TextureMapping?> create) => Products.Acquired(Products.Of(create));
}

public closed record TextureCoordinates {
    public sealed record Flat(Seq<Point2d> Values) : TextureCoordinates;

    public sealed record Volume(Seq<Point3d> Values) : TextureCoordinates;

    public sealed record None : TextureCoordinates;

    internal static Fin<TextureCoordinates> Copied(CachedTextureCoordinates? cached)
        => Optional(cached).Match(
            Some: static held => held.Dim switch {
                2 => Fin.Succ<TextureCoordinates>(new Flat(toSeq(held).Map(static point => new Point2d(point.X, point.Y)).Strict())),
                3 => Fin.Succ<TextureCoordinates>(new Volume(toSeq(held).Strict())),
                var dim => Fault.Of(RhinoReason.Unsupported, (nameof(held.Dim), dim)),
            },
            None: static () => Fin.Succ<TextureCoordinates>(new None()));
}

public sealed record TexturePlacement(int Channel, TextureShape Shape) {
    public Option<Transform> Local { get; init; }

    // --- [OBJECTS]

    public static IO<Seq<TexturePlacement>> Read(RhinoObject rhinoObject)
        => IO.lift(() => toSeq(rhinoObject.GetTextureChannels())).Bind(channels => channels.MapM(channel =>
            from read in Products.Of(() => (rhinoObject.GetTextureMapping(channel, out Transform local), local))
            from shape in TextureShape.Of(read.Value)
            from released in shape switch {
                TextureShape.Stored => unitIO,
                TextureShape.Surface or TextureShape.Planar or TextureShape.Box or TextureShape.Cylinder or TextureShape.Sphere or TextureShape.Mesh or TextureShape.Coordinates =>
                    IO.lift(read.Value.Dispose),
            }
            select new TexturePlacement(channel, shape) { Local = Some(read.Out) }));

    public IO<Unit> Assign(RhinoObject rhinoObject)
        => (from mapping in Shape.Mapping
            from placed in IO.lift(() => Fault.Unless(
                (mapping.MappingType is TextureMappingType.OcsMapping) == (Channel == ObjectAttributes.OCSMappingChannelId), RhinoReason.Mismatched, (mapping.MappingType, Channel)))
            from assigned in Products.Accepted(() => Local.Match(
                Some: local => rhinoObject.SetTextureMapping(Channel, mapping, local),
                None: () => rhinoObject.SetTextureMapping(Channel, mapping)) is not 0)
            select unit).Bracket();

    // --- [PARTS]

    public IO<PlacementParts> Parts
        => Shape.Mapping.Bind(mapping => IO.lift(() => {
            mapping.Decompose(Local.IfNone(Transform.Identity), out Vector3d position, out Vector3d scale, out Vector3d rotation, out Vector3d offset, out Vector3d repeat, out Vector3d turn);
            return new PlacementParts(position, scale, rotation, offset, repeat, turn);
        })).Bracket();

    public IO<Seq<(Point3d Texture, int Side)>> Evaluate(Seq<(Point3d Point, Vector3d Normal)> samples)
        => (from mapping in Shape.Mapping
            from local in Local.Traverse(static local => Products.Accepted(() => (local.TryGetInverse(out Transform points), (Points: points, Normals: local.Transpose())))).As()
            let evaluate = local.Match<Func<Point3d, Vector3d, (int Side, Point3d Texture)>>(
                Some: held => (point, normal) => (mapping.Evaluate(point, normal, out Point3d texture, held.Points, held.Normals), texture),
                None: () => (point, normal) => (mapping.Evaluate(point, normal, out Point3d texture), texture))
            from evaluated in IO.lift(() => Products.Each(samples, Fin<(Point3d Texture, int Side)> (sample, index) =>
                evaluate(sample.Point, sample.Normal) is { Side: not 0 } hit ? (hit.Texture, hit.Side) : Fault.Of(RhinoReason.Declined, sample.Point, index)))
            select evaluated).Bracket();

    // --- [COORDINATES]

    public IO<TextureCoordinates> Coordinates(Mesh mesh)
        => (from mapping in Shape.Mapping
            from missing in IO.lift(() => mesh.GetCachedTextureCoordinates(mapping.Id) is null)
            from cached in when(missing, IO.lift(() => {
                Transform local = Local.IfNone(Transform.Identity);
                mesh.SetCachedTextureCoordinates(mapping, ref local);
            })).As()
            from coordinates in IO.lift(() => TextureCoordinates.Copied(mesh.GetCachedTextureCoordinates(mapping.Id)))
            select coordinates).Bracket();

    public static IO<TextureCoordinates> Coordinates(Mesh mesh, RhinoObject rhinoObject, Material material, Texture texture)
        => IO.lift(() => mesh.SetCachedTextureCoordinatesFromMaterial(rhinoObject, material))
            .Bind(_ => IO.lift(() => TextureCoordinates.Copied(mesh.GetCachedTextureCoordinates(rhinoObject, texture))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ColorRampGradients {
    extension(ColorRamp) {
        public static Fin<ColorRamp> Of(ColorGradient gradient)
            => toSeq(gradient.GetColorStops())
                .Traverse(static stop => Fraction.Validated((float)stop.Position)
                    .Map(at => new Rasm.UI.Media.Stop(new Rasm.UI.Media.ColorValue.Fixed(RhinoTheme.ToUnicolour(stop.Color)), at)))
                .As()
                .Bind(static stops => Fault.Unless(!stops.IsEmpty, RhinoReason.Missing, nameof(ColorGradient.GetColorStops))
                    .Map(ColorRamp (_) => new ColorRamp.Smooth(stops) { Space = Wacton.Unicolour.ColourSpace.Rgb }));
    }

    extension(ColorRamp ramp) {
        public IO<Unit> Write(ColorGradient gradient)
            => IO.lift(() => ramp.Stops
                    .Traverse(static stop => stop.Color.Literal.Map(color => new ColorStop(RhinoTheme.ToColor(color), (float)stop.At)))
                    .As()
                    .ToFin(Fault.Of(RhinoReason.Unsupported, ramp)))
                .Map(stops => ramp switch {
                    ColorRamp.Stepped => stops.Zip(stops.Tail.Map(static stop => stop.Position).Add(1d), static (stop, until) => Seq(stop, new ColorStop(stop.Color, until))).Flatten(),
                    ColorRamp.Smooth or ColorRamp.Mapped => stops,
                })
                .Bind(stops => IO.lift(() => gradient.SetColorStops(stops)));
    }
}
