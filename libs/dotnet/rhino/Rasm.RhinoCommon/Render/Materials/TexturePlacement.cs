using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rasm.Skia.Editing.Values;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PlacementParts(Vector3d Position, Vector3d Scale, Vector3d Rotation, Vector3d Offset, Vector3d Repeat, Vector3d Turn);

public closed record TextureProjection {
    public sealed record Mapped(int Channel, TextureWrapType Wrap) : TextureProjection;

    public sealed record Boxed(UnitsNet.Length Width, UnitsNet.Length Height) : TextureProjection {
        public (UnitsNet.Length Across, UnitsNet.Length Up) Offset { get; init; }
    }

    public Step<RenderContent> Applied
        => Step.Write<RenderContent>(content => IO.lift(() => Conversions.Cast<RenderTexture>(content, content.Id)).Bind(texture => IO.lift(() => {
            const RenderContent.ChangeContexts Context = RenderContent.ChangeContexts.Ignore;
            switch (this) {
                case Mapped { Channel: var channel, Wrap: var wrap }:
                    texture.SetProjectionMode(TextureProjectionMode.MappingChannel, Context);
                    texture.SetMappingChannel(channel, Context);
                    texture.SetWrapType(wrap, Context);
                    break;
                case Boxed { Width: var width, Height: var height, Offset: var offset }:
                    texture.SetProjectionMode(TextureProjectionMode.WcsBox, Context);
                    texture.SetRepeat(new Vector3d(1d / width.Meters.ToDouble(), 1d / height.Meters.ToDouble(), 1d), Context);
                    texture.SetOffset(new Vector3d(offset.Across.Meters.ToDouble(), offset.Up.Meters.ToDouble(), 0d), Context);
                    texture.SetWrapType(TextureWrapType.Repeating, Context);
                    break;
            }
        })));
}

public sealed record TexturePlacement(int Channel, TextureMapping Mapping) {
    public Option<Transform> Local { get; init; }

    // --- [OBJECTS]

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

    public static IO<Unit> Framed(RhinoDoc doc, string label, Seq<RhinoObject> objects)
        => Commits.Commit(doc, label, objects.IterM(static found => use(() => TextureMapping.CreateOcsMapping(found.ObjectFrame()))
            .Bind(mapping => new TexturePlacement(ObjectAttributes.OCSMappingChannelId, mapping).Assign(found)).Bracket())).Map(static _ => unit);

    public static IO<Unit> Cleared(RhinoDoc doc, string label, Seq<RhinoObject> objects, int channel)
        => Commits.Commit(doc, label, objects.IterM(found => IO.lift(() => ignore(found.SetTextureMapping(channel, tm: null))))).Map(static _ => unit);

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
            return local.TryGetInverse(out Transform points)
                ? Calls.Each(samples, Fin<(Point3d Texture, int Side)> (sample, index) =>
                    Mapping.Evaluate(sample.Point, sample.Normal, out Point3d texture, points, normals) switch {
                        0 => Fault.Of(RhinoReason.Declined, sample.Point, index),
                        var side => (texture, side),
                    })
                : Fault.Of(RhinoReason.Declined, local);
        });

    // --- [COORDINATES]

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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ColorRampGradients {
    extension(ColorRamp) {
        public static Fin<ColorRamp> Of(ColorGradient gradient)
            => toSeq(gradient.GetColorStops())
                .Traverse(static stop => Fraction.Validated((float)stop.Position)
                    .Map(at => new Skia.Media.Stop(new Skia.Media.ColorValue.Fixed(RhinoTheme.ToUnicolour(stop.Color)), at)))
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
