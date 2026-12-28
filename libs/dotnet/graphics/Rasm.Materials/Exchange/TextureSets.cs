using System.Globalization;
using System.IO.Compression;
using System.Numerics;
using System.Resources;
using System.Text.Json;
using System.Xml.Linq;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Materials.Maps;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.Materials.Exchange;

// --- [TYPES] ---------------------------------------------------------------------------

[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.SystemTextJson)]
[ValidationError<Fault<ImagingReason>>]
public sealed partial record TextureLane(MaterialChannel Channel, int Index = 0, bool Inverted = false) : IConvertible<string> {
    public Option<LevelRange> Range { get; init; }

    public static Fault<ImagingReason>? Validate(string? value, IFormatProvider? provider, out TextureLane? item) {
        (Fault<ImagingReason>? rejection, item) = Fault.Validate(value, Of, ImagingReason.Malformed);
        return rejection;
    }

    public static Fin<TextureLane> Of(string address) {
        (string channel, bool inverted) = address switch { ['-', .. var rest] => (rest, true), _ => (address, false) };
        return channel.Split('.') switch {
            [var name] => Found(name, 0),
            [var name, var lane] when int.TryParse(lane, NumberStyles.None, CultureInfo.InvariantCulture, out int index) => Found(name, index),
            _ => Fault.Of(ImagingReason.Malformed, address),
        };

        Fin<TextureLane> Found(string name, int index)
            => MaterialListing.Channel(name).ToFin(Fault.Of(ImagingReason.Missing, name))
                .Bind(found => Fault.Unless(index < found.Lanes, ImagingReason.Range, address).Map(_ => new TextureLane(found, index, inverted)));
    }

    public string ToValue() => string.Create(CultureInfo.InvariantCulture, $"{(Inverted ? "-" : "")}{Channel.Exchange}.{Index}");

    internal (material_property Property, int Index) Address => (Channel.Property, Index);
    internal string Field => $"material:{Channel.Exchange}";
    internal string Component => string.Create(CultureInfo.InvariantCulture, $"{Field}.{Index}");

    internal Option<LevelRange> Limits(bool color) => (Channel.Property, Index) switch {
        _ when Range.IsSome => Range,
        (material_property.normal or material_property.coat_normal, _) => new LevelRange(-1f, 1f),
        (material_property.direction, 0) or (material_property.conductor or material_property.color, 3) => new LevelRange(0f, 1f),
        (material_property.scattering or material_property.subsurface_radius, 3) => new LevelRange(-1f, 1f),
        (material_property.scattering, _) => new LevelRange(0f, 1f),
        (_, _) when color && Channel.Color && Index < 3 => new LevelRange(0f, 1f),
        _ when Channel.Least > float.MinValue && Channel.Most < float.MaxValue => new LevelRange(Channel.Least, Channel.Most),
        _ => None,
    };
}

public sealed record TextureFile(string Suffix, Seq<TextureLane> Channels) {
    public bool Color { get; init; }
    public OutputDepth Depth { get; init; } = OutputDepth.UInt8;

    public string FileName(string stem) => $"{stem}_{Suffix}{RasterCodec.Png.Suffix}";

    public static Seq<string> Suffixes(string path) {
        string[] parts = Path.GetFileNameWithoutExtension(path).Split(['_', '-', ' ', '.'], StringSplitOptions.RemoveEmptyEntries);
        return toSeq(parts).Map((_, index) => string.Concat(parts.Skip(index).TakeWhile(static part => !char.IsAsciiDigit(part[0]))))
            .Filter(static name => name.Length > 0);
    }

    public static TextureFile Of(material_property property) {
        MaterialChannel channel = property.Channel;
        return new TextureFile(channel.Exchange, [.. Enumerable.Range(0, channel.Lanes).Select(index => new TextureLane(channel, index))]) {
            Color = channel.Color && channel.Most <= 1f && channel.Least >= 0f,
            Depth = OutputDepth.UInt16,
        };
    }

    public Fin<Seq<TextureLane>> Lanes
        => Fault.Unless(Channels.Count is >= 1 and <= 4 && (!Color || Channels.Count >= 3)
            && RasterCodec.Png.Depths.Exists(depth => depth == Depth), ImagingReason.Unsupported, Suffix)
            .Bind(_ => Channels.Traverse(static lane =>
                Fault.Unless(lane.Index >= 0 && lane.Index < lane.Channel.Lanes && lane.Range.ForAll(static bounds =>
                    float.IsFinite(bounds.Low) && float.IsFinite(bounds.High) && bounds.Low <= bounds.High), ImagingReason.Range, lane.ToValue()).Map(_ => lane)).As());
}

public sealed record TextureProfile(string Name, Seq<TextureFile> Files) {
    internal static JsonSerializerOptions Json { get; } = new(JsonSerializerOptions.Strict) {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase, IgnoreReadOnlyProperties = true,
        Converters = { new SeqConverterFactory() },
    };

    public bool OmitUniform { get; init; }

    public static TextureProfile OpenPbr { get; } = new("OpenPBR", OpenPbrSurface.Properties.Map(TextureFile.Of).Strict()) { OmitUniform = true };
    public static FrozenDictionary<string, TextureProfile> Listed { get; } = Embedded();

    public static TextureProfile Gltf => Listed["gltf"];
    public static TextureProfile Unreal => Listed["unreal"];
    public static TextureProfile Unity => Listed["unity"];
    public static TextureProfile Separate => Listed["separate"];

    private static readonly FrozenDictionary<string, TextureFile> s_files = Names();

    private static FrozenDictionary<string, TextureFile> Names() {
        TextureFile direct = Unreal.Files.Single(static file => file.Channels.Exists(static lane => lane is { Inverted: true, Channel.Property: material_property.normal }));
        TextureFile normal = Separate.Files.Single(static file => file.Channels[0].Channel.Property is material_property.normal);
        TextureFile packed = Gltf.Files.Single(static file => file.Channels[0].Channel.Property is material_property.visibility);
        TextureLane ambient = packed.Channels[0];
        TextureLane rough = packed.Channels[1];
        TextureLane metal = packed.Channels[2];
        TextureFile color = Gltf.Files.Single(static file => file.Channels[0].Channel.Property is material_property.color);
        TextureFile rma = packed with { Channels = [rough, metal, ambient] };
        TextureFile mra = packed with { Channels = [metal, rough, ambient] };
        TextureFile roughness = Separate.Files.Single(static file => file.Channels[0].Channel.Property is material_property.resolved_roughness);
        return new[] {
            ("arm", packed), ("rma", rma), ("roughnessmetallicocclusion", rma), ("mra", mra), ("metallicroughnessocclusion", mra),
            ("albedo", color), ("diffuse", color), ("diff", color), ("colour", color), ("col", color), ("rough", roughness),
            ("gloss", roughness with { Channels = [rough with { Inverted = true }] }), ("ao", TextureFile.Of(material_property.visibility)),
            ("metallic", TextureFile.Of(material_property.metalness)), ("metal", TextureFile.Of(material_property.metalness)),
            ("normaldx", direct), ("nordx", direct), ("nrmdx", direct), ("normaldirectx", direct),
            ("normalgl", normal), ("norgl", normal), ("nrmgl", normal), ("normalopengl", normal), ("nor", normal), ("nrm", normal), ("norm", normal),
        }.Concat(new[] { Gltf, Unity, Separate, Unreal, OpenPbr }.SelectMany(static profile => profile.Files)
            .Select(static file => (string.Concat(file.Suffix.Where(char.IsAsciiLetterOrDigit)), file)))
            .DistinctBy(static row => row.Item1, StringComparer.OrdinalIgnoreCase)
            .ToFrozenDictionary(static row => row.Item1, static row => row.Item2, StringComparer.OrdinalIgnoreCase);
    }

    internal static Option<TextureFile> Recognized(string path, bool direct)
        => TextureFile.Suffixes(path).Choose(name => s_files.TryGetValue((direct, name) switch {
            (true, _) when string.Equals(name, "normal", StringComparison.OrdinalIgnoreCase) => "normaldx",
            _ => name,
        }, out TextureFile? file) ? Some(file) : None).Head;

    private Fin<Seq<TextureLane>> Lanes
        => from unique in Fault.Unless(Files.Select(static file => file.Suffix).ToHashSet(StringComparer.OrdinalIgnoreCase).Count == Files.Count, ImagingReason.Repeated, Name)
           from lanes in Files.Traverse(static file => file.Lanes).As()
           select lanes.Flatten().Strict();

    public Fin<Seq<material_property>> Properties => Lanes.Map(static lanes => lanes.Map(static lane => lane.Channel.Property).Distinct().Strict());

    private static FrozenDictionary<string, TextureProfile> Embedded() {
        using Stream source = typeof(TextureProfile).Assembly.GetManifestResourceStream("profiles.json") ?? throw new MissingManifestResourceException("profiles.json");
        return (JsonSerializer.Deserialize<ImmutableDictionary<string, Seq<TextureFile>>>(source, Json) ?? throw new JsonException(nameof(TextureProfile)))
            .Select(static row => new TextureProfile(row.Key, row.Value)).Append(OpenPbr)
            .ToFrozenDictionary(static profile => profile.Name, StringComparer.OrdinalIgnoreCase);
    }

    // --- [PACKING]

    public Fin<TextureSet> Pack(MaterialMaps maps)
        => from lanes in Lanes
           from available in lanes.Traverse(lane => Fault.Unless(maps.Samples(lane.Channel).IsSome || maps.Constant(lane.Channel, lane.Index).IsSome
               || (lane.Channel.Derived && lane.Channel.Property.Sources.ForAll(source => maps.Samples(source.Channel).IsSome || maps.Constant(source.Channel).IsSome)),
               ImagingReason.Missing, lane.ToValue())).As()
           select new TextureSet(maps, this, lanes);

    public IO<MaterialMaps> Read(Func<TextureFile, IO<(PixelFrame Pixels, FileMetadata Metadata)>> read, Option<UnitsNet.Length> width = default)
        => Files.MapM(file => read(file).Map(source => (file, source.Pixels, source.Metadata))).Bind(images => IO.lift(() => TextureSet.Unpack(images, width)));

    public IO<MaterialMaps> Read(string folder, string stem, Option<UnitsNet.Length> width = default) {
        string document = Path.Join(folder, $"{stem}.mtlx");
        return IO.lift(() => OmitUniform && File.Exists(document)).Bind(hasDocument => hasDocument
            ? TextureSet.Read(document, width)
            : (OmitUniform ? this with { Files = Files.Filter(file => File.Exists(Locate(file))).Strict() } : this).Read(file =>
                new MaterialImage(Locate(file), file.Color).Source, width));

        string Locate(TextureFile file) => Path.Join(folder, file.FileName(stem));
    }
}

public sealed record MaterialImage(string Path, bool Color) {
    public IO<PixelFrame> Open() => ImageFile.Read(Path, values: !Color);

    internal IO<(PixelFrame Pixels, FileMetadata Metadata)> Source
        => from metadata in ImageFile.Metadata(Path)
           from pixels in Open()
           select (pixels, metadata);
}

public sealed class TextureSet {
    internal sealed record Band(TextureLane Lane, LevelRange Range, Func<int, float> At);
    internal sealed record Image(TextureFile File, Seq<Band> Bands);

    private readonly MaterialMaps _maps;
    private const string LayoutField = "material:texture";
    private static readonly string s_luminance = $"material:{material_property.emission.Channel.Inputs[1]}";
    private readonly FrozenSet<material_property> _properties;
    private readonly Lazy<Map<string, string>> _fields;
    private readonly FrozenDictionary<material_property, PixelFrame> _derived;
    private readonly FrozenDictionary<PixelFrame, Lazy<(Vector4 Low, Vector4 High)>> _bounds;

    internal Seq<Image> Images { get; }
    internal Option<float> Luminance { get; }

    internal TextureSet(MaterialMaps maps, TextureProfile profile, Seq<TextureLane> lanes) {
        _maps = maps;
        _properties = lanes.Map(static lane => lane.Channel.Property).ToFrozenSet();
        _derived = _properties.Where(property => property.Channel.Derived && maps.Plane(property).IsNone && !SourcesUniform(property))
            .ToFrozenDictionary(static property => property, property => maps.Evaluate(new PixelContent.Values(), property.Sources, texel => texel.Values(property)));
        _bounds = maps.Planes.Select(static plane => plane.Pixels).Concat(_derived.Values).Distinct()
            .ToFrozenDictionary(static pixels => pixels, static pixels => new Lazy<(Vector4, Vector4)>(() => pixels.Bounds));
        Luminance = profile.Files.Filter(static file => file.Color).Bind(static file => file.Channels.Take(3))
            .Find(static lane => lane.Channel.Property is material_property.emission && lane.Index < 3)
            .Filter(_ => !lanes.Exists(static lane => lane.Address is (material_property.emission, 3)))
            .Map(_ => Range(material_property.emission.Channel, 3).High);
        Seq<TextureFile> needed = profile.Files.Filter(file => !profile.OmitUniform || file.Channels.Exists(lane => !Uniform(lane.Channel.Property))).Strict();
        Images = (needed.IsEmpty ? profile.Files.Take(1) : needed)
            .Map(file => new Image(file, file.Channels.Map((lane, index) => Encoded(lane, file.Color && index < 3)).Strict())).Strict();
        Layout = profile with { Files = Images.Map(static image => image.File).Strict() };
        _fields = new Lazy<Map<string, string>>(() => {
            FrozenSet<(material_property Property, int Index)> written = Images.Bind(static image => image.Bands.Map(static band => band.Lane.Address)).ToFrozenSet();
            Seq<(TextureLane Lane, float Value)> omitted = material_texel.Stored.Filter(channel => channel.Lanes > 1 && maps.Constant(channel).IsNone)
                .Bind(channel => toSeq(Enumerable.Range(0, channel.Lanes)).Filter(index => !written.Contains((channel.Property, index)))
                    .Choose(index => Constant(channel, index).Map(value => (new TextureLane(channel, index), value))));
            return MaterialExr.Fields(maps, maps.Constants, omitted);
        });
    }

    public TextureProfile Layout { get; }

    private bool SourcesUniform(material_property property) => property.Sources.ForAll(source => _maps.Constant(source.Channel).IsSome);

    private bool Uniform(material_property property)
        => SourcesUniform(property) && (!property.Channel.Derived || _maps.Plane(property).ForAll(pixels => {
            (Vector4 low, Vector4 high) = _bounds[pixels].Value;
            Vector4 projected = _maps.Uniform.Values(property);
            return Enumerable.Range(0, property.Channel.Lanes).All(index => low[index] == high[index] && low[index] == projected[index]);
        }));

    private Option<(PixelFrame Pixels, int Offset)> Samples(MaterialChannel channel)
        => _maps.Samples(channel) || (_derived.TryGetValue(channel.Property, out PixelFrame? pixels) ? Some((Pixels: pixels, Offset: 0)) : None);

    internal float Maximum(material_property property, int count)
        => Enumerable.Range(0, count).Max(index => Range(property.Channel, index).High);

    internal Option<float> Constant(MaterialChannel channel, int lane)
        => channel.Derived switch {
            true when !_properties.Contains(channel.Property) => None,
            true when _maps.Plane(channel.Property).IsNone && SourcesUniform(channel.Property) => _maps.Uniform.Values(channel.Property)[lane],
            _ => _maps.Constant(channel, lane) || Samples(channel).Bind(plane => {
                (Vector4 low, Vector4 high) = _bounds[plane.Pixels].Value;
                int at = plane.Offset + lane;
                return low[at] == high[at] ? Some(low[at]) : None;
            }),
        };

    private LevelRange Range(MaterialChannel channel, int lane)
        => Samples(channel).Match(
            Some: plane => {
                (Vector4 low, Vector4 high) = _bounds[plane.Pixels].Value;
                return new LevelRange(low[plane.Offset + lane], high[plane.Offset + lane]);
            },
            None: () => {
                float value = _maps.Uniform.Values(channel.Property)[lane];
                return new LevelRange(value, value);
            });

    private Band Encoded(TextureLane lane, bool color) {
        MaterialChannel channel = lane.Channel;
        LevelRange range = lane.Limits(color || (Luminance.IsSome && channel.Property is material_property.emission)).IfNone(() => Range(channel, lane.Index));
        Func<int, float> sample = Samples(channel).Match(
            Some: plane => {
                int at = plane.Offset + lane.Index;
                return Luminance.Filter(_ => lane.Channel.Property is material_property.emission && lane.Index < 3).Match<Func<int, float>>(
                    Some: white => white > 0f ? i => plane.Pixels.Block[4 * i + at] * (plane.Pixels.Block[4 * i + 3] / white) : i => plane.Pixels.Block[4 * i + at],
                    None: () => i => plane.Pixels.Block[4 * i + at]);
            },
            None: () => {
                float value = _maps.Uniform.Values(channel.Property)[lane.Index];
                return _ => value;
            });
        float gain = range.High > range.Low ? 1f / (range.High - range.Low) : 0f;
        float scale = lane.Inverted ? -gain : gain;
        float offset = lane.Inverted ? 1f : 0f;
        return new Band(lane, range, i => float.Clamp((sample(i) - range.Low) * scale + offset, 0f, 1f));
    }

    // --- [PUBLICATION]

    public IO<Seq<T>> Publish<T>(Func<TextureFile, ImageFile.Raster, FileMetadata, IO<T>> write)
        => Images.MapM(image => IO.lift(() => Packed(image)).Bind(raster => write(image.File, raster, Header(image, _fields.Value))));

    public XDocument Document(string name, Func<TextureFile, string> location, Option<WrapMode> wrap = default, Option<string> uvMap = default)
        => new OpenPbrSurface(this, location, wrap.Map(static mode => (mode, mode)).IfNone(_maps.Edges), uvMap || _maps.UvMap).Document(name);

    public IO<Unit> Zip(Stream stream, string stem)
        => use(() => new ZipArchive(stream, ZipArchiveMode.Create, leaveOpen: true))
            .Bind(archive => Publish((texture, image, metadata) =>
                use(() => archive.CreateEntry(texture.FileName(stem), CompressionLevel.NoCompression).Open())
                    .Bind(entry => image.Write(metadata, entry)).Bracket())).Map(unit).Bracket();

    public IO<Seq<string>> Written(string folder, string stem, Option<WrapMode> wrap = default, Option<string> uvMap = default) {
        return from fields in IO.lift(() => MaterialExr.Placed(_fields.Value, wrap.Map(static mode => (mode, mode)).IfNone(_maps.Edges), uvMap))
               from files in IO.lift(() => Images.Traverse(image => Target(image.File.FileName(stem), stream =>
                   IO.lift(() => Packed(image)).Bind(raster => raster.Write(Header(image, fields), stream)))).As())
               let document = Document(stem, file => file.FileName(stem), wrap, uvMap)
               from material in IO.lift(Target($"{stem}.mtlx", stream => IO.liftAsync(env => document.SaveAsync(stream, SaveOptions.None, env.Token).ToUnit())))
               let outputs = files.Add(material)
               from saved in FilePublication.Together(outputs, FileWriteMode.Overwrite, Durability.Atomic)
               select outputs.Map(static output => output.Path.To()).Strict();

        Fin<(FilePath Path, BlobSource Source)> Target(string name, Func<Stream, IO<Unit>> write)
            => FilePath.From(Path.GetFullPath(Path.Join(folder, name))).Map(path => (path, (BlobSource)new BlobSource.Writer(write)));
    }

    private FileMetadata Header(Image image, Map<string, string> fields) {
        Map<string, string> spans = toMap(image.Bands.GroupBy(static band => band.Lane.Field, StringComparer.Ordinal).SelectMany(static group =>
            group.All(band => band.Range == group.First().Range)
                ? [Field(group.Key, group.First().Range)]
                : group.DistinctBy(static band => band.Lane.Index).Select(static band => Field(band.Lane.Component, band.Range))));
        return FileMetadata.Empty with {
            Fields = Luminance.Fold(fields.AddOrUpdateRange(spans.ToSeq()), static (held, white) => held.AddOrUpdate(s_luminance, white.ToString(CultureInfo.InvariantCulture)))
                .AddOrUpdate(LayoutField, JsonSerializer.Serialize(image.File, TextureProfile.Json)),
            Density = Some((double)_maps.Pitch.Inches).Filter(static inches => inches > 0d).Map(static inches => 1d / inches),
        };

        static (string, string) Field(string key, LevelRange range) => (key, string.Create(CultureInfo.InvariantCulture, $"[{range.Low}, {range.High}]"));
    }

    private ImageFile.Raster Packed(Image image) {
        PixelFrame shape = _maps.Planes[0].Pixels;
        PixelContent content = image.File.Color ? new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb) : new PixelContent.Values();
        Func<Vector4, Vector4> encode = content.Encoding.Map(ColorMetadata.LinearSrgb.Encoding.Transform).IfNone(identity);
        PixelFrame frame = Composed(shape, content, image.Bands.Map(static band => band.At), encode);
        return new(frame, image.Bands.Count is 4, new RasterCodec.Png(image.File.Depth == OutputDepth.UInt16));
    }

    private static PixelFrame Composed(PixelFrame shape, PixelContent content, Seq<Func<int, float>> channels, Func<Vector4, Vector4> transform) {
        Func<int, float> red = channels[0];
        Func<int, float> green = channels.At(1).IfNone(red);
        Func<int, float> blue = channels.At(2).IfNone(green);
        Func<int, float> alpha = channels.At(3).IfNone(static _ => 1f);
        return shape.Sampled(content, index => transform(new Vector4(red(index), green(index), blue(index), alpha(index))));
    }

    // --- [CONSUMPTION]

    public static IO<MaterialMaps> Read(string document, Option<UnitsNet.Length> width = default)
        => (from path in IO.lift(() => FilePath.From(Path.GetFullPath(document)))
            from source in use(() => File.OpenRead(path.To()))
            from graph in IO.liftAsync(env => XDocument.LoadAsync(source, LoadOptions.None, env.Token))
            from maps in Read(graph, image => (image with { Path = Path.GetFullPath(image.Path, path.Folder.To()) }).Source, width)
            select maps).Bracket();

    public static IO<MaterialMaps> Read(XDocument graph, Func<MaterialImage, IO<(PixelFrame Pixels, FileMetadata Metadata)>> read, Option<UnitsNet.Length> width = default)
        => from surface in IO.lift(() => OpenPbrSurface.Sources(graph))
           from sources in surface.Images.Distinct().MapM(row => read(row.Image).Map(source => (row.Image.Path, row.Layout, source.Pixels, source.Metadata)))
           from maps in IO.lift(() => sources.IsEmpty
               ? MaterialMaps.Of(surface.Values).Map(maps => maps with { Span = width.IfNone(UnitsNet.Length.Zero) })
               : Layouts(sources.Map(static source => (source.Path, source.Metadata)), sources.Map(static source => source.Layout))
                   .ToFin(Fault.Of(ImagingReason.Missing, surface.Images))
                   .Bind(files => Unpack(files.Zip(sources, static (file, source) => (file, source.Pixels, source.Metadata)), width, surface.Values)))
           from placed in IO.lift(() => OpenPbrSurface.Placed(graph, maps))
           select placed;

    public static IO<Option<MaterialMaps>> Read(Seq<string> paths, Option<UnitsNet.Length> width = default)
        => paths switch {
            [var path] when path.EndsWith(ImageFile.Exr.Suffix, StringComparison.OrdinalIgnoreCase) => MaterialExr.Detected(path, width),
            [_, ..] when paths.ForAll(static path => ImageFile.Extensions.Contains(Path.GetExtension(path))) =>
                from headers in paths.Distinct().MapM(path => ImageFile.Metadata(path).Map(metadata => (Path: path, Metadata: metadata)))
                let layout = Layouts(headers)
                from result in layout.Traverse(files => files.Zip(headers, static (file, header) => (File: file, header.Path, header.Metadata))
                    .MapM(item => ImageFile.Read(item.Path, values: !item.File.Color).Map(pixels => (item.File, pixels, item.Metadata)))
                    .Bind(images => IO.lift(() => Unpack(images, width)))).As()
                select result,
            _ => IO.pure(Option<MaterialMaps>.None),
        };

    private static Option<Seq<TextureFile>> Layouts(Seq<(string Path, FileMetadata Metadata)> images, Seq<Option<TextureFile>> declared = default) {
        bool direct = images.Exists(static image => TextureProfile.Recognized(image.Path, direct: false).Exists(static file =>
            file.Channels.Count >= 3 && TextureProfile.Unreal.Files.Exists(held => held == file)));
        Seq<TextureFile> files = images.Map((image, index) => image.Metadata.Fields.Find(LayoutField)
            .Map(static layout => JsonSerializer.Deserialize<TextureFile>(layout, TextureProfile.Json) ?? throw new JsonException(LayoutField))
            || declared.At(index).Flatten()
            || TextureProfile.Recognized(image.Path, direct).Filter(file => file.Channels.Map(static (lane, index) => (Lane: lane, Index: index)).ForAll(row =>
                row.Lane.Limits(file.Color && row.Index < 3).IsSome || image.Metadata.Fields.ContainsKey(row.Lane.Component) || image.Metadata.Fields.ContainsKey(row.Lane.Field)))).Somes().Strict();
        return Some(files).Filter(found => !found.IsEmpty && found.Count == images.Count && (!declared.IsEmpty
            || images.ForAll(static image => image.Metadata.Fields.ContainsKey(LayoutField))
            || found.Exists(static file => file.Channels.Exists(static lane => lane.Inverted)
                || file.Channels.Map(static lane => lane.Channel.Property).Distinct().Count > 2)
            || images.Exists(static image => TextureProfile.Recognized(image.Path, direct: false).Exists(static file =>
                file.Channels[0].Channel.Property is material_property.normal)
                && !TextureFile.Suffixes(image.Path).Exists(static term => string.Equals(term, "normal", StringComparison.OrdinalIgnoreCase)))));
    }

    public static Fin<MaterialMaps> Unpack(Seq<(TextureFile File, PixelFrame Pixels, FileMetadata Metadata)> images, Option<UnitsNet.Length> width = default)
        => Unpack(images, width, MaterialValues.Empty);

    private static Fin<MaterialMaps> Unpack(Seq<(TextureFile File, PixelFrame Pixels, FileMetadata Metadata)> images, Option<UnitsNet.Length> width, MaterialValues defaults)
        => from first in images.Head.ToFin(Fault.Of(ImagingReason.NoSamples, nameof(images)))
           from aligned in Fault.Unless(images.ForAll(image => (image.Pixels.Window, image.Pixels.Extent) == (first.Pixels.Window, first.Pixels.Extent)),
               ImagingReason.Mismatch, images.Map(static image => image.File.Suffix))
           let fields = images.Fold(Map<string, string>(), static (held, image) => held.AddOrUpdateRange(image.Metadata.Fields.ToSeq()))
           let ranges = images.Bind(static image => image.File.Channels.Bind(static lane => Seq(lane.Field, lane.Component)))
           from description in MaterialExr.Read(fields.Remove(LayoutField).Remove(s_luminance).RemoveRange(ranges))
           let direct = !defaults.Properties.IsEmpty && !fields.ContainsKey(MaterialExr.TexelAttribute)
           let values = direct ? defaults : description.Values
           from white in fields.Find(s_luminance).Traverse(static value =>
               float.TryParse(value, NumberStyles.Float, CultureInfo.InvariantCulture, out float luminance) && luminance is >= 0f and < float.PositiveInfinity
                   ? Fin.Succ(luminance) : Fault.Of(ImagingReason.Malformed, (s_luminance, value))).As()
           from decoded in images.Traverse(static image => Decoded(image.File, image.Pixels, image.Metadata)).As()
           let supplied = decoded.Flatten().Strict()
           let channels = direct && (values.Texel.surface.conductor[3] > 0f || supplied.Exists(static band => band.Lane.Channel.Property is material_property.metalness))
               ? supplied.Bind(static band => band.Lane.Address switch {
                   (material_property.@base, < 3) => Seq(band, band with { Lane = new TextureLane(material_property.conductor.Channel, band.Lane.Index) }),
                   (material_property.metalness, _) => Seq(band with { Lane = new TextureLane(material_property.conductor.Channel, 3) }),
                   _ => Seq(band),
               }).Strict() : supplied
           let bands = channels.Find(static band => band.Lane.Address == (material_property.color, 3))
               .Filter(_ => !values.Includes(material_property.opacity) && !channels.Exists(static band => band.Lane.Address == (material_property.opacity, 0)))
               .Fold(channels, static (held, alpha) => held.Add(alpha with { Lane = new TextureLane(material_property.opacity.Channel) }))
           let measured = bands.Map(static band => band.Lane.Channel.Property).Distinct()
               .Fold((Values: values, Planes: Seq<(material_property Property, PixelFrame Pixels)>()), (state, property) =>
                   MaterialMaps.Collected(state, (property, Plane(property, first.Pixels, bands, values, white))))
           from maps in MaterialMaps.Of(measured.Values, toHashMap(measured.Planes))
           let pitch = description.Pitch || images.Choose(static image => image.Metadata.Density).Find(static density => density > 0d).Map(static density => UnitsNet.Length.FromInches(1d / density))
           select (description with { Pitch = pitch }).Applied(maps, width);

    private static Fin<Seq<Band>> Decoded(TextureFile file, PixelFrame frame, FileMetadata metadata) {
        PixelFrame pixels = MaterialMaps.Measured(frame, file.Color, ColorEncoding.Srgb);
        return file.Lanes.Bind(lanes => lanes.Map(static (lane, index) => (Lane: lane, Index: index)).Traverse(component => {
            TextureLane lane = component.Lane;
            int index = component.Index;
            return (metadata.Fields.Find(lane.Component) || metadata.Fields.Find(lane.Field))
                .Match(Some: Range, None: () => lane.Limits(file.Color && index < 3).ToFin(Fault.Of(ImagingReason.Missing, lane.Component)))
                .Map(range => new Band(lane, range, i => float.Lerp(lane.Inverted ? range.High : range.Low, lane.Inverted ? range.Low : range.High, pixels.Block[4 * i + index])));
        }).As());

        static Fin<LevelRange> Range(string value)
            => Try.lift(() => JsonSerializer.Deserialize<ImmutableArray<float>>(value, JsonSerializerOptions.Strict)).Run()
                .MapFail(error => Fault.Of(ImagingReason.Malformed, value, inner: error))
                .Bind(pair => pair switch {
                    [var low, var high] when float.IsFinite(low) && float.IsFinite(high) && low <= high => Fin.Succ(new LevelRange(low, high)),
                    _ => Fault.Of(ImagingReason.Malformed, value),
                });
    }

    private static PixelFrame Plane(material_property property, PixelFrame shape, Seq<Band> bands, MaterialValues uniform, Option<float> white) {
        Vector4 initial = uniform.Texel.Values(property);
        Seq<Func<int, float>> components = toSeq(Enumerable.Range(0, 4)).Map(index => {
            Option<Band> source = bands.Find(band => band.Lane.Address == (property, index));
            return (property, index) switch {
                (material_property.color, 3) => (source || bands.Find(static band => band.Lane.Address == (material_property.opacity, 0))).Map(static band => band.At)
                    .IfNone(_ => initial.W),
                (material_property.emission, 3) => source.Map(static band => band.At)
                    .IfNone(_ => white.IfNone(uniform.Includes(property) || uniform.Components.Contains((int)property + index) ? initial.W : 1f)),
                _ => source.Map(static band => band.At).IfNone(_ => initial[index]),
            };
        }).Strict();
        return Composed(shape, new PixelContent.Values(), components, identity);
    }
}

