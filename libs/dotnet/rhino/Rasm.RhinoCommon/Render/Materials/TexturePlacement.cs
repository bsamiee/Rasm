using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rasm.UI.Editing.Values;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PlacementParts(Vector3d Position, Vector3d Scale, Vector3d Rotation, Vector3d Offset, Vector3d Repeat, Vector3d Turn);

public closed record TextureCoordinates {
    public sealed record Flat(Seq<Point2d> Values) : TextureCoordinates;

    public sealed record Volume(Seq<Point3d> Values) : TextureCoordinates;

    public sealed record None : TextureCoordinates;

    internal static Fin<TextureCoordinates> Copied(CachedTextureCoordinates? cached)
        => Optional(cached).Match(
            Some: static held => held.Dim switch {
                2 => Fin.Succ<TextureCoordinates>(new Flat(toSeq(held).Map(static point => new Point2d(point.X, point.Y)).Strict())),
                3 => new Volume(toSeq(held).Strict()),
                var dim => Fault.Of(RhinoReason.Unsupported, (nameof(held.Dim), dim)),
            },
            None: static () => new None());
}

public sealed record TexturePlacement(int Channel, TextureMapping Mapping) {
    public Option<Transform> Local { get; init; }

    // --- [OBJECTS]

    public static IO<Seq<TexturePlacement>> Read(RhinoObject rhinoObject)
        => IO.lift(() => toSeq(rhinoObject.GetTextureChannels())).Bind(channels => channels.MapM(channel =>
            Scopes.Acquired(Calls.Of(() => (rhinoObject.GetTextureMapping(channel, out Transform local), local)), static read => IO.lift(read.Value.Dispose))
                .Map(read => new TexturePlacement(channel, read.Value) { Local = Some(read.Out) })));

    public IO<Unit> Assign(RhinoObject rhinoObject)
        => IO.lift(() => Fault.Unless((Mapping.MappingType is TextureMappingType.OcsMapping) == (Channel == ObjectAttributes.OCSMappingChannelId),
            RhinoReason.Mismatched, (Mapping.MappingType, Channel)))
            .Bind(_ => Calls.Accepted(() => Local.Match(
                Some: local => rhinoObject.SetTextureMapping(Channel, Mapping, local),
                None: () => rhinoObject.SetTextureMapping(Channel, Mapping)) is not 0));

    // --- [PARTS]

    public IO<PlacementParts> Parts
        => IO.lift(() => {
            Mapping.Decompose(
                Local.IfNone(Transform.Identity), out Vector3d position, out Vector3d scale, out Vector3d rotation, out Vector3d offset, out Vector3d repeat, out Vector3d turn);
            return new PlacementParts(position, scale, rotation, offset, repeat, turn);
        });

    public IO<Seq<(Point3d Texture, int Side)>> Evaluate(Seq<(Point3d Point, Vector3d Normal)> samples)
        => from local in Local.Traverse(static local => Calls.Accepted(() => (local.TryGetInverse(out Transform points), (Points: points, Normals: local.Transpose())))).As()
           let evaluate = local.Match<Func<Point3d, Vector3d, (int Side, Point3d Texture)>>(
               Some: held => (point, normal) => (Mapping.Evaluate(point, normal, out Point3d texture, held.Points, held.Normals), texture),
               None: () => (point, normal) => (Mapping.Evaluate(point, normal, out Point3d texture), texture))
           from evaluated in IO.lift(() => Calls.Each(samples, Fin<(Point3d Texture, int Side)> (sample, index) =>
               evaluate(sample.Point, sample.Normal) is { Side: not 0 } hit ? (hit.Texture, hit.Side) : Fault.Of(RhinoReason.Declined, sample.Point, index)))
           select evaluated;

    // --- [COORDINATES]

    public IO<TextureCoordinates> Coordinates(Mesh mesh)
        => IO.lift(() => {
            Transform local = Local.IfNone(Transform.Identity);
            mesh.SetCachedTextureCoordinates(Mapping, ref local);
            return TextureCoordinates.Copied(mesh.GetCachedTextureCoordinates(Mapping.Id));
        });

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
                    ColorRamp.Stepped => stops
                        .Zip(stops.Tail.Map(static stop => stop.Position).Add(1d), static (stop, until) => Seq(stop, new ColorStop(stop.Color, until)))
                        .Flatten(),
                    ColorRamp.Smooth or ColorRamp.Mapped => stops,
                })
                .Bind(stops => IO.lift(() => gradient.SetColorStops(stops)));
    }
}
