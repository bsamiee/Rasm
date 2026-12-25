using System.Drawing;
using System.Globalization;
using System.Resources;
using System.Text.Json;
using System.Xml.Linq;
using CommunityToolkit.HighPerformance.Helpers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;

namespace Rasm.Imaging.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TextureLane(MaterialChannel Channel, int Index, bool Inverted) {
    public static Fin<TextureLane> Of(string address) {
        string[] parts = address.TrimStart('-').Split('.');
        return toSeq(MaterialListing.Current.Channels).Find(channel => string.Equals(channel.Exchange, parts[0], StringComparison.Ordinal))
            .ToFin(Fault.Of(ImagingReason.Missing, address))
            .Map(channel => new TextureLane(channel, parts.Length > 1 ? int.Parse(parts[1], CultureInfo.InvariantCulture) : 0, address.StartsWith('-')));
    }
}

public sealed record TextureFile(string Suffix, ImmutableArray<string> Channels) {
    public bool Color { get; init; }
    public string Depth { get; init; } = nameof(OutputDepth.UInt8);

    public Fin<Seq<TextureLane>> Lanes => toSeq(Channels).Traverse(TextureLane.Of).As();
}

public sealed record TextureProfile(string Name, Seq<TextureFile> Files) {
    private static readonly JsonSerializerOptions s_json = new(JsonSerializerOptions.Strict) { PropertyNamingPolicy = JsonNamingPolicy.CamelCase };

    public static FrozenDictionary<string, TextureProfile> Listed { get; } = Embedded();

    public static TextureProfile Gltf => Listed["gltf"];
    public static TextureProfile Unreal => Listed["unreal"];
    public static TextureProfile Unity => Listed["unity"];
    public static TextureProfile Separate => Listed["separate"];

    public Fin<Seq<material_property>> Properties
        => Files.Traverse(static file => file.Lanes).As().Map(static files => files.Flatten().Map(static lane => lane.Channel.Property).Distinct().Strict());

    private static FrozenDictionary<string, TextureProfile> Embedded() {
        using Stream source = typeof(TextureProfile).Assembly.GetManifestResourceStream("profiles.json") ?? throw new MissingManifestResourceException("profiles.json");
        return (JsonSerializer.Deserialize<ImmutableDictionary<string, ImmutableArray<TextureFile>>>(source, s_json) ?? throw new JsonException(nameof(TextureProfile)))
            .ToFrozenDictionary(static row => row.Key, static row => new TextureProfile(row.Key, toSeq(row.Value)), StringComparer.OrdinalIgnoreCase);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class TextureSets {
    private readonly record struct Source(Option<PixelFrame> Plane, float Even, int Index, float Least, float Most, bool Inverted) {
        internal float At(int texel) {
            int at = (4 * texel) + Index;
            float value = Plane.Map(plane => plane.Block[at]).IfNone(Even);
            float share = Most > Least ? float.Clamp((value - Least) / (Most - Least), 0f, 1f) : 0f;
            return Inverted ? 1f - share : share;
        }
    }

    private sealed record PlacedLane(TextureLane Lane, TextureFile File, int Place, Source Source);

    private sealed record StoredTexture(string Path, TextureFile File, Seq<TextureLane> Lanes, Seq<Source> Sources);

    private readonly struct Packing(nint pixels, Source[] sources) : IAction {
        public unsafe void Invoke(int i) {
            float* texel = (float*)pixels + 4 * (nint)i;
            for (int lane = 0; lane < 4; lane++)
                texel[lane] = lane < 3 || sources.Length > 3 ? sources[int.Min(lane, sources.Length - 1)].At(i) : 1f;
        }
    }

    extension(MaterialMaps maps) {
        public IO<Seq<string>> Written(string folder, string stem, TextureProfile profile)
            => from _ in IO.lift(() => Directory.CreateDirectory(folder))
               from files in IO.liftVAsync(async env => toSeq(await profile.Files.ToAsyncEnumerable().Select((TextureFile file, CancellationToken _) => maps.Stored(folder, stem, file).RunAsync(env)).ToArrayAsync(env.Token).ConfigureAwait(false)))
               let document = Path.Join(folder, $"{stem}.mtlx")
               from saved in IO.lift(() => maps.Document(stem, files).Save(document))
               select files.Map(static file => file.Path).Add(document);

        private IO<StoredTexture> Stored(string folder, string stem, TextureFile file)
            => from lanes in IO.lift(file.Lanes)
               from sources in IO.lift(lanes.Traverse(lane => maps.Read(lane, file.Color)).As())
               from depth in IO.lift(RasterCodec.Png.Depths.Find(held => string.Equals(held.Key, file.Depth, StringComparison.OrdinalIgnoreCase)).ToFin(Fault.Of(ImagingReason.Unsupported, file.Depth)))
               let path = Path.Join(folder, $"{stem}_{file.Suffix}.png")
               let spans = file.Color ? Map<string, string>() : toMap(lanes.Zip(sources).Map(static row => ($"material:{row.First.Channel.Exchange}", string.Create(CultureInfo.InvariantCulture, $"[{row.Second.Least}, {row.Second.Most}]"))).Distinct())
               from saved in Saved(new ImageFile.Raster(Packed(maps.Extent, sources, file.Color), sources.Count > 3, new RasterCodec.Png(depth == OutputDepth.UInt16)), FileMetadata.Empty with { Fields = spans }, path)
               select new StoredTexture(path, file, lanes, sources);

        private Fin<Source> Read(TextureLane lane, bool color) {
            Option<PixelFrame> plane = maps.Plane(lane.Channel.Property);
            bool open = float.Max(float.Abs(lane.Channel.Least), float.Abs(lane.Channel.Most)) >= float.MaxValue;
            return from held in Fault.Unless(plane.IsSome || !lane.Channel.Derived, ImagingReason.Missing, lane.Channel.Exchange)
                   let even = lane.Channel.Derived ? 0f : maps.Uniform.Values(lane.Channel.Property)[lane.Index]
                   let span = color ? (Least: 0f, Most: 1f) : open ? plane.Map(pixels => Spanned(pixels, lane.Index)).IfNone((even, even)) : (lane.Channel.Least, lane.Channel.Most)
                   select new Source(plane, even, lane.Index, span.Least, span.Most, lane.Inverted);
        }

        // --- [MATERIALX]

        private XDocument Document(string stem, Seq<StoredTexture> files) {
            Seq<PlacedLane> places = toSeq(files.Bind(static file => file.Lanes.Zip(file.Sources).Map((row, place) => new PlacedLane(row.First, file.File, place, row.Second)))
                .DistinctBy(static row => (row.Lane.Channel.Property, row.Lane.Index))).Strict();
            Seq<MaterialChannel> channels = toSeq(MaterialListing.Current.Channels);
            Seq<(string Term, MaterialChannel Channel)> connected = channels.Filter(channel => places.Exists(row => row.Lane.Channel.Property == channel.Property))
                .Choose(static channel => (channel.Property switch {
                    material_property.color => Some("base_color"),
                    material_property.resolved_roughness => Some("specular_roughness"),
                    _ => toSeq(channel.Inputs).Head,
                }).Map(term => (term, channel)));
            Seq<XElement> images = files.Map(file => Node("image", file.File.Suffix, "vector4", Input("file", "filename", ("value", $"{stem}_{file.File.Suffix}.png"),
                ("colorspace", file.File.Color ? "srgb_texture" : "raw"))));
            Seq<XElement> lanes = places.Bind(Lane);
            Seq<XElement> joined = connected.Filter(static row => row.Channel.Lanes > 1).Bind(row => Joined(row.Channel));
            Seq<XElement> stated = channels.Filter(channel => !channel.Derived && maps.Plane(channel.Property).IsNone && connected.ForAll(row => row.Channel.Property != channel.Property)).Bind(channel => maps.Stated(channel, connected));
            Seq<XElement> relief = places.Find(static row => row.Lane.Channel.Property is material_property.height).ToSeq().Bind(static height => Seq(
                Node("remap", "height_m", "float", Input("in", "float", ("nodename", Named(material_property.height, 0))), Value("outlow", height.Source.Least), Value("outhigh", height.Source.Most)),
                Node("displacement", "relief", "displacementshader", Input("displacement", "float", ("nodename", "height_m")))));
            XElement surface = Node("open_pbr_surface", "surface", "surfaceshader", [
                .. connected.Map(static row => Input(row.Term, row.Channel.Lanes is 1 ? "float" : row.Channel.Color ? "color3" : "vector3",
                    ("nodename", row.Channel.Lanes is 1 ? Named(row.Channel.Property, 0) : row.Channel.Color ? row.Channel.Exchange : $"{row.Channel.Exchange}_frame"))),
                .. stated,
            ]);
            XElement material = Node("surfacematerial", string.Concat(stem.Select(static letter => char.IsAsciiLetterOrDigit(letter) ? letter : '_')), "material", [
                Input("surfaceshader", "surfaceshader", ("nodename", "surface")),
                .. relief.IsEmpty ? Seq<XElement>() : Seq(Input("displacementshader", "displacementshader", ("nodename", "relief"))),
            ]);
            return new XDocument(new XElement("materialx", new XAttribute("version", "1.39"), new XAttribute("colorspace", "lin_rec709"), images + lanes + joined + relief, surface, material));
        }

        private Seq<XElement> Stated(MaterialChannel channel, Seq<(string Term, MaterialChannel Channel)> connected) {
            System.Numerics.Vector4 values = maps.Uniform.Values(channel.Property);
            return toSeq(channel.Inputs).Map((term, place) => (Term: term, Place: place)).Filter(row => connected.ForAll(held => !string.Equals(held.Term, row.Term, StringComparison.Ordinal))).Choose(row => (row.Place, channel) switch {
                (0, { Color: true }) => Some(Input(row.Term, "color3", ("value", string.Create(CultureInfo.InvariantCulture, $"{values.X}, {values.Y}, {values.Z}")))),
                (1, { Color: true }) => Some(Value(row.Term, values.W)),
                (0, { Lanes: 1, Property: material_property.thin_wall }) => Some(Input(row.Term, "boolean", ("value", values.X > 0.5f ? "true" : "false"))),
                (0, { Lanes: 1 }) => Some(Value(row.Term, values.X)),
                _ => Option<XElement>.None,
            });
        }
    }

    // --- [PACKING]

    private static unsafe PixelFrame Packed(PixelExtent extent, Seq<Source> sources, bool color) {
        PixelFrame packed = new(default, extent, extent, color ? new PixelContent.Colors(AlphaConvention.Straight, ColorMetadata.LinearSrgb.Encoding) : new PixelContent.Values(), block => {
            fixed (float* first = block)
                ParallelHelper.For(0, extent.Width * extent.Height, new Packing((nint)first, sources.ToArray()), 1 << 12);
        });
        return color ? packed.Map(new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb), ColorMetadata.LinearSrgb.Encoding.Transform(ColorEncoding.Srgb)) : packed;
    }

    private static (float Least, float Most) Spanned(PixelFrame plane, int lane) {
        (float least, float most) = (float.PositiveInfinity, float.NegativeInfinity);
        ReadOnlySpan<float> block = plane.Block;
        for (int at = lane; at < block.Length; at += 4)
            (least, most) = (float.MinNumber(least, block[at]), float.MaxNumber(most, block[at]));
        return (least, most);
    }

    private static IO<Unit> Saved(ImageFile image, FileMetadata metadata, string path)
        => use(() => new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 16, FileOptions.Asynchronous)).Bind(stream => image.Write(metadata, stream)).Bracket();

    // --- [NODES]

    private static string Named(material_property property, int index) => string.Create(CultureInfo.InvariantCulture, $"{property.Channel.Exchange}_{index}");

    private static Seq<XElement> Lane(PlacedLane row) {
        string name = Named(row.Lane.Channel.Property, row.Lane.Index);
        string stored = row.Lane.Inverted ? $"{name}_stored" : name;
        XElement extract = Node("extract", stored, "float", Input("in", "vector4", ("nodename", row.File.Suffix)), Input("index", "integer", ("value", row.Place.ToString(CultureInfo.InvariantCulture))));
        return row.Lane.Inverted ? Seq(extract, Node("invert", name, "float", Input("in", "float", ("nodename", stored)))) : Seq(extract);
    }

    private static Seq<XElement> Joined(MaterialChannel channel) {
        string kind = channel.Color ? "color3" : "vector3";
        XElement combined = Node("combine3", channel.Exchange, kind, [.. toSeq(Range(0, 3)).Map(lane => Input(string.Create(CultureInfo.InvariantCulture, $"in{lane + 1}"), "float", ("nodename", Named(channel.Property, lane))))]);
        return channel.Color ? Seq(combined) : Seq(combined, Node("normalmap", $"{channel.Exchange}_frame", "vector3", Input("in", "vector3", ("nodename", channel.Exchange))));
    }

    private static XElement Node(string category, string name, string kind, params Seq<XElement> inputs) => new(category, new XAttribute("name", name), new XAttribute("type", kind), inputs);

    private static XElement Input(string name, string kind, params Seq<(string Name, string Text)> held)
        => new("input", new XAttribute("name", name), new XAttribute("type", kind), held.Map(static row => new XAttribute(row.Name, row.Text)));

    private static XElement Value(string name, float value) => Input(name, "float", ("value", value.ToString(CultureInfo.InvariantCulture)));
}
