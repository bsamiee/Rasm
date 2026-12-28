using System.Collections.Generic;
using System.Globalization;
using System.IO.Compression;
using System.Numerics;
using System.Text.Json;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TextureSet : MaterialFormat {
    internal const string LayoutField = "material:texture";
    private const string RangePrefix = "material:";
    private static readonly string s_luminance = $"{RangePrefix}{material_property.emission.Channel.Inputs[1]}";
    private static readonly UnitsNet.Length s_repeat = UnitsNet.Length.FromMeters(1d);

    public TextureProfile Profile { get; init; } = TextureProfile.Separate;
    public Option<UnitsNet.Length> Width { get; init; }
    public Option<UnitsNet.Length> Relief { get; init; }

    public override string Name => "Texture set";

    public override Seq<string> Extensions => [".zip"];

    public override Seq<material_property> Properties => Profile.Properties.Bind(static property => property.Sources).Distinct().Strict();

    // --- [FIDELITY]

    public override Fin<Seq<PropertyFidelity>> Fidelity(MaterialMaps maps)
        => maps.Stored.Map(stored => material_texel.Stored.Map(static channel => channel.Property).Filter(stored.Matters)
            .Map(property => new PropertyFidelity($"{Profile.Name} textures", property, Rule(stored, property))).Strict());

    private FidelityRule Rule(MaterialMaps maps, material_property property) {
        Seq<TextureFile> files = Profile.Files.Filter(file => file.Channels.Exists(lane => lane.Channel.Property.Sources.Exists(source => source == property)
            && (lane.Channel.Property, property) is not (material_property.color, material_property.haze))).Strict();
        bool whole = Enumerable.Range(0, property.Channel.Lanes).All(lane => Profile.States(property, lane) || maps.Constant(property, lane) == Some(material_texel.Unformed.Values(property)[lane]));
        bool colored = files.Exists(static file => file.Channels.Exists(static lane => lane.Channel.Property is material_property.color));
        Option<string> held = Some(string.Join(", ", files.Map(static file => file.Suffix)));
        return (property, files.IsEmpty) switch {
            (material_property.height, _) when Raises(maps) && maps.Matters(material_property.coat_height) => new(Interchange.Fidelity.Dropped) {
                Reason = "A set moves the surface once, to the top of the coat. The body beneath keeps its relief in its normal map",
            },
            (material_property.coat_height, _) when Raises(maps) => new(Interchange.Fidelity.Kept) { As = held },
            (_, true) => new(Interchange.Fidelity.Dropped) { Reason = "No file of this set holds it" },
            _ when TextureProfile.Haze.Contains(property) && !Profile.States(property, 0) => TextureProfile.OneHighlight(property, held),
            _ when colored && maps.Mixed => new(Interchange.Fidelity.Approximated) { As = held, Reason = "One color stands for the metal and for the body beside it in a texel" },
            (material_property.emission, _) when !Profile.States(property, 3) => new(Interchange.Fidelity.Approximated) { As = held, Reason = "The picture says how the light spreads, and not how bright it is" },
            _ when colored || files.Exists(static file => file.Channels.Exists(static lane => lane.Channel.Derived)) || whole => new(Interchange.Fidelity.Kept) { As = held },
            _ => new(Interchange.Fidelity.Approximated) { As = held, Reason = "The files hold a part of it" },
        };
    }

    // --- [WRITING]

    public override IO<Seq<(string Name, BlobSource Source)>> Files(MaterialMaps maps, string file)
        => IO.lift(() => from profile in Profile.Validated
                         from stored in maps.Stored
                         select Holds(file)
                             ? Seq((file, (BlobSource)new BlobSource.Writer(stream => Archived(stream, Packed(stored, Path.GetFileNameWithoutExtension(file))))))
                             : Packed(stored, file).Map(picture => ($"{file}/{picture.Name}", (BlobSource)new BlobSource.Writer(picture.Write))).Strict());

    private static IO<Unit> Archived(Stream stream, Seq<(string Name, Func<Stream, IO<Unit>> Write)> files)
        => use(() => new ZipArchive(stream, ZipArchiveMode.Create, leaveOpen: true))
            .Bind(archive => files.IterM(file => use(() => archive.CreateEntry(file.Name, CompressionLevel.NoCompression).Open()).Bind(file.Write).Bracket())).Bracket();

    private bool Raises(MaterialMaps maps) => maps.States(material_property.coat_height) && Profile.States(material_property.height, 0) && !Profile.States(material_property.coat_height, 0);

    private Seq<(string Name, Func<Stream, IO<Unit>> Write)> Packed(MaterialMaps maps, string stem) {
        bool raised = Raises(maps);
        LaneRange light = maps.Range(material_property.emission);
        Option<float> white = Some(light.Most.W).Filter(_ => maps.States(material_property.emission) && !Profile.States(material_property.emission, 3) && Profile.States(material_property.emission, 0));
        Seq<TextureFile> needed = Profile.Files.Filter(file => file.Channels.Exists(lane => lane.Channel.Property.Sources.Exists(source => Profile.OmitUniform ? maps.Varies(source) : maps.States(source)))).Strict();
        Seq<(MaterialChannel Channel, int Lane, float Value)> stated = MaterialExr.Constants(maps).Filter(row => !(Profile.Joins && TextureProfile.Haze.Contains(row.Channel.Property))).Strict();
        Map<string, string> fields = white.Fold(MaterialExr.Fields(maps, stated), static (held, level) => held.AddOrUpdate(s_luminance, level.ToString("R", CultureInfo.InvariantCulture)));
        return (needed.IsEmpty ? Profile.Files.Take(1) : needed).Map(file => {
            PackedTexture texture = new(file, maps,
                (file.Channels.Bind(static lane => lane.Channel.Property.Sources) + (raised ? Seq(material_property.coat_height) : Seq<material_property>())).Distinct().Strict(), Folded,
                file.Channels.Map((lane, index) => lane.Limits(file.Color && index < 3).IfNone(() => {
                    LaneRange range = maps.Range(raised && lane.Channel.Property is material_property.height ? material_property.coat_height : lane.Channel.Property);
                    return new LevelRange(range.Least[lane.Index], range.Most[lane.Index]);
                })).Strict());
            FileMetadata metadata = FileMetadata.Empty with {
                Density = maps.Pitch.Map(static pitch => 1d / (double)pitch.Inches),
                Fields = fields.AddOrUpdate(LayoutField, JsonSerializer.Serialize(file, TextureListing.Json)).AddOrUpdateRange(texture.Spans),
            };
            return (file.FileName(stem), (Func<Stream, IO<Unit>>)(stream => texture.Write(metadata, stream)));
        }).Strict();

        material_texel Folded(material_texel texel) {
            Vector4 emission = texel.surface.emission.AsVector4();
            return texel with {
                height = raised ? texel.coat_height : texel.height,
                surface = texel.surface with { emission = white.Map(level => MaterialX.Dimmed(emission, level)).IfNone(emission).AsVector128() },
            };
        }
    }

    // --- [READING]

    public override IO<Seq<MaterialImport>> Read(string path)
        => from files in IO.lift(() => Directory.Exists(path)
               ? toSeq(Directory.EnumerateFiles(path, "*", new EnumerationOptions { RecurseSubdirectories = true, MaxRecursionDepth = 2 })).Strict() : Seq(path))
           from matches in Match(files)
           from read in Read(matches)
           select read;

    public static IO<Seq<TextureMatch>> Match(Seq<string> files) => TextureMatch.Of(files);

    public IO<Seq<MaterialImport>> Read(Seq<TextureMatch> matches)
        => from read in toSeq(matches.GroupBy(static match => match.Material, StringComparer.OrdinalIgnoreCase)).MapM(files => Read(files.Key, TextureMatch.Chosen(toSeq(files).Strict())))
           let found = read.Somes().Strict()
           from any in IO.lift(Fault.Unless(!found.IsEmpty, ImagingReason.Missing, string.Join(", ", matches.Map(static match => match.Label))))
           select found;

    private IO<Option<MaterialImport>> Read(string name, (Seq<TextureMatch> Kept, Seq<TextureMatch> Left) files)
        => files.Kept.IsEmpty ? IO.pure(Option<MaterialImport>.None)
            : from pictures in files.Kept.MapM(static match => match.Opened)
              from read in IO.lift(() => Assembled(pictures))
              let flat = pictures.Filter(picture => picture.Holds(material_property.height) && !read.Maps.States(material_property.height)).Map(static picture => picture.Match)
              select Some(new MaterialImport(name, read.Maps, (files.Left + flat).Map(static match => match.Label).Strict()) { AssumedWidth = read.Assumed });

    private Fin<(MaterialMaps Maps, Option<UnitsNet.Length> Assumed)> Assembled(Seq<TexturePicture> pictures) {
        PixelFrame largest = pictures.Map(static picture => picture.Values).Fold(pictures[0].Values, static (held, next) => (long)next.Size.Width * next.Size.Height > (long)held.Size.Width * held.Size.Height ? next : held);
        Map<string, string> fields = pictures.Fold(Map<string, string>(), static (held, picture) => held.AddOrUpdateRange(picture.Match.Metadata.Fields.ToSeq()));
        return from description in MaterialExr.Read(fields.Filter(static (key, value) => key is not LayoutField && !string.Equals(key, s_luminance, StringComparison.Ordinal)
                   && !(key.StartsWith(RangePrefix, StringComparison.Ordinal) && Span(value).IsSome)))
               let share = Relief.IsSome || pictures.Exists(static picture => picture.Match.Evidence is TextureEvidence.Stated && picture.Holds(material_property.height))
                   ? Option<float>.None : PictureReading.Relief(pictures)
               let stated = Width || description.Pitch.Map(pitch => pitch * largest.Extent.Width)
               let assumed = share.Filter(_ => stated.IsNone).Map(static _ => s_repeat)
               let width = stated || assumed
               let relief = Relief.Map(static height => Raised((float)height.Meters)) || share.Bind(ratio => width.Map(across => Raised(ratio * (float)across.Meters)))
               let edges = (description.Across.IfNone(WrapMode.Periodic), description.Down.IfNone(WrapMode.Periodic))
               let parts = toSeq((pictures.Bind(picture => picture.Parts(largest.Size, edges, relief)) + pictures.Bind(picture => picture.Cutout(largest.Size, edges))).DistinctBy(static part => part.Lane.Address)).Strict()
               from laid in Formed(parts, description, fields.Find(s_luminance).Bind(MaterialExpression.Parsed).Map(static value => value.X), largest)
               select laid.Placement is MapPlacement.Tile tile ? (laid with { Placement = tile with { Width = width } }, assumed) : (laid, Option<UnitsNet.Length>.None);

        static LevelRange Raised(float height) => height < 0f ? new LevelRange(-height, 0f) : new LevelRange(0f, height);
    }

    private static Fin<MaterialMaps> Formed(Seq<TexturePart> parts, MaterialExr.Description description, Option<float> luminance, PixelFrame shape) {
        MaterialValues stated = description.Values;
        bool Gives(material_property property, int index) => parts.Exists(part => part.Lane.Address == (int)property + index);
        bool metallic = stated.Includes(material_property.base_metalness) || Gives(material_property.base_metalness, 0);
        bool divided = !metallic && Gives(material_property.@base, 0) && Gives(material_property.specular, 0);
        ImmutableArray<(material_property Property, Vector4 Absent, ImmutableArray<TexturePart> Parts, Option<Derivation> Derived)> given = [
            .. parts.GroupBy(static part => part.Lane.Channel.Property).OrderBy(static group => group.Key)
                .Select(group => (group.Key, Absent(group.Key), group.ToImmutableArray(), Optional(MaterialTexels.Derivations.GetValueOrDefault(group.Key)))),
        ];
        Seq<material_property> written = [
            .. toSeq(given).Bind(row => row.Derived.Match(Some: derived => derived.Inverse.Map(static inverse => inverse.Property).Filter(Lands), None: () => Seq(row.Property)))
                .Filter(property => !(divided && property is material_property.specular) && !(metallic && Gives(material_property.@base, 0) && property is material_property.base_metalness)),
            .. divided ? Seq(material_property.conductor) : [],
        ];
        return MaterialMaps.Of(shape.Extent, shape.Window, written, Texel).Bind(maps => description.Completed(maps, written));

        bool Lands(material_property property) => property switch {
            material_property.conductor => metallic,
            material_property.geometry_opacity => parts.Exists(static part => part.Lane is { Channel.Property: material_property.color, Index: 3 }),
            _ => true,
        };

        Vector4 Absent(material_property property) => property.Channel switch {
            { Property: material_property.emission } => stated.Texel.Values(property) with { W = luminance.IfNone(1f) },
            { Color: true, Lanes: 4 } when property.Channel.Derived || !stated.Includes(property) => stated.Texel.Values(property) with { W = 1f },
            _ => stated.Texel.Values(property),
        };

        material_texel Texel(int index) {
            material_texel texel = stated.Texel;
            foreach ((material_property property, Vector4 absent, ImmutableArray<TexturePart> lanes, Option<Derivation> derived) in given) {
                Vector4 value = lanes.Aggregate(absent, (held, part) => held.WithElement(part.Lane.Index, part.At(index)));
                texel = derived.Match(
                    Some: found => found.Inverse.Filter(row => Lands(row.Property)).Fold(texel, (held, row) => held.With(row.Property, row.Value(held, value))),
                    None: () => texel.With(property, value));
            }

            return divided ? Parted(texel) : texel;
        }

        static material_texel Parted(material_texel texel) {
            (Vector3 color, float metalness) = MetallicRoughness.Divided(texel.surface.@base.AsVector3(), texel.surface.specular.AsVector3());
            return texel.With(material_property.@base, new Vector4(color, 1f)).With(material_property.conductor, new Vector4(color, metalness))
                .With(material_property.specular, material_texel.Unformed.Values(material_property.specular));
        }
    }

    internal static string RangeField(TextureLane lane) => string.Create(CultureInfo.InvariantCulture, $"{RangePrefix}{lane.Channel.Exchange}.{lane.Index}");

    internal static Option<LevelRange> Span(string text)
        => text is ['[', .. var inner, ']'] ? MaterialExpression.Parsed(inner).Filter(_ => inner.Count(static letter => letter is ',') is 1).Map(static pair => new LevelRange(pair.X, pair.Y)) : None;
}

internal sealed record PackedTexture(TextureFile File, MaterialMaps Maps, Seq<material_property> Sources, Func<material_texel, material_texel> Folded, Seq<LevelRange> Ranges) {
    private readonly ImmutableArray<(material_property Property, int Index, float Gain, float Offset)> _lanes = [.. File.Channels.Map((lane, index) => {
        (float low, float high) = Ranges[index];
        float gain = high > low ? (lane.Inverted ? -1f : 1f) / (high - low) : 0f;
        return (lane.Channel.Property, lane.Index, gain, (lane.Inverted ? 1f : 0f) - (low * gain));
    })];

    internal IO<Unit> Write(FileMetadata metadata, Stream stream) => new ImageFile.Png(Pixels, File.Depth, File.Channels.Count is 4).Write(metadata, stream);

    internal Seq<(string, string)> Spans => File.Channels.Map((lane, index) => (TextureSet.RangeField(lane), string.Create(CultureInfo.InvariantCulture, $"[{Ranges[index].Low}, {Ranges[index].High}]"))).Strict();

    private PixelStream Pixels {
        get {
            PixelContent content = File.Color ? new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb) : new PixelContent.Values();
            Func<Vector4, Vector4> encode = content.Encoding.Map(ColorEncoding.LinearSrgb.Transform).IfNone(identity);
            return Maps.Stream(content, Sources[0], Sources.Tail, (texel, _) => encode(Packed(Folded(texel))));
        }
    }

    private Vector4 Packed(material_texel texel) {
        return new Vector4(At(0), At(int.Min(1, _lanes.Length - 1)), At(int.Min(2, _lanes.Length - 1)), _lanes.Length is 4 ? At(3) : 1f);

        float At(int index) {
            (material_property property, int lane, float gain, float offset) = _lanes[index];
            return float.Clamp((texel.Values(property)[lane] * gain) + offset, 0f, 1f);
        }
    }
}
