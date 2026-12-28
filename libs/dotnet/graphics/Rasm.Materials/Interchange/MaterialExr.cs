using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Text.Json;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialExr : MaterialFormat {
    private const string TexelAttribute = "material:texel";
    private const string ComponentsAttribute = "material:components";
    private const string PitchAttribute = "material:texel-meters";
    private const string PropertiesAttribute = "material:properties";
    private const string AcrossAttribute = "material:uaddressmode";
    private const string DownAttribute = "material:vaddressmode";
    private const string UvAttribute = "material:texcoord";
    private const string RangesAttribute = "material:ranges";
    private static readonly Lazy<string> s_properties = new(static () => {
        using JsonDocument listing = JsonDocument.Parse(MaterialListing.Source);
        return listing.RootElement.GetProperty("channels").GetRawText();
    });

    [Description("A part of the file for each property, in place of one part with a layer for each. A file saved again keeps the parts it has")]
    public bool Multipart { get; init; }

    [Description("Uncompressed suits a wall that is larger than memory. Its file is read where it is looked at, and saving maps read from it writes only the parts laid on them since")]
    public ExrCompression Compression { get; init; } = ExrCompression.Zip;

    public override string Name => "OpenEXR";

    public override Seq<string> Extensions => [ImageFormat.Exr.Extension];

    public override Fin<Seq<PropertyFidelity>> Fidelity(MaterialMaps maps) => FidelityTable.Exr.Of(maps);

    // --- [WRITING]

    public override IO<Seq<(string Name, BlobSource Source)>> Files(MaterialMaps maps, string file)
        => IO.lift(() => Image(maps).Map(image => {
            Seq<PropertyPlane> planes = toSeq(maps.Planes);
            string next = image.Fields[RangesAttribute];
            return Seq((file, (from mapped in maps.File.Filter(lanes => Compression == ExrCompression.Uncompressed && lanes.DisplayOrigin == maps.DisplayOrigin && lanes.Holds(planes))
                               from held in mapped.Fields.Find(RangesAttribute).Filter(ranges => ranges.Length == next.Length && mapped.Fields.SetItem(RangesAttribute, next) == image.Fields)
                               select (BlobSource)new BlobSource.PathWriter(target => mapped.Save(target, planes, (held, next))))
                .IfNone(() => new BlobSource.Writer(stream => image.Write(FileMetadata.Empty, stream)))));
        }));

    public Fin<PictureFile.Exr> Image(MaterialMaps maps)
        => Planes(maps).Map(planes => Image(planes, Fields(maps, maps.Values.Omitted(planes.Map(static plane => plane.Property)))) with { DisplayOrigin = maps.DisplayOrigin });

    private static Fin<Seq<(MaterialProperty Property, PixelStream Pixels, Option<LaneRange> Range)>> Planes(MaterialMaps maps)
        => maps.Planes.IsEmpty
            ? from property in maps.Values.Properties.Head.ToFin(Fault.Of(ImagingReason.NoSamples, nameof(maps)))
              from texel in PixelFrame.Row([maps.Values.Texel.Values(property)], new PixelContent.Values())
              select Seq((Property: property, Pixels: (PixelStream)texel, Range: Option<LaneRange>.None))
            : toSeq(maps.Planes).Map(static plane => (Property: plane.Channel.Property, Pixels: plane.Stream, Range: Some(plane.Range))).Strict();

    [Description("Writes planes as a caller forms them, holding one band of rows at a time. A range that is known is stated, so whoever opens the file need not find it")]
    public IO<Unit> Write(Stream stream, MapPlacement placement, MaterialValues constants, Seq<(MaterialProperty Property, PixelStream Pixels, Option<LaneRange> Range)> planes)
        => from extent in IO.lift(planes.Head.Map(static plane => plane.Pixels.Extent).ToFin(Fault.Of(ImagingReason.NoSamples, nameof(planes))))
           let fields = Stated(Map<string, string>(), placement, Pitch(placement, extent), constants.Omitted(planes.Map(static plane => plane.Property)))
           from written in Image(planes, fields).Write(FileMetadata.Empty, stream)
           select written;

    private PictureFile.Exr Image(Seq<(MaterialProperty Property, PixelStream Pixels, Option<LaneRange> Range)> planes, Map<string, string> fields)
        => new(planes.Map(static plane => new ExrLayer<PixelStream>(plane.Property.Channel.Exchange, plane.Pixels, Layout(plane.Property.Channel))).Strict(),
            OutputDepth.Float32, Compression, Multipart) {
            Fields = fields.AddOrUpdate(PropertiesAttribute, s_properties.Value).AddOrUpdate(RangesAttribute, Ranges(planes.Choose(static plane => plane.Range.Map(range => (plane.Property.Channel, range))))),
        };

    private static string Ranges(Seq<(MaterialChannel Channel, LaneRange Range)> planes)
        => $"{{{string.Join(',', planes.Map(static plane => (plane.Channel, Ends: toSeq(Enumerable.Range(0, plane.Channel.Lanes)).Bind(lane => Seq(plane.Range.Least[lane], plane.Range.Most[lane])).Strict()))
            .Filter(static plane => !plane.Channel.Derived && plane.Ends.ForAll(float.IsFinite))
            .Map(static plane => $"\"{plane.Channel.Exchange}\":[{string.Join(',', plane.Ends.Map(static end => string.Create(CultureInfo.InvariantCulture, $"{end,16:E8}")))}]"))}}}";

    private static ExrChannels Layout(MaterialChannel channel) => new(toSeq(channel.Color ? "RGBA" : "XYZW").Take(channel.Lanes).Map(static lane => lane.ToString()).Strict());

    // --- [STATEMENTS]

    internal static Map<string, string> Fields(MaterialMaps maps, Seq<(MaterialChannel Channel, int Lane, float Value)> stated)
        => Stated(maps.Fields, maps.Placement, maps.Pitch, stated);

    internal static Seq<(MaterialChannel Channel, int Lane, float Value)> Constants(MaterialMaps maps)
        => material_texel.Stored.Bind(channel => toSeq(Enumerable.Range(0, channel.Lanes)).Choose(lane => maps.Constant(channel.Property, lane).Map(value => (channel, lane, value)))).Strict();

    private static Option<UnitsNet.Length> Pitch(MapPlacement placement, PixelExtent extent) => placement switch {
        MapPlacement.Tile tile => tile.Width.Map(width => width / extent.Width),
        MapPlacement.Unwrapped unwrapped => unwrapped.Pitch,
        MapPlacement.Constant => None,
    };

    private static Map<string, string> Stated(
        Map<string, string> fields, MapPlacement placement, Option<UnitsNet.Length> pitch, Seq<(MaterialChannel Channel, int Lane, float Value)> stated) {
        FrozenSet<MaterialProperty> whole = stated.GroupBy(static row => row.Channel.Property).Where(static rows => rows.Count() == rows.Key.Channel.Lanes)
            .Select(static rows => rows.Key).ToFrozenSet();
        string texel = JsonSerializer.Serialize(stated.Filter(row => whole.Contains(row.Channel.Property)).GroupBy(static row => row.Channel.Exchange, StringComparer.Ordinal)
            .ToDictionary(static rows => rows.Key, static rows => rows.Select(static row => row.Value).ToArray(), StringComparer.Ordinal), JsonSerializerOptions.Strict);
        Seq<(MaterialChannel Channel, int Lane, float Value)> parts = stated.Filter(row => !whole.Contains(row.Channel.Property)).Strict();
        Seq<(string, string)> rows = [
            (TexelAttribute, texel),
            .. parts.IsEmpty ? Seq<(string, string)>() : Seq((ComponentsAttribute, JsonSerializer.Serialize(
                parts.ToDictionary(static row => new TextureLane(row.Channel, row.Lane).ToValue(), static row => row.Value, StringComparer.Ordinal), JsonSerializerOptions.Strict))),
            .. pitch.Map(static length => (PitchAttribute, ((double)length.Meters).ToString("R", CultureInfo.InvariantCulture))).ToSeq(),
            .. placement switch {
                MapPlacement.Tile { Edges: var edges } => Edges(edges),
                MapPlacement.Unwrapped { Edges: var edges, UvMap: var map } => Edges(edges).Add((UvAttribute, map.IfNone(""))),
                MapPlacement.Constant => Seq<(string, string)>(),
            },
        ];
        return fields.AddOrUpdateRange(rows);

        static Seq<(string, string)> Edges((WrapMode Across, WrapMode Down) edges) => Seq((AcrossAttribute, AddressMode(edges.Across)), (DownAttribute, AddressMode(edges.Down)));
    }

    internal sealed record Description(MaterialValues Values, Option<UnitsNet.Length> Pitch, Option<WrapMode> Across, Option<WrapMode> Down, Option<string> UvMap, Map<string, string> Fields) {
        internal Fin<MaterialMaps> Completed(MaterialMaps maps, Seq<MaterialProperty> written)
            => MaterialMaps.Of(Values.Omitted(written).Fold(maps.Values, static (held, row) => held.With(row.Channel.Property, row.Lane, row.Value)), toSeq(maps.Planes)).Map(Applied);

        internal MaterialMaps Applied(MaterialMaps maps) {
            MapPlacement placement = (maps.Placement, UvMap.IsSome) switch {
                (MapPlacement.Constant constant, _) => constant,
                (_, true) => new MapPlacement.Unwrapped(UvMap.Filter(static name => name.Length > 0), Pitch),
                (_, false) => new MapPlacement.Tile(Pitch.Map(pitch => pitch * maps.Extent.Width)),
            };
            return maps with { Placement = placement with { Edges = (Across.IfNone(placement.Edges.Across), Down.IfNone(placement.Edges.Down)) }, Fields = Fields };
        }
    }

    internal static Fin<Description> Read(Map<string, string> fields)
        => from uniform in fields.Find(TexelAttribute).Map(Uniform).IfNone(MaterialValues.Empty)
           from values in fields.Find(ComponentsAttribute).Map(text => Components(text, uniform)).IfNone(uniform)
           from pitch in fields.Find(PitchAttribute).Traverse(static text =>
               double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out double meters) && meters is > 0d and < double.PositiveInfinity
                   ? Fin.Succ(UnitsNet.Length.FromMeters(meters)) : Fault.Of(ImagingReason.Malformed, (PitchAttribute, text))).As()
           from across in fields.Find(AcrossAttribute).Traverse(Address).As()
           from down in fields.Find(DownAttribute).Traverse(Address).As()
           select new Description(values, pitch, across, down, fields.Find(UvAttribute),
               fields.Filter(static (key, _) => key is not (TexelAttribute or PropertiesAttribute or RangesAttribute or ComponentsAttribute or PitchAttribute or AcrossAttribute or DownAttribute or UvAttribute)));

    [Description("Word for what lies past an edge, as OpenEXR and MaterialX write it. MaterialX calls black constant")]
    internal static string AddressMode(WrapMode mode)
        => mode switch {
            WrapMode.Black => "black",
            WrapMode.Clamp => "clamp",
            WrapMode.Periodic => "periodic",
            WrapMode.Mirror => "mirror",
        };

    internal static Fin<WrapMode> Address(string text)
        => toSeq(Enum.GetValues<WrapMode>()).Find(mode => string.Equals(AddressMode(mode), text is "constant" ? AddressMode(WrapMode.Black) : text, StringComparison.OrdinalIgnoreCase))
            .ToFin(Fault.Of(ImagingReason.Unsupported, text));

    private static Fin<MaterialValues> Uniform(string text)
        => from values in Decoded<ImmutableArray<float>>(text)
           from stated in values.FoldM(MaterialValues.Empty, static (held, row) => MaterialListing.Channel(row.Key).Filter(channel => !channel.Derived && row.Value.Length == channel.Lanes)
               .ToFin(Fault.Of(ImagingReason.Malformed, row.Key)).Map(channel => held.With(channel.Property, row.Value.AsSpan()))).As()
           select stated;

    private static Fin<MaterialValues> Components(string text, MaterialValues uniform)
        => from values in Decoded<float>(text)
           from stated in values.FoldM(uniform, static (held, row) => TextureLane.Of(row.Key).Bind(lane =>
               Fault.Unless(!lane.Channel.Derived && !lane.Inverted, ImagingReason.Malformed, row.Key).Map(_ => held.With(lane.Channel.Property, lane.Index, row.Value)))).As()
           select stated;

    private static Fin<Seq<KeyValuePair<string, T>>> Decoded<T>(string text)
        => Try.lift(() => JsonSerializer.Deserialize<Dictionary<string, T>>(text, JsonSerializerOptions.Strict) ?? throw new JsonException(text)).Run()
            .Map(static rows => toSeq(rows)).MapFail(error => Fault.Of(ImagingReason.Malformed, text, inner: error));

    // --- [READING]

    public override IO<Seq<MaterialImport>> Read(string path)
        => PictureFile.Exr.Open(path, file => file.Metadata.Fields.Keys.Any(static key => key is TexelAttribute or PropertiesAttribute or ComponentsAttribute or PitchAttribute)
            ? Read(file, path).Map(maps => Seq(new MaterialImport(Path.GetFileNameWithoutExtension(path), maps, Unread(file))))
            : IO.pure(Seq<MaterialImport>())).Bind(read => read.IsEmpty ? new TextureSet().Read(path) : IO.pure(read));

    private static Seq<string> Unread(ExrSource file)
        => file.Planes.Choose(static plane => plane.Name).Filter(static name => MaterialListing.Channel(name).IsNone).Distinct().Strict();

    private static IO<MaterialMaps> Read(ExrSource file, string path)
        => from layers in IO.lift(() => toSeq(MaterialListing.Current.Channels).Traverse(channel => Found(channel, file.Planes)).As().Map(static found => found.Somes().Strict()))
           from origin in IO.lift(Origin(layers.Map(static layer => layer.Plane)))
           from description in IO.lift(Read(file.Metadata.Fields))
           from lanes in IO.lift(() => MappedLanes.Reaches(path) ? layers.Traverse(layer => Plain(file, layer.Channel, layer.Plane)).As().Map(static found => found.Flatten().Strict()) : None)
           from shape in IO.lift(file.Stream(layers[0].Plane))
           from mapped in IO.lift(() => lanes.Map(starts => new MappedLanes(path, origin, file.Metadata.Fields, shape.Window.Width, starts)))
           from planes in mapped.Match(
               Some: held => IO.lift(() => Mapped(held, layers.Map(static layer => layer.Channel), shape, file.Metadata.Fields)),
               None: () => Decoded(file, layers))
           from maps in IO.lift(() => MaterialMaps.Of(description.Values, planes))
           select description.Applied(maps) with { DisplayOrigin = origin, File = mapped };

    private static IO<Seq<PropertyPlane>> Decoded(ExrSource file, Seq<(MaterialChannel Channel, ExrPlane Plane)> layers)
        => layers.AsEnumerable().GroupBy(static layer => layer.Plane.Part).MapM(part =>
            file.Read(toSeq(part).Map(static layer => (layer.Plane, Layout(layer.Channel)))).Map(frames =>
                toSeq(part.Zip(frames, static (layer, pixels) => PropertyPlane.Of(layer.Channel.Property, pixels))).Strict())).Map(static planes => planes.Flatten().Strict());

    private static Seq<PropertyPlane> Mapped(MappedLanes lanes, Seq<MaterialChannel> channels, PixelStream shape, Map<string, string> fields) {
        FrozenDictionary<string, ImmutableArray<float>> ranges = fields.Find(RangesAttribute).Bind(static text => Decoded<ImmutableArray<float>>(text).ToOption())
            .IfNone([]).ToFrozenDictionary(StringComparer.Ordinal);
        return [.. channels.AsParallel().Select(channel => lanes.Plane(channel, shape.Extent, shape.Window,
            ranges.TryGetValue(channel.Exchange, out ImmutableArray<float> ends) && ends.Length == 2 * channel.Lanes ? Some(new LaneRange(Ends(ends, 0), Ends(ends, 1))) : None))];

        static Vector4 Ends(ImmutableArray<float> ends, int end) => Enumerable.Range(0, ends.Length / 2).Aggregate(Vector4.Zero, (held, lane) => held.WithElement(lane, ends[(2 * lane) + end]));
    }

    private static Option<Seq<(MaterialProperty Property, int Lane, ImmutableArray<long> Starts)>> Plain(ExrSource file, MaterialChannel channel, ExrPlane plane)
        => file.Rows(plane).Bind(rows => Layout(channel).Names.Map(static (name, lane) => (Name: name, Lane: lane)).Traverse(row =>
            plane.Components.Zip(rows).Find(held => string.Equals(held.First, row.Name, StringComparison.Ordinal)).Map(held => (channel.Property, row.Lane, held.Second))).As());

    private static Fin<Option<(MaterialChannel Channel, ExrPlane Plane)>> Found(MaterialChannel channel, Seq<ExrPlane> planes)
        => planes.Filter(plane => plane.Name == Some(channel.Exchange)).Strict() switch {
            [] => Option<(MaterialChannel Channel, ExrPlane Plane)>.None,
            [var plane] => Some((channel, plane)),
            _ => Fault.Of(ImagingReason.Repeated, channel.Exchange),
        };

    private static Fin<Point> Origin(Seq<ExrPlane> planes)
        => planes.Choose(static plane => from display in plane.DisplayWindow from data in plane.DataWindow select (Display: display, Data: data)).Distinct().Strict() switch {
            [] => Fault.Of(ImagingReason.NoSamples, nameof(PictureFile.Exr.Layers)),
            [var window] => new Point(window.Display.MinX, window.Display.MinY),
            var windows => Fault.Of(ImagingReason.Mismatch, windows),
        };
}
