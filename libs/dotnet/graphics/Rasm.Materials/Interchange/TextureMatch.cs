using System.Collections.Generic;
using System.ComponentModel;
using System.IO.Compression;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.RegularExpressions;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;
using Rasm.Traversals;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TextureEvidence { Stated, Named, Measured }

public sealed record TextureMatch(string Path, string Material) {
    private const string Archive = ".zip";

    public Option<string> Layer { get; init; }
    public Option<TextureFile> File { get; init; }
    public TextureEvidence Evidence { get; init; }
    internal FileMetadata Metadata { get; init; } = FileMetadata.Empty;
    internal int Resolution { get; init; }
    internal Seq<TextureLane> Assumed { get; init; }
    private Option<ReadOnlyMemory<byte>> Data { get; init; }
    private string Folder { get; init; } = "";

    internal string Label => Layer.Match(Some: layer => $"{System.IO.Path.GetFileName(Path)}: {layer}", None: () => System.IO.Path.GetFileName(Path));

    internal IO<TexturePicture> Opened => Picture(File.Exists(static file => file.Color)).Map(values => new TexturePicture(this, values));

    private IO<PixelFrame> Picture(bool color)
        => PictureFile.Read(new(Path, Data), Layer, values: !color).Map(pixels => MaterialMaps.Measured(pixels, color, ColorEncoding.Srgb));

    // --- [RECOGNITION]

    internal static IO<Seq<TextureMatch>> Of(Seq<string> files)
        => from held in files.Distinct().MapM(static file => file.EndsWith(Archive, StringComparison.OrdinalIgnoreCase) ? Entries(file) : IO.pure(Seq(new TextureMatch(file, "") {
            Folder = System.IO.Path.GetFileName(System.IO.Path.GetDirectoryName(System.IO.Path.GetFullPath(file))) ?? "",
        })))
           from layered in held.Flatten().Filter(static match => PictureFile.Extensions.Contains(System.IO.Path.GetExtension(match.Path))).MapM(static match => match.Layers)
           from read in Named(layered.Flatten().Strict()).MapM(static match => match.File.IsSome && match.Assumed.IsEmpty ? IO.pure(match)
               : +(match.Picture(color: false).Map(match.Measured) | @catch(static error => !error.Is(Errors.Cancelled), _ => IO.pure(match))))
           select Joined(read);

    private static IO<Seq<TextureMatch>> Entries(string path)
        => IO.liftAsync(async env => {
            await using ZipArchive archive = await ZipFile.OpenAsync(path, ZipArchiveMode.Read, env.Token).ConfigureAwait(false);
            ImmutableArray<TextureMatch>.Builder entries = ImmutableArray.CreateBuilder<TextureMatch>();
            foreach (ZipArchiveEntry entry in archive.Entries.Where(static entry => !entry.Name.StartsWith("._", StringComparison.Ordinal) && PictureFile.Extensions.Contains(System.IO.Path.GetExtension(entry.Name)))) {
                byte[] data = new byte[entry.Length];
                await using Stream stream = await entry.OpenAsync(env.Token).ConfigureAwait(false);
                await stream.ReadExactlyAsync(data, env.Token).ConfigureAwait(false);
                entries.Add(new TextureMatch(entry.FullName, "") { Data = Some((ReadOnlyMemory<byte>)data), Folder = System.IO.Path.GetFileNameWithoutExtension(path) });
            }

            return toSeq(entries.DrainToImmutable());
        });

    private IO<Seq<TextureMatch>> Layers
        => PictureFile.Open(new(Path, Data), image =>
            from layers in Path.EndsWith(ImageFormat.Exr.Extension, StringComparison.OrdinalIgnoreCase) ? image.Layers : IO.pure(Seq<string>())
            let match = this with { Metadata = image.Metadata }
            select layers.Count > 1 ? layers.Map(layer => match with { Layer = Some(layer) }).Strict() : Seq(match));

    private static Seq<TextureMatch> Named(Seq<TextureMatch> matches) {
        Seq<(TextureMatch Match, TextureName Name)> read = matches.Map(static match => (match, TextureName.Of(match.Layer.IfNone(() => System.IO.Path.GetFileNameWithoutExtension(match.Path))))).Strict();
        ILookup<string, string> following = read.Bind(static row => row.Name.Following).ToLookup(static row => row.Lead, static row => row.Next, StringComparer.OrdinalIgnoreCase);
        ILookup<string, (TextureMatch Match, TextureName Name, Option<TextureFile> Stated, Option<TextureKnown> Found)> sets = read.Map(row => (row.Match, row.Name,
                Stated: row.Match.Metadata.Fields.Find(TextureSet.LayoutField).Bind(static layout => Optional(JsonSerializer.Deserialize<TextureFile>(layout, TextureListing.Json))), Found: row.Name.Found(following)))
            .ToLookup(static row => row.Found.Map(static found => found.Material).IfNone(row.Name.Whole), StringComparer.OrdinalIgnoreCase);
        return toSeq(sets).Bind(static set => {
            Seq<TextureFile> told = toSeq(set).Choose(static row => row.Stated || row.Found.Map(static found => found.File)).Strict();
            bool both = Seq(material_property.@base, material_property.geometry_normal).ForAll(property => told.Exists(file => file.Channels.Exists(lane => lane.Stored.Property == property)));
            bool spelled = both || set.Any(static row => row.Stated.IsSome || row.Found.Exists(static found => found.Letters is 0));
            return toSeq(set).Map(row => {
                Option<TextureKnown> found = row.Found.Filter(held => held.Letters switch { 0 => true, 1 => both, _ => spelled });
                string material = row.Match.Layer.IsSome ? System.IO.Path.GetFileNameWithoutExtension(row.Match.Path) : found.Map(static held => held.Material).IfNone(row.Name.Whole);
                return row.Match with {
                    Material = material.Length > 0 ? material : row.Match.Folder,
                    Resolution = row.Name.Resolution,
                    File = row.Stated || found.Map(static held => held.File),
                    Evidence = row.Stated.IsSome ? TextureEvidence.Stated : TextureEvidence.Named,
                    Assumed = found.Filter(_ => row.Stated.IsNone).Map(static held => held.Assumed).IfNone([]),
                };
            });
        }).Strict();
    }

    private TextureMatch Measured(PixelFrame picture) {
        TextureMatch read = File.IsSome ? this : PictureReading.Kind(picture).Match(
            Some: kind => this with { File = Some(kind.File), Assumed = kind.Assumed, Evidence = TextureEvidence.Measured }, None: () => this);
        return read.Assumed.IsEmpty ? read : PictureReading.PointsDown(picture).Match(Some: read.Facing, None: () => read);
    }

    private TextureMatch Facing(bool down) => this with {
        Assumed = [],
        File = File.Map(file => down
            ? file with { Channels = file.Channels.Map(lane => Assumed.Exists(held => held == lane) ? lane with { Inverted = !lane.Inverted } : lane).Strict() } : file),
    };

    private static Seq<TextureMatch> Joined(Seq<TextureMatch> matches) {
        Seq<TextureMatch> known = matches.Filter(static match => match.File.IsSome && match.Evidence is not TextureEvidence.Measured).Strict();
        bool down = known.Exists(static match => match.File.Exists(TextureName.PointsDown));
        return matches.Map(match => (match.Assumed.IsEmpty ? match : match.Facing(down)) with {
            Material = known.Exists(held => string.Equals(held.Material, match.Material, StringComparison.OrdinalIgnoreCase)) ? match.Material
                : known.Find(held => match.Material.StartsWith(held.Material, StringComparison.OrdinalIgnoreCase)).Map(static held => held.Material).IfNone(known.IsEmpty ? match.Folder : match.Material),
        }).Strict();
    }

    internal static (Seq<TextureMatch> Kept, Seq<TextureMatch> Left) Chosen(Seq<TextureMatch> matches)
        => toSeq(matches.OrderBy(static match => match.Evidence).ThenBy(static match => match.File.Exists(static file => file.Channels.Exists(static lane => lane.Inverted)))
                .ThenByDescending(static match => match.Resolution).ThenBy(static match => ImageFormat.Of(match.Path) == Some(ImageFormat.Jpeg)))
            .Fold((Kept: Seq<TextureMatch>(), Left: Seq<TextureMatch>()), static (held, match) => match.File.Exists(file => file.Channels.Exists(lane =>
                !held.Kept.Exists(kept => kept.File.Exists(other => other.Channels.Exists(peer => peer.Address == lane.Address)))))
                    ? (held.Kept.Add(match), held.Left) : (held.Kept, held.Left.Add(match)));
}

internal sealed record TexturePart(TextureLane Lane, LevelRange Range, int Component, Func<int, Vector4> Sample) {
    internal float At(int index) => float.Clamp(float.Lerp(Range.Low, Range.High, Sample(index)[Component]), Lane.Channel.Least, Lane.Channel.Most);
}

internal sealed record TexturePicture(TextureMatch Match, PixelFrame Values) {
    internal Seq<TexturePart> Parts(PixelExtent size, (WrapMode Across, WrapMode Down) edges, Option<LevelRange> relief) {
        Func<int, Vector4> sample = MaterialMaps.Resized(Values, size, edges, !Match.File.Exists(static file => file.Channels.Exists(static lane => lane.Channel.Transform is material_transform.identity)));
        return Match.File.ToSeq().Bind(file => file.Channels.Map((lane, index) => (
                Match.Metadata.Fields.Find(TextureSet.RangeField(lane)).Bind(TextureSet.Span) || lane.Limits(file.Color && index < 3) || relief.Filter(_ => lane.Channel.Property is material_property.height))
            .Filter(_ => lane.Channel.Property is not material_property.visibility || Values.Bounds.High[index] > 0f)
            .Map(range => new TexturePart(lane, lane.Inverted ? new LevelRange(range.High, range.Low) : range, index, sample))).Somes()).Strict();
    }

    internal bool Holds(material_property property) => Match.File.Exists(file => file.Channels.Exists(lane => lane.Channel.Property == property));

    internal Seq<TexturePart> Cutout(PixelExtent size, (WrapMode Across, WrapMode Down) edges)
        => Match.File.Exists(static file => file.Channels.Exists(static lane => lane is { Channel.Property: material_property.color, Index: 0 })) && Values.Bounds.Low.W < 1f
            ? [new TexturePart(new TextureLane(material_property.color.Channel, 3), new LevelRange(0f, 1f), 3, MaterialMaps.Resized(Values, size, edges))] : [];
}

internal sealed record TextureKnown(TextureFile File, Seq<TextureLane> Assumed, [property: Description("Letters that each stand for a channel, 0 where a word or capitals say it")] int Letters, string Material);

internal sealed partial record TextureName(Seq<(string Text, int Start, bool Alone)> Words, string Text) {
    private static readonly FrozenDictionary<string, (TextureFile File, Seq<TextureLane> Assumed)> s_named = TextureListing.Current.FileNames.Values
        .SelectMany(static kind => (kind.Names + kind.FinalLetters).Map(name => (File: new TextureFile(name, kind.Channels) { Color = kind.Color }, kind.Assumed)))
        .Concat(TextureProfile.OpenPbr.Files.Map(static file => (File: file, Assumed: Seq<TextureLane>())))
        .DistinctBy(static row => Bare(row.File), StringComparer.Ordinal).ToFrozenDictionary(static row => Bare(row.File), StringComparer.Ordinal);

    private static readonly Seq<(string Letters, TextureLane Lane)> s_packed = toSeq(TextureListing.Current.PackedLetters.OrderByDescending(static row => row.Key.Length)).Map(static row => (row.Key, row.Value)).Strict();

    private static readonly FrozenSet<string> s_down = Suffixes(down: true).Except(Suffixes(down: false), StringComparer.Ordinal).ToFrozenSet(StringComparer.Ordinal);

    [GeneratedRegex(@"\p{Lu}+(?!\p{Ll})|\p{Lu}?\p{Ll}+|\d+", RegexOptions.CultureInvariant)]
    private static partial Regex Word { get; }

    [GeneratedRegex(@"(?:[\s_.\-]*(?:\d{1,2}k|jpe?g|png|exr|tiff?|tga|\d{1,2}bit))+$", RegexOptions.CultureInvariant | RegexOptions.IgnoreCase)]
    private static partial Regex Size { get; }

    internal int Resolution => Words.Zip(Words.Tail).Find(static pair => string.Equals(pair.Second.Text, "k", StringComparison.OrdinalIgnoreCase)).Bind(static pair => parseInt(pair.First.Text)).IfNone(0);

    internal string Whole => Bare(Text);

    internal Seq<(string Lead, string Next)> Following
        => toSeq(Enumerable.Range(1, int.Max(0, Words.Count - 1))).Filter(end => char.IsLetter(Words[end].Text[0])).Map(end => (Joined(0, end), Words[end].Text)).Strict();

    internal static TextureName Of(string text)
        => new(toSeq(Word.Matches(text)).Map(match => (match.Value, match.Index, Alone: (match.Index is 0 || !char.IsLetterOrDigit(text[match.Index - 1]))
            && (match.Index + match.Length == text.Length || !char.IsLetterOrDigit(text[match.Index + match.Length])))).Strict(), text);

    internal static bool PointsDown(TextureFile file) => s_down.Contains(Bare(file));

    internal Option<TextureKnown> Found(ILookup<string, string> following) {
        return toSeq(from first in Enumerable.Range(0, Words.Count)
                     from count in Enumerable.Range(1, Words.Count - first)
                     from kind in Kind(first, count).ToSeq()
                     where !(first is 0 && Parts(count)) && !(kind.File.Channels.Exists(lane => lane.Channel != kind.File.Channels[0].Channel) && Enumerable.Range(first + 1, count - 1).Any(Parts))
                     orderby first + count descending, count descending
                     select new TextureKnown(kind.File, kind.Assumed, kind.Letters, Material(first, count))).Head;

        bool Parts(int end) => Words.At(end).Exists(next => char.IsLetter(next.Text[0]) && following[Joined(0, end)].Any(other => !string.Equals(other, next.Text, StringComparison.OrdinalIgnoreCase)));
    }

    private Option<(TextureFile File, Seq<TextureLane> Assumed, int Letters)> Kind(int first, int count) {
        (string text, (string spelled, int start, bool alone)) = (Joined(first, count), Words[first]);
        return text.Length is 1
            ? Listed(text, 1).Filter(_ => alone && Bare(Text[(start + 1)..]).Length is 0)
            : Listed(text, 0) || Listed(text.Length > 4 && text.EndsWith("map", StringComparison.Ordinal) ? text[..^3] : "", 0)
                || Packed(text).Filter(lanes => count is 1 && (alone || spelled.All(char.IsUpper)) && lanes.Count is 3 or 4 && lanes.Exists(static lane => lane.Stored.Property is material_property.specular_roughness)
                    && lanes.Map(static lane => lane.Address).Distinct().Count == lanes.Count)
                    .Map(lanes => (File: new TextureFile(text, lanes.Strict()), Assumed: Seq<TextureLane>(), Letters: spelled.All(char.IsUpper) ? 0 : text.Length));

        static Option<(TextureFile File, Seq<TextureLane> Assumed, int Letters)> Listed(string term, int letters)
            => s_named.TryGetValue(term, out (TextureFile File, Seq<TextureLane> Assumed) found) ? Some((found.File, found.Assumed, letters)) : None;

        static Option<Seq<TextureLane>> Packed(string rest) => rest.Length is 0 ? Some(Seq<TextureLane>())
            : s_packed.Find(row => rest.StartsWith(row.Letters, StringComparison.Ordinal)).Bind(row => Packed(rest[row.Letters.Length..]).Map(lanes => row.Lane.Cons(lanes)));
    }

    private static IEnumerable<string> Suffixes(bool down)
        => TextureProfile.Listed.Values.Where(profile => down == profile.Files.Exists(static file => file.Channels.Exists(static lane => lane is { Inverted: true, Channel.Property: material_property.geometry_normal })))
            .SelectMany(static profile => profile.Files.Map(Bare));

    private string Joined(int first, int count) => string.Concat(Words.Skip(first).Take(count).Map(static word => word.Text)).ToLowerInvariant();

    private string Material(int first, int count) {
        string before = Bare(Text[..Words[first].Start]);
        return before.Length > 0 ? before : Bare(Words.At(first + count).Map(word => Text[word.Start..]).IfNone(""));
    }

    private static string Bare(string text) => Size.Replace(text.Trim(' ', '_', '-', '.'), "").Trim(' ', '_', '-', '.');

    private static string Bare(TextureFile file) => file.Suffix.Replace("_", "", StringComparison.Ordinal).ToLowerInvariant();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PictureReading {
    private const int Cells = 512;

    private sealed record Coarse(ImmutableArray<Vector4> Values, int Across, int Down, float Aspect) {
        internal static Coarse Of(PixelFrame picture) {
            (int across, int down) = (int.Min(Cells, picture.Size.Width), int.Min(Cells, picture.Size.Height));
            return new([.. ParallelEnumerable.Range(0, across * down).AsOrdered().Select(index => Mean(index % across, index / across))], across, down, (float)picture.Size.Height / picture.Size.Width);

            Vector4 Mean(int x, int y) {
                (int left, int right) = (Edge(x, across, picture.Size.Width), Edge(x + 1, across, picture.Size.Width));
                (int top, int bottom) = (Edge(y, down, picture.Size.Height), Edge(y + 1, down, picture.Size.Height));
                Vector4 sum = Vector4.Zero;
                foreach (Vector4 texel in picture.View.Span[top..bottom, left..right])
                    sum += texel;
                return sum / ((right - left) * (bottom - top));
            }

            static int Edge(int cell, int cells, int size) => (int)((long)cell * size / cells);
        }

        internal Vector2 Slope(int x, int y) {
            Vector4 normal = (this[x, y] * 2f) - Vector4.One;
            return new Vector2(-normal.X, normal.Y) / float.Max(normal.Z, 0.05f);
        }

        internal Vector4 this[int x, int y] => Values[(y * Across) + x];

        internal (float Together, float First, float Second) Compared(Func<int, int, (Vector2 First, Vector2 Second)> pair) {
            Vector3 whole = ParallelEnumerable.Range(1, int.Max(0, Down - 2)).Select(y => Enumerable.Range(1, int.Max(0, Across - 2)).Aggregate(Vector3.Zero, (sum, x) => {
                (Vector2 first, Vector2 second) = pair(x, y);
                return sum + new Vector3(Vector2.Dot(first, second), first.LengthSquared(), second.LengthSquared());
            })).Aggregate(Vector3.Zero, static (held, next) => held + next);
            return (whole.X, whole.Y, whole.Z);
        }
    }

    internal static Option<(TextureFile File, Seq<TextureLane> Assumed)> Kind(PixelFrame picture) {
        Coarse coarse = Coarse.Of(picture);
        float faced = coarse.Values.Average(static texel => float.Abs(((texel.AsVector3() * 2f) - Vector3.One).Length() - 1f) + (texel.Z < 0.5f ? 1f : 0f));
        float chroma = coarse.Values.Average(static texel => float.Max(texel.X, float.Max(texel.Y, texel.Z)) - float.Min(texel.X, float.Min(texel.Y, texel.Z)));
        return (faced, chroma) switch {
            ( < 0.1f, _) => TextureFile.Of(material_property.geometry_normal).Head.Map(static file => (File: file, Assumed: Seq(file.Channels[1]))),
            (_, > 0.02f) => TextureFile.Of(material_property.color).Head.Map(static file => (File: file, Assumed: Seq<TextureLane>())),
            _ => None,
        };
    }

    internal static Option<bool> PointsDown(PixelFrame picture) {
        Coarse normals = Coarse.Of(picture);
        (float together, float across, float down) = normals.Compared((x, y) => (
            new Vector2(normals.Slope(x, y + 1).X - normals.Slope(x, y - 1).X, 0f), new Vector2(normals.Slope(x + 1, y).Y - normals.Slope(x - 1, y).Y, 0f)));
        float share = together / float.Max(float.Sqrt(across * down), float.Epsilon);
        return float.Abs(share) > 0.02f ? Some(share < 0f) : None;
    }

    internal static Option<float> Relief(Seq<TexturePicture> pictures)
        => (pictures.Find(static picture => picture.Holds(material_property.geometry_normal)), pictures.Find(static picture => picture.Holds(material_property.height))).Apply(static (normals, heights) => {
            bool down = normals.Match.File.Exists(static file => file.Channels.Exists(static lane => lane.Inverted));
            Coarse facing = Coarse.Of(normals.Values);
            Coarse raised = Coarse.Of(new PixelFrame(default, normals.Values.Size, normals.Values.Size, new PixelContent.Values(), block => {
                Func<int, Vector4> sample = MaterialMaps.Resized(heights.Values, normals.Values.Size, (WrapMode.Periodic, WrapMode.Periodic));
                Span<Vector4> texels = MemoryMarshal.Cast<float, Vector4>(block);
                for (int index = 0; index < texels.Length; index++)
                    texels[index] = sample(index);
            }));
            int component = heights.Match.File.Bind(static file => file.Channels.Map(static (lane, index) => (lane, index)).Find(static row => row.lane.Channel.Property is material_property.height))
                .Map(static row => row.index).IfNone(0);
            (float together, float slopes, float steps) = facing.Compared((x, y) => (facing.Slope(x, y) * new Vector2(1f, down ? -1f : 1f), new Vector2(
                (raised[x + 1, y] - raised[x - 1, y])[component] * raised.Across / 2f, (raised[x, y + 1] - raised[x, y - 1])[component] * raised.Down / (2f * raised.Aspect))));
            return (Share: together / float.Max(steps, float.Epsilon), Alike: together / float.Max(float.Sqrt(slopes * steps), float.Epsilon));
        }).As().Filter(static found => float.Abs(found.Alike) > 0.2f).Map(static found => found.Share);
}
