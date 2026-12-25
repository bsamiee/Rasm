using System.Collections.Generic;
using System.Numerics;
using System.Text.Json;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;

namespace Rasm.Imaging.Materials;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MaterialExr {
    private const string TexelAttribute = "material:texel";

    private static readonly FrozenDictionary<string, MaterialChannel> s_channels
        = MaterialListing.Current.Channels.ToFrozenDictionary(static channel => channel.Exchange, StringComparer.Ordinal);

    private static ExrChannels Layout(MaterialChannel channel) => new(toSeq(channel.Color ? "RGBA" : "XYZW").Take(channel.Lanes).Map(static lane => lane.ToString()).Strict());

    // --- [ENCODING]

    extension(MaterialMaps maps) {
        public ImageFile.Exr Exr(bool multipart = false)
            => new(maps.Planes.Map(static plane => plane.Property.Channel).Filter(channel => !maps.Planes.Exists(wider => wider.Property.Channel.Covers(channel)))
                    .Choose(channel => maps.Plane(channel.Property).Map(pixels => new ExrLayer<PixelFrame>(channel.Exchange, pixels, Layout(channel)))).Strict(),
                OutputDepth.Float32, ExrCompression.Zip, multipart) { DisplayOrigin = maps.DisplayOrigin, Fields = Map((TexelAttribute, Uniform(maps))) };
    }

    private static string Uniform(MaterialMaps maps)
        => JsonSerializer.Serialize(material_texel.Stored.Filter(channel => maps.Plane(channel.Property).IsNone)
            .ToDictionary(static channel => channel.Exchange, channel => {
                Vector4 values = maps.Uniform.Values(channel.Property);
                return Enumerable.Range(0, channel.Lanes).Select(lane => values[lane]);
            }, StringComparer.Ordinal), JsonSerializerOptions.Strict);

    // --- [DECODING]

    public static IO<MaterialMaps> Read(string path)
        => ImageFile.Exr.Open(path, static file =>
            from layers in IO.lift(() => toSeq(MaterialListing.Current.Channels).Traverse(channel => Found(channel, file.Planes)).As().Map(static found => found.Somes().Strict()))
            from uniform in IO.lift(file.Metadata.Fields.Find(TexelAttribute).Match(Some: Uniform, None: static () => material_texel.Unformed))
            from frames in file.Read(layers.Map(static layer => (layer.Plane, Layout(layer.Channel))))
            from maps in IO.lift(MaterialMaps.Of(uniform, toHashMap(layers.Zip(frames, static (layer, pixels) => (layer.Channel.Property, pixels)))))
            let display = file.Parts[0].DisplayWindow
            select maps with { DisplayOrigin = new(display.MinX, display.MinY) });

    private static Fin<Option<(MaterialChannel Channel, ExrPlane Plane)>> Found(MaterialChannel channel, Seq<ExrPlane> planes)
        => planes.Filter(plane => plane.Name == Some(channel.Exchange)).Strict() switch {
            [] => Option<(MaterialChannel Channel, ExrPlane Plane)>.None,
            [var plane] => Some((channel, plane)),
            _ => Fault.Of(ImagingReason.Repeated, channel.Exchange),
        };

    private static Fin<material_texel> Uniform(string text)
        => from values in Try.lift(() => Optional(JsonSerializer.Deserialize<Dictionary<string, float[]>>(text, JsonSerializerOptions.Strict))).Run()
               .Bind(static held => held.ToFin(Errors.ParseError(TexelAttribute))).MapFail(error => Fault.Of(ImagingReason.Malformed, text, inner: error))
           from stated in toSeq(values).Traverse(static pair => s_channels.TryGetValue(pair.Key, out MaterialChannel? channel) && channel.IsStored && pair.Value.Length == channel.Lanes
               ? Fin.Succ((channel.Property, pair.Value)) : Fault.Of(ImagingReason.Malformed, pair.Key)).As()
           select stated.Fold(material_texel.Unformed, static (texel, row) => texel.With(row.Property, row.Value));
}
