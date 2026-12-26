using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Traversals;
using TinyEXR;

namespace Rasm.Imaging.Materials;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MaterialExr {
    internal const string TexelAttribute = "material:texel";
    private const string ComponentsAttribute = "material:components";
    private const string PitchAttribute = "material:texel-meters";
    private const string PropertiesAttribute = "material:properties";
    private const string AcrossAttribute = "material:uaddressmode";
    private const string DownAttribute = "material:vaddressmode";
    private const string UvAttribute = "material:texcoord";
    private static readonly Lazy<string> s_properties = new(static () => {
        using JsonDocument listing = JsonDocument.Parse(MaterialListing.Source);
        return listing.RootElement.GetProperty("channels").GetRawText();
    });

    private static ExrChannels Layout(MaterialChannel channel) => new(toSeq(channel.Color ? "RGBA" : "XYZW").Take(channel.Lanes).Map(static lane => lane.ToString()).Strict());

    // --- [ENCODING]

    internal static Map<string, string> Fields(MaterialMaps maps, Seq<MaterialChannel> constants, Seq<(TextureLane Lane, float Value)> components)
        => Placed(maps.Fields.AddOrUpdateRange(Fields(maps.Pitch, maps.Uniform, constants, components).ToSeq()), maps.Edges, maps.UvMap);

    internal static Map<string, string> Placed(Map<string, string> fields, (WrapMode Across, WrapMode Down) edges, Option<string> uvMap)
        => uvMap.Fold(fields.AddOrUpdate(AcrossAttribute, edges.Across.Key).AddOrUpdate(DownAttribute, edges.Down.Key),
            static (held, uv) => held.AddOrUpdate(UvAttribute, uv));

    private static Map<string, string> Fields(UnitsNet.Length pitch, material_texel uniform, Seq<MaterialChannel> constants, Seq<(TextureLane Lane, float Value)> components) {
        string texel = JsonSerializer.Serialize(constants.ToDictionary(static channel => channel.Exchange,
            channel => MaterialTexels.At(ref uniform, channel).ToArray(), StringComparer.Ordinal), JsonSerializerOptions.Strict);
        Map<string, string> fields = Map((PitchAttribute, ((double)pitch.Meters).ToString("R", CultureInfo.InvariantCulture)), (TexelAttribute, texel));
        return components.IsEmpty ? fields : fields.Add(ComponentsAttribute, JsonSerializer.Serialize(
            components.ToDictionary(static row => row.Lane.ToValue(), static row => row.Value, StringComparer.Ordinal), JsonSerializerOptions.Strict));
    }

    extension(MaterialMaps maps) {
        public ImageFile.Exr Exr(bool multipart = false)
            => new(toSeq(maps.Planes).Map(static plane => new ExrLayer<PixelFrame>(plane.Channel.Exchange, plane.Pixels, Layout(plane.Channel))).Strict(),
                OutputDepth.Float32, ExrCompression.Zip, multipart) {
                DisplayOrigin = maps.DisplayOrigin,
                Fields = Fields(maps, maps.Constants.Filter(channel => maps.Plane(channel.Property).IsNone), maps.Components).AddOrUpdate(PropertiesAttribute, s_properties.Value),
            };
    }

    public static IO<Unit> Write(Stream stream, PixelExtent extent, UnitsNet.Length span, MaterialValues constants, Seq<material_property> properties,
        Func<Func<material_property, Func<ReadOnlySpan2D<float>>, IO<Unit>>, IO<Unit>> produce, Option<(WrapMode Across, WrapMode Down)> edges = default) {
        Box2i window = ExrHeader.Window(default, extent, default);
        Seq<(material_property Property, Header Header, Seq<Channel> Channels)> parts = properties.Map((property, index) => {
            MaterialChannel channel = property.Channel;
            Seq<Channel> channels = Layout(channel).Names.Map(name => new Channel($"{channel.Exchange}.{name}", PixelType.Float)).Strict();
            FileMetadata metadata = index switch {
                0 => FileMetadata.Empty with {
                    Fields = Placed(Fields(span / extent.Width, constants.Texel,
                    constants.Properties.Filter(held => !properties.Exists(layer => layer == held || layer.Channel.Covers(held.Channel))).Map(static held => held.Channel),
                    constants.Omitted(properties)), edges.IfNone((WrapMode.Periodic, WrapMode.Periodic)), None).Add(PropertiesAttribute, s_properties.Value)
                },
                _ => FileMetadata.Empty,
            };
            return (property, ExrHeader.Describe(channels, Compression.ZIP, window, window, channel.Exchange, None, colored: false, metadata), channels);
        }).Strict();
        FrozenDictionary<material_property, int> indices = parts.Map(static (part, index) => (part.Property, index)).ToFrozenDictionary(static row => row.Property, static row => row.index);
        return ExrOutput.Write(stream, multipart: true, parts.Map(static part => part.Header), writer => produce((property, samples) =>
            ExrOutput.Store(writer, [indices[property]], (part, region, buffers) => {
                int rows = (int)region.Height;
                int width = extent.Width;
                using MemoryOwner<float> lane = MemoryOwner<float>.Allocate(width * rows);
                parts[part].Channels.AsIterable().Iter((channel, component) => {
                    ReadOnlySpan2D<float> source = samples();
                    int stride = source.Width / width;
                    for (int row = 0; row < rows; row++)
                        source.GetRowSpan(region.MinY + row).AsSpan2D(width, stride).GetColumn(component).CopyTo(lane.Span.Slice(row * width, width));
                    buffers.Add(new ChannelBuffer(channel.Name, channel.PixelType, MemoryMarshal.AsBytes(lane.Span)));
                });
            })));
    }

    // --- [DECODING]

    internal sealed record Description(MaterialValues Values, Option<UnitsNet.Length> Pitch, WrapMode Across, WrapMode Down, Option<string> UvMap, Map<string, string> Fields) {
        internal MaterialMaps Applied(MaterialMaps maps, Option<UnitsNet.Length> width)
            => maps with { Span = width.IfNone(() => Pitch.IfNone(UnitsNet.Length.Zero) * maps.Extent.Width), Edges = (Across, Down), UvMap = UvMap, Fields = Fields };
    }

    internal static Fin<Description> Read(Map<string, string> fields)
        => from uniform in fields.Find(TexelAttribute).Match(Some: Uniform, None: static () => MaterialValues.Empty)
           from values in fields.Find(ComponentsAttribute).Match(Some: text => Components(text, uniform), None: () => uniform)
           from pitch in fields.Find(PitchAttribute).Traverse(static text =>
               double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out double meters) && meters is >= 0d and < double.PositiveInfinity
                   ? Fin.Succ(UnitsNet.Length.FromMeters(meters)) : Fault.Of(ImagingReason.Malformed, (PitchAttribute, text))).As()
           from across in fields.Find(AcrossAttribute).Traverse(Address).As()
           from down in fields.Find(DownAttribute).Traverse(Address).As()
           select new Description(values, pitch, across.IfNone(WrapMode.Periodic), down.IfNone(WrapMode.Periodic), fields.Find(UvAttribute),
               fields.Filter(static (key, _) => key is not (TexelAttribute or PropertiesAttribute or ComponentsAttribute or PitchAttribute or AcrossAttribute or DownAttribute or UvAttribute)));

    internal static Fin<WrapMode> Address(string text)
        => WrapMode.TryGet(text is "constant" ? WrapMode.Black.Key : text, out WrapMode? mode) ? mode : Fault.Of(ImagingReason.Unsupported, text);

    private static Fin<MaterialValues> Components(string text, MaterialValues uniform)
        => Try.lift(() => JsonSerializer.Deserialize<Dictionary<string, float>>(text, JsonSerializerOptions.Strict)
               ?? throw new JsonException(ComponentsAttribute)).Run().MapFail(error => Fault.Of(ImagingReason.Malformed, text, inner: error))
           .Bind(components => toSeq(components).FoldM(uniform, static (state, row) => TextureLane.Of(row.Key).Bind(lane =>
               Fault.Unless(!lane.Channel.Derived && !lane.Inverted, ImagingReason.Malformed, row.Key).Map(_ => state.With(lane.Channel, lane.Index, row.Value)))).As());

    public static IO<MaterialMaps> Read(string path, Option<UnitsNet.Length> width = default)
        => ImageFile.Exr.Open(path, file => Read(file, width));

    internal static IO<Option<MaterialMaps>> Detected(string path, Option<UnitsNet.Length> width)
        => ImageFile.Exr.Open(path, file => file.Metadata.Fields.Keys.Any(static key => key is TexelAttribute or PropertiesAttribute or ComponentsAttribute or PitchAttribute)
            ? Read(file, width).Map(Some) : IO.pure(Option<MaterialMaps>.None));

    private static IO<MaterialMaps> Read(ExrSource file, Option<UnitsNet.Length> width)
        => from layers in IO.lift(() => toSeq(MaterialListing.Current.Channels).Traverse(channel => Found(channel, file.Planes)).As().Map(static found => found.Somes().Strict()))
           from origin in IO.lift(Origin(layers.Map(static layer => layer.Plane)))
           from metadata in IO.lift(Read(file.Metadata.Fields))
           from decoded in layers.AsEnumerable().GroupBy(static layer => layer.Plane.Part)
               .FoldM((metadata.Values, Planes: Seq<(material_property Property, PixelFrame Pixels)>()), (held, part) =>
                   file.Read(toSeq(part).Map(static layer => (layer.Plane, Layout(layer.Channel)))).Map(frames =>
                       toSeq(part.Zip(frames, static (layer, pixels) => (layer.Channel.Property, pixels))).Fold(held, MaterialMaps.Collected)))
           from maps in IO.lift(MaterialMaps.Of(decoded.Values, toHashMap(decoded.Planes)))
           select metadata.Applied(maps, width) with { DisplayOrigin = origin };

    private static Fin<Option<(MaterialChannel Channel, ExrPlane Plane)>> Found(MaterialChannel channel, Seq<ExrPlane> planes)
        => planes.Filter(plane => plane.Name == Some(channel.Exchange)).Strict() switch {
            [] => Option<(MaterialChannel Channel, ExrPlane Plane)>.None,
            [var plane] => Some((channel, plane)),
            _ => Fault.Of(ImagingReason.Repeated, channel.Exchange),
        };

    private static Fin<Point> Origin(Seq<ExrPlane> planes)
        => planes.Choose(static plane => from display in plane.DisplayWindow from data in plane.DataWindow select (Display: display, Data: data)).Distinct().Strict() switch {
            [] => Fault.Of(ImagingReason.NoSamples, nameof(ImageFile.Exr.Layers)),
            [var window] => new Point(window.Display.MinX, window.Display.MinY),
            var windows => Fault.Of(ImagingReason.Mismatch, windows),
        };

    private static Fin<MaterialValues> Uniform(string text)
        => from values in Try.lift(() => Optional(JsonSerializer.Deserialize<Dictionary<string, ImmutableArray<float>>>(text, JsonSerializerOptions.Strict))).Run()
               .Bind(static held => held.ToFin(Errors.ParseError(TexelAttribute))).MapFail(error => Fault.Of(ImagingReason.Malformed, text, inner: error))
           from stated in toSeq(values).Traverse(static pair => MaterialListing.Channel(pair.Key).Filter(channel => !channel.Derived && pair.Value.Length == channel.Lanes)
               .Map(channel => (channel.Property, pair.Value)).ToFin(Fault.Of(ImagingReason.Malformed, pair.Key))).As()
           select new MaterialValues(stated.Fold(material_texel.Unformed, static (texel, row) => texel.With(row.Property, row.Value.AsSpan())), stated.Map(static row => row.Property));
}
