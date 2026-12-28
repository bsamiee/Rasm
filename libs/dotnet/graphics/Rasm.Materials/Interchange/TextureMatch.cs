using System.Collections.Generic;
using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;
using Rasm.Traversals;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A picture and what it was taken for")]
public sealed record TextureMatch(string Source, [property: Description("Pictures with one name make one material")] string Material) {
    private const string Archive = ".zip";

    [Description("Layer of a file that holds several")]
    public Option<string> Layer { get; init; }

    [Description("What its channels hold, none where nothing tells")]
    public Option<TextureFile> Format { get; init; }

    [Description("Told by its pixels alone, so worth a look")]
    public bool IsMeasured { get; init; }

    internal FileMetadata Metadata { get; init; } = FileMetadata.Empty;
    internal int Resolution { get; init; }
    internal Seq<TextureLane> Assumed { get; init; }
    private Option<ReadOnlyMemory<byte>> Data { get; init; }
    private string Folder { get; init; } = "";

    internal string Label => Layer.Match(Some: layer => $"{Path.GetFileName(Source)}: {layer}", None: () => Path.GetFileName(Source));

    internal bool IsStated => Lanes.Exists(static lane => lane.Range.IsSome);

    internal Seq<TextureLane> Lanes => Format.ToSeq().Bind(static file => file.Channels);

    internal bool Holds(MaterialProperty property) => Lanes.Exists(lane => lane.Property == property);

    internal IO<TexturePicture> Opened => Picture(Format.Exists(static file => file.Color)).Map(values => new TexturePicture(this, values));

    private IO<PixelFrame> Picture(bool color)
        => PictureFile.Read(new(Source, Data), Layer, values: !color).Map(pixels => MaterialMaps.Measured(pixels, color, ColorEncoding.Srgb));

    // --- [RECOGNITION]

    internal static IO<Seq<TextureMatch>> Of(Seq<string> files)
        => from held in files.Distinct().MapM(static file => file.EndsWith(Archive, StringComparison.OrdinalIgnoreCase) ? Entries(file) : IO.pure(Seq(new TextureMatch(file, "") {
            Folder = Path.GetFileName(Path.GetFullPath(Path.Combine(file, ".."))),
        })))
           from layered in held.Flatten().Filter(static match => PictureFile.Extensions.Contains(Path.GetExtension(match.Source))).MapM(static match => match.Layers)
           from read in Named(layered.Flatten().Strict()).MapM(static match => match.Format.IsSome && match.Assumed.IsEmpty ? IO.pure(match)
               : match.Picture(color: false).Map(match.Measured) | @catch(static error => !error.Is(Errors.Cancelled), _ => IO.pure(match)))
           select Joined(read);

    private static IO<Seq<TextureMatch>> Entries(string path)
        => UsdPackage.Entries(() => File.OpenRead(path), static entry => !entry.Name.StartsWith("._", StringComparison.Ordinal) && PictureFile.Extensions.Contains(Path.GetExtension(entry.Name)))
            .Map(files => files.Map(file => new TextureMatch(file.Name, "") { Data = Some((ReadOnlyMemory<byte>)file.Data), Folder = Path.GetFileNameWithoutExtension(path) }).Strict());

    private IO<Seq<TextureMatch>> Layers
        => PictureFile.Open(new(Source, Data), image =>
            from layers in Source.EndsWith(ImageFormat.Exr.Extension, StringComparison.OrdinalIgnoreCase) ? image.Layers : IO.pure(Seq<string>())
            let match = this with { Metadata = image.Metadata }
            select layers.Count > 1 ? layers.Map(layer => match with { Layer = Some(layer) }).Strict() : Seq(match));

    private static Seq<TextureMatch> Named(Seq<TextureMatch> matches) {
        Seq<(TextureMatch Match, TextureName Name)> read = matches.Map(static match => (match, TextureName.Of(match.Layer.IfNone(() => Path.GetFileNameWithoutExtension(match.Source))))).Strict();
        ILookup<string, string> following = read.Bind(static row => row.Name.Following).ToLookup(static row => row.Lead, static row => row.Next, StringComparer.OrdinalIgnoreCase);
        Seq<(TextureMatch Match, TextureName Name, Seq<TextureKnown> Kinds)> told = read.Map(row => (row.Match, row.Name, row.Name.Kinds(following))).Strict();
        ILookup<string, TextureFile> earlier = told.Bind(static row => row.Kinds.Bind(kind => row.Kinds.Find(held => held.End <= kind.First).Map(held => (kind.Ending, held.File)).ToSeq()))
            .ToLookup(static row => row.Ending, static row => row.File, StringComparer.OrdinalIgnoreCase);
        ILookup<string, (TextureMatch Match, TextureName Name, Option<TextureFile> Stated, Option<TextureKnown> Found)> sets = told
            .Map(row => (row.Match, row.Name, Stated: TextureSet.Stated(row.Match.Metadata.Fields), Found: row.Kinds.Find(kind => !Shared(kind.Ending))))
            .ToLookup(static row => row.Found.Map(static found => found.Material).IfNone(row.Name.Whole), StringComparer.OrdinalIgnoreCase);
        return toSeq(sets).Bind(static set => {
            Seq<TextureLane> lanes = toSeq(set).Choose(static row => row.Stated || row.Found.Map(static found => found.File)).Bind(static file => file.Channels).Strict();
            bool both = Seq(MaterialProperty.Base, MaterialProperty.GeometryNormal).ForAll(property => lanes.Exists(lane => lane.Stored.Property == property));
            bool spelled = both || set.Any(static row => row.Stated.IsSome || row.Found.Exists(static found => found.Letters is 0));
            return toSeq(set).Map(row => {
                Option<TextureKnown> found = row.Found.Filter(held => held.Letters switch { 0 => true, 1 => both, _ => spelled });
                string material = row.Match.Layer.IsSome ? Path.GetFileNameWithoutExtension(row.Match.Source) : found.Map(static held => held.Material).IfNone(row.Name.Whole);
                return row.Match with {
                    Material = material.Length > 0 ? material : row.Match.Folder,
                    Resolution = row.Name.Resolution,
                    Format = row.Stated || found.Map(static held => held.File),
                    Assumed = found.Filter(_ => row.Stated.IsNone).Map(static held => held.Assumed).IfNone([]),
                };
            });
        }).Strict();

        bool Shared(string ending) => earlier[ending].Select(static file => file.Channels[0].Address).Distinct().Skip(1).Any()
            && earlier[ending].Any(static file => file.Channels.Exists(static lane => lane.Stored.Property is MaterialProperty.Base));
    }

    private TextureMatch Measured(PixelFrame picture) {
        TextureMatch read = Format.IsSome ? this : PictureReading.Kind(picture).Match(
            Some: kind => this with { Format = Some(kind.File), Assumed = kind.Assumed, IsMeasured = true }, None: () => this);
        return read.Assumed.IsEmpty ? read : PictureReading.PointsDown(picture).Match(Some: read.Facing, None: () => read);
    }

    private TextureMatch Facing(bool down) => this with {
        Assumed = [],
        Format = Format.Map(file => down
            ? file with { Channels = file.Channels.Map(lane => Assumed.Exists(held => held == lane) ? lane with { Inverted = !lane.Inverted } : lane).Strict() } : file),
    };

    private static Seq<TextureMatch> Joined(Seq<TextureMatch> matches) {
        Seq<TextureMatch> known = matches.Filter(static match => match is { Format.IsSome: true, IsMeasured: false }).Strict();
        bool down = known.Exists(static match => match.Format.Exists(TextureName.PointsDown));
        return matches.Map(match => (match.Assumed.IsEmpty ? match : match.Facing(down)) with {
            Material = known.Exists(held => string.Equals(held.Material, match.Material, StringComparison.OrdinalIgnoreCase)) ? match.Material
                : known.Find(held => match.Material.StartsWith(held.Material, StringComparison.OrdinalIgnoreCase)).Map(static held => held.Material).IfNone(known.IsEmpty ? match.Folder : match.Material),
        }).Strict();
    }

    internal static (Seq<TextureMatch> Kept, Seq<TextureMatch> Left) Chosen(Seq<TextureMatch> matches)
        => toSeq(matches.OrderBy(static match => (match.IsMeasured, !match.IsStated, match.Lanes.Exists(static lane => lane.Inverted), -match.Resolution, ImageFormat.Of(match.Source) == Some(ImageFormat.Jpeg))))
            .Fold((Kept: Seq<TextureMatch>(), Left: Seq<TextureMatch>()), static (held, match) => match.Lanes.Exists(lane => !held.Kept.Exists(kept => kept.Lanes.Exists(peer => peer.Address == lane.Address)))
                ? (held.Kept.Add(match), held.Left) : (held.Kept, held.Left.Add(match)));
}

internal sealed record TexturePart(TextureLane Lane, LevelRange Range, int Component, Func<int, Vector4> Sample) {
    internal bool Cut { get; init; }

    internal float At(int index) => float.Clamp(float.Lerp(Range.Low, Range.High, Sample(index)[Component]), Lane.Channel.Least, Lane.Channel.Most);
}

internal sealed record TexturePicture(TextureMatch Match, PixelFrame Values) {
    internal Seq<TexturePart> Parts(PixelExtent size, (WrapMode Across, WrapMode Down) edges, Option<LevelRange> relief) {
        Func<int, Vector4> sample = MaterialMaps.Resized(Values, size, edges, !Match.Lanes.Exists(static lane => lane.Channel.Transform is material_transform.identity));
        Seq<TexturePart> stated = Match.Lanes.Map((lane, index) => (lane.Limits(Match.Format.Exists(static file => file.Color) && index < 3) || relief.Filter(_ => lane.Property is MaterialProperty.Height))
            .Filter(_ => lane.Property is not MaterialProperty.Visibility || Values.Bounds.High[index] > 0f)
            .Map(range => new TexturePart(lane, lane.Inverted ? new LevelRange(range.High, range.Low) : range, index, sample))).Somes().Strict();
        return Values.Bounds.Low.W < 1f && stated.Exists(static part => part.Lane is { Property: MaterialProperty.Color, Index: 0 })
            ? stated.Add(new TexturePart(new TextureLane(MaterialProperty.Color, 3), new LevelRange(0f, 1f), 3, sample) { Cut = true }) : stated;
    }
}

internal sealed record TextureKnown(TextureFile File, Seq<TextureLane> Assumed, [property: Description("Letters that each stand for a channel, 0 where a word or capitals say it")] int Letters, string Material) {
    internal required int First { get; init; }
    internal required int End { get; init; }
    [Description("What the name says from here to its end")]
    internal required string Ending { get; init; }
}

internal sealed partial record TextureName(Seq<(string Text, int Start, bool Alone)> Words, string Text) {
    private static readonly FrozenDictionary<string, (TextureFile File, Seq<TextureLane> Assumed)> s_named = FormatListing.Current.FileNames.Values
        .SelectMany(static kind => (kind.Names + kind.FinalLetters).Map(name => (File: new TextureFile(name, kind.Channels) { Color = kind.Color }, kind.Assumed)))
        .Concat(TextureSet.OpenPbr.Textures.Map(static file => (File: file, Assumed: Seq<TextureLane>())))
        .DistinctBy(static row => Bare(row.File), StringComparer.OrdinalIgnoreCase).ToFrozenDictionary(static row => Bare(row.File), StringComparer.OrdinalIgnoreCase);

    private static readonly Seq<(string Letters, TextureLane Lane)> s_packed = toSeq(FormatListing.Current.PackedLetters.OrderByDescending(static row => row.Key.Length)).Map(static row => (row.Key, row.Value)).Strict();

    private static readonly FrozenSet<string> s_down = Suffixes(down: true).Except(Suffixes(down: false), StringComparer.OrdinalIgnoreCase).ToFrozenSet(StringComparer.OrdinalIgnoreCase);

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

    [Description("Kinds of file the words of the name tell, the nearest to its end first")]
    internal Seq<TextureKnown> Kinds(ILookup<string, string> following) {
        return toSeq(from first in Enumerable.Range(0, Words.Count)
                     from count in Enumerable.Range(1, Words.Count - first)
                     from kind in Kind(first, count).ToSeq()
                     where !(first is 0 && Parts(count)) && !(kind.File.Channels.Exists(lane => lane.Property != kind.File.Channels[0].Property) && Enumerable.Range(first + 1, count - 1).Any(Parts))
                     orderby first + count descending, count descending
                     select new TextureKnown(kind.File, kind.Assumed, kind.Letters, Material(first, count)) { First = first, End = first + count, Ending = Joined(first, Words.Count - first) }).Strict();

        bool Parts(int end) => Words.At(end).Exists(next => char.IsLetter(next.Text[0]) && following[Joined(0, end)].Any(other => !string.Equals(other, next.Text, StringComparison.OrdinalIgnoreCase)));
    }

    private Option<(TextureFile File, Seq<TextureLane> Assumed, int Letters)> Kind(int first, int count) {
        (string text, (string spelled, int start, bool alone)) = (Joined(first, count), Words[first]);
        return text.Length is 1
            ? Listed(text, 1).Filter(_ => alone && Bare(Text[(start + 1)..]).Length is 0)
            : Listed(text, 0) || Listed(text.Length > 4 && text.EndsWith("map", StringComparison.OrdinalIgnoreCase) ? text[..^3] : "", 0)
                || Packed(text).Filter(lanes => count is 1 && (alone || spelled.All(char.IsUpper)) && lanes.Count is 3 or 4 && lanes.Exists(static lane => lane.Stored.Property is MaterialProperty.SpecularRoughness)
                    && lanes.Map(static lane => lane.Address).Distinct().Count == lanes.Count)
                    .Map(lanes => (File: new TextureFile(text, lanes.Strict()), Assumed: Seq<TextureLane>(), Letters: spelled.All(char.IsUpper) ? 0 : text.Length));

        static Option<(TextureFile File, Seq<TextureLane> Assumed, int Letters)> Listed(string term, int letters)
            => s_named.TryGetValue(term, out (TextureFile File, Seq<TextureLane> Assumed) found) ? Some((found.File, found.Assumed, letters)) : None;

        static Option<Seq<TextureLane>> Packed(string rest) => rest.Length is 0 ? Some(Seq<TextureLane>())
            : s_packed.Find(row => rest.StartsWith(row.Letters, StringComparison.OrdinalIgnoreCase)).Bind(row => Packed(rest[row.Letters.Length..]).Map(lanes => row.Lane.Cons(lanes)));
    }

    private static IEnumerable<string> Suffixes(bool down)
        => TextureSet.Profiles.Values.Where(set => down == set.Textures.Exists(static file => file.Channels.Exists(static lane => lane is { Inverted: true, Property: MaterialProperty.GeometryNormal })))
            .SelectMany(static set => set.Textures.Map(Bare));

    private string Joined(int first, int count) => string.Concat(Words.Skip(first).Take(count).Map(static word => word.Text));

    private string Material(int first, int count) {
        string before = Bare(Text[..Words[first].Start]);
        return before.Length > 0 ? before : Bare(MaterialLibrary.Text(Words.At(first + count).Map(word => Text[word.Start..])));
    }

    private static string Bare(string text) => Size.Replace(text.Trim(' ', '_', '-', '.'), "").Trim(' ', '_', '-', '.');

    private static string Bare(TextureFile file) => file.Suffix.Replace("_", "", StringComparison.Ordinal);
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
            Vector4 normal = this[x, y] * 2f - Vector4.One;
            return new Vector2(-normal.X, normal.Y) / float.Max(normal.Z, 0.05f);
        }

        internal Vector4 this[int x, int y] => Values[y * Across + x];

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
        float faced = coarse.Values.Average(static texel => float.Abs((texel.AsVector3() * 2f - Vector3.One).Length() - 1f) + (texel.Z < 0.5f ? 1f : 0f));
        float chroma = coarse.Values.Average(static texel => float.Max(texel.X, float.Max(texel.Y, texel.Z)) - float.Min(texel.X, float.Min(texel.Y, texel.Z)));
        return (faced, chroma) switch {
            ( < 0.1f, _) => TextureFile.Of(MaterialProperty.GeometryNormal).Head.Map(static file => (File: file, Assumed: Seq(file.Channels[1]))),
            (_, > 0.02f) => TextureFile.Of(MaterialProperty.Color).Head.Map(static file => (File: file, Assumed: Seq<TextureLane>())),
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

    [Description("Height from black to white in repeats, from a normal map of the same surface")]
    internal static Option<float> Relief(Seq<TexturePicture> pictures)
        => (pictures.Find(static picture => picture.Match.Holds(MaterialProperty.GeometryNormal)), pictures.Find(static picture => picture.Match.Holds(MaterialProperty.Height))).Apply(static (normals, heights) => {
            bool down = normals.Match.Lanes.Exists(static lane => lane.Inverted);
            Coarse facing = Coarse.Of(normals.Values);
            Coarse raised = Coarse.Of(new PixelFrame(default, normals.Values.Size, normals.Values.Size, new PixelContent.Values(), block => {
                Func<int, Vector4> sample = MaterialMaps.Resized(heights.Values, normals.Values.Size, (WrapMode.Periodic, WrapMode.Periodic));
                Span<Vector4> texels = MemoryMarshal.Cast<float, Vector4>(block);
                for (int index = 0; index < texels.Length; index++)
                    texels[index] = sample(index);
            }));
            int component = heights.Match.Lanes.TakeWhile(static lane => lane.Property is not MaterialProperty.Height).Count;
            (float together, float slopes, float steps) = facing.Compared((x, y) => (facing.Slope(x, y) * new Vector2(1f, down ? -1f : 1f), new Vector2(
                (raised[x + 1, y] - raised[x - 1, y])[component] * raised.Across / 2f, (raised[x, y + 1] - raised[x, y - 1])[component] * raised.Down / (2f * raised.Aspect))));
            return (Share: together / float.Max(steps, float.Epsilon), Alike: together / float.Max(float.Sqrt(slopes * steps), float.Epsilon));
        }).As().Filter(static found => float.Abs(found.Alike) > 0.2f).Map(static found => found.Share);
}
