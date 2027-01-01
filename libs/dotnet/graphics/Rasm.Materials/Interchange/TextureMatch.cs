using System.Collections.Generic;
using System.Numerics;
using System.Runtime.Intrinsics;
using System.Text.RegularExpressions;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;
using Rasm.Traversals;
using SuperLinq;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TextureMatch(string Source, string Material) {
    public Option<string> Layer { get; init; }
    public Option<TextureFile> Format { get; init; }
    public bool IsMeasured { get; init; }
    internal FileMetadata Metadata { get; init; } = FileMetadata.Empty;
    internal int Resolution { get; init; }
    internal Seq<TextureLane> Assumed { get; init; }
    private Option<ReadOnlyMemory<byte>> Data { get; init; }
    private string Folder { get; init; } = "";
    internal bool IsStated { get; init; }
    internal Seq<(TextureLane Lane, int Index)> Channels { get; init; }

    internal string Label => Layer.Match(Some: layer => $"{Path.GetFileName(Source)}: {layer}", None: () => Path.GetFileName(Source));
    internal Seq<TextureLane> Lanes => Format.ToSeq().Bind(static file => file.Channels);
    internal IO<(TextureMatch Match, PixelFrame Values)> Opened => Picture(Format.Exists(static file => file.Color)).Map(values => (this, values));

    internal Seq<TexturePart> Parts(PixelFrame values, PixelExtent size, (WrapMode Across, WrapMode Down) edges) {
        Func<int, Vector4> sample = values.Resampled(size, edges, !Channels.Exists(static row => row.Lane.Channel.Transform is material_transform.identity));
        Lazy<(Vector4 Low, Vector4 High)> bounds = new(() => values.Bounds);
        Seq<TexturePart> stated = Channels.Filter(row => IsStated || row.Lane.Property is not MaterialProperty.Visibility || bounds.Value.High[row.Index] > 0f)
            .Choose(row => (row.Lane.Limits || (row.Lane.Property is MaterialProperty.Height ? Some(new LevelRange(0f, 1f)) : None))
                .Map(range => new TexturePart(row.Lane, range, row.Index, sample) { IsStated = IsStated })).Strict();
        return !IsStated && Lanes.Count < Vector128<float>.Count && stated.Exists(static part => part.Lane is { Property: MaterialProperty.Color, Index: < 3 }) && bounds.Value.Low.W < 1f
            ? stated.Add(new TexturePart(new TextureLane(MaterialProperty.Color, 3), new LevelRange(0f, 1f), 3, sample) { Cut = true }) : stated;
    }

    private IO<PixelFrame> Picture(bool color)
        => PictureFile.Read(new(Source, Data), Layer, values: !color).Map(pixels => MaterialMaps.Measured(pixels, color, ColorEncoding.Srgb));

    internal static IO<Seq<TextureMatch>> Of(Seq<string> files, PixelExtent grid)
        => from held in files.Distinct().MapM(static file => TextureSet.Separate.Holds(file) ? Entries(file) : IO.pure(Seq(new TextureMatch(file, "") {
            Folder = Path.GetFileName(Path.GetFullPath(Path.Combine(file, ".."))),
        })))
           from layered in held.Flatten().Filter(static match => PictureFile.Extensions.Contains(Path.GetExtension(match.Source))).MapM(static match => match.Layers)
           from read in Named(layered.Flatten().Strict()).MapM(match => match.Format.IsSome && match.Assumed.IsEmpty ? IO.pure(match)
               : match.Picture(color: false).Map(picture => match.Measured(picture, grid)) | @catch(static error => !error.IsCancellation, _ => IO.pure(match)))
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
        Seq<(TextureMatch Match, TextureName Name, Seq<TextureKnown> Kinds)> told = read.Map(row => (row.Match, row.Name,
            TextureSet.Stated(row.Match.Metadata.Fields).Match(Some: file => Seq(row.Name.Stated(file)), None: () => row.Name.Kinds(following)))).Strict();
        FrozenSet<string> shared = told.Bind(static row => row.Kinds.Choose(static kind => kind.Suffix).Choose(suffix =>
                row.Kinds.Find(held => held.Suffix.Exists(earlier => earlier.End <= suffix.First)).Map(held => (suffix.Ending, held.File.Channels))))
            .GroupBy(static row => row.Ending, static row => row.Channels, StringComparer.OrdinalIgnoreCase)
            .Where(static group => group.Select(static lanes => lanes[0].Address).Distinct().AtLeast(2)
                && group.Any(static lanes => lanes.Exists(static lane => lane.Stored.Property is MaterialProperty.Base)))
            .Select(static group => group.Key).ToFrozenSet(StringComparer.OrdinalIgnoreCase);
        ILookup<string, (TextureMatch Match, TextureName Name, Option<TextureKnown> Found)> sets = told.Map(row => (row.Match, row.Name, Found: row.Kinds.Find(kind => kind.Suffix.ForAll(suffix => !shared.Contains(suffix.Ending)))))
            .ToLookup(static row => row.Found.Map(static found => found.Material).IfNone(row.Name.Whole), StringComparer.OrdinalIgnoreCase);
        return toSeq(sets).Bind(static set => {
            Seq<TextureLane> lanes = toSeq(set).Choose(static row => row.Found).Bind(static found => found.File.Channels).Strict();
            bool both = Seq(MaterialProperty.Base, MaterialProperty.GeometryNormal).ForAll(property => lanes.Exists(lane => lane.Stored.Property == property));
            bool spelled = both || set.Any(static row => row.Found.Exists(static found => found.Letters is 0));
            return toSeq(set).Map(row => {
                Option<TextureKnown> found = row.Found.Filter(held => held.Letters switch { 0 => true, 1 => both, _ => spelled });
                string material = row.Match.Layer.IsSome ? Path.GetFileNameWithoutExtension(row.Match.Source) : found.Map(static held => held.Material).IfNone(row.Name.Whole);
                return row.Match with {
                    Material = material.Length > 0 ? material : row.Match.Folder,
                    Resolution = row.Name.Resolution,
                    Format = found.Map(static held => held.File),
                    IsStated = found.Exists(static held => held.Suffix.IsNone),
                    Assumed = found.Map(static held => held.Assumed).IfNone([]),
                };
            });
        }).Strict();
    }

    private TextureMatch Measured(PixelFrame picture, PixelExtent grid) {
        PictureReading reading = PictureReading.Of(picture.Size, grid, index => picture[index]);
        TextureMatch read = Format.IsSome ? this : reading.Kind().Match(
            Some: kind => this with { Format = Some(kind.File), Assumed = kind.Assumed, IsMeasured = true }, None: () => this);
        return read.Assumed.IsEmpty ? read : reading.PointsDown().Match(Some: read.Facing, None: () => read);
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

    internal static (Seq<TextureMatch> Kept, Seq<TextureMatch> Left) Chosen(Seq<TextureMatch> matches) {
        Seq<TextureMatch> ordered = toSeq(matches.OrderBy(static match
            => (!match.IsStated, match.IsMeasured, match.Lanes.Exists(static lane => lane.Inverted), -match.Resolution, ImageFormat.Of(match.Source) == Some(ImageFormat.Jpeg)))).Strict();
        ILookup<TextureMatch, (TextureLane Lane, int Index)> won = TextureFile.Winners(ordered.Choose(static match => match.Format.Map(file => (match, file, match.IsStated))))
            .ToLookup(static row => row.Source, static row => (row.Lane, row.Index));
        return ordered.Map(match => match with { Channels = toSeq(won[match]).Strict() }).Strict().Partition(static match => !match.Channels.IsEmpty);
    }
}

internal sealed record TexturePart(TextureLane Lane, LevelRange Range, int Component, Func<int, Vector4> Sample) {
    internal bool Cut { get; init; }
    internal bool IsStated { get; init; }

    internal bool Unscaled => Lane is { Property: MaterialProperty.Height, Range.IsNone: true };

    internal float At(int index)
        => float.Clamp(float.Lerp(Range.Low, Range.High, Lane.Inverted ? 1f - Sample(index)[Component] : Sample(index)[Component]), Lane.Channel.Least, Lane.Channel.Most);

    internal static Vector4 Facing(Vector4 normal) => normal.Z > 0f ? normal : normal with { Z = float.Sqrt(float.Max(0f, 1f - normal.X * normal.X - normal.Y * normal.Y)) };
}

internal sealed record TextureKnown(TextureFile File, Seq<TextureLane> Assumed, int Letters, string Material, Option<(int First, int End, string Ending)> Suffix = default);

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

    internal TextureKnown Stated(TextureFile file)
        => new(file, [], 0, Text.EndsWith($"_{file.Suffix}", StringComparison.OrdinalIgnoreCase) ? Text[..^(file.Suffix.Length + 1)] : Whole);

    internal Seq<TextureKnown> Kinds(ILookup<string, string> following) {
        return toSeq(from end in Enumerable.Range(1, Words.Count).Reverse()
                     from first in Enumerable.Range(0, end)
                     let count = end - first
                     from kind in Kind(first, count).ToSeq()
                     where !(first is 0 && Parts(count)) && !(kind.File.Channels.Exists(lane => lane.Property != kind.File.Channels[0].Property) && Enumerable.Range(first + 1, count - 1).Any(Parts))
                     select new TextureKnown(kind.File, kind.Assumed, kind.Letters, Material(first, count), Some((first, end, Joined(first, Words.Count - first))))).Strict();

        bool Parts(int end) => Words.At(end).Exists(next => char.IsLetter(next.Text[0]) && following[Joined(0, end)].Any(other => !string.Equals(other, next.Text, StringComparison.OrdinalIgnoreCase)));
    }

    private Option<(TextureFile File, Seq<TextureLane> Assumed, int Letters)> Kind(int first, int count) {
        (string text, (string spelled, int start, bool alone)) = (Joined(first, count), Words[first]);
        return text.Length is 1
            ? Listed(text, 1).Filter(_ => alone && Bare(Text[(start + 1)..]).Length is 0)
            : Listed(text, 0) || Listed(text.Length > 4 && text.EndsWith("map", StringComparison.OrdinalIgnoreCase) ? text[..^3] : "", 0)
                || Some(text).Filter(_ => count is 1 && (alone || spelled.All(char.IsUpper))).Bind(static term => Packed(term, Vector128<float>.Count))
                    .Filter(static lanes => lanes.Count >= 3 && lanes.Exists(static lane => lane.Stored.Property is MaterialProperty.SpecularRoughness)
                    && !lanes.HasDuplicates(static lane => lane.Address))
                    .Map(lanes => (File: new TextureFile(text, lanes.Strict()), Assumed: Seq<TextureLane>(), Letters: spelled.All(char.IsUpper) ? 0 : text.Length));

        static Option<(TextureFile File, Seq<TextureLane> Assumed, int Letters)> Listed(string term, int letters)
            => s_named.TryGetValue(term, out (TextureFile File, Seq<TextureLane> Assumed) found) ? Some((found.File, found.Assumed, letters)) : None;

        static Option<Seq<TextureLane>> Packed(string rest, int remaining) => (rest, remaining) switch {
            ("", _) => Some(Seq<TextureLane>()),
            (_, 0) => None,
            _ => s_packed.Find(row => rest.StartsWith(row.Letters, StringComparison.OrdinalIgnoreCase)).Bind(row => Packed(rest[row.Letters.Length..], remaining - 1).Map(lanes => row.Lane.Cons(lanes))),
        };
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

internal sealed record PictureReading(ImmutableArray<Vector4> Values, int Across, int Down, float Aspect) {
    private Vector4 this[int x, int y] => Values[y * Across + x];

    internal static PictureReading Of(PixelExtent size, PixelExtent grid, Func<int, Vector4> sample) {
        (int across, int down) = (int.Min(grid.Width, size.Width), int.Min(grid.Height, size.Height));
        return new([.. ParallelEnumerable.Range(0, across * down).AsOrdered().Select(index => Mean(index % across, index / across))], across, down, (float)size.Height / size.Width);

        Vector4 Mean(int x, int y) {
            (int left, int right) = (Edge(x, across, size.Width), Edge(x + 1, across, size.Width));
            (int top, int bottom) = (Edge(y, down, size.Height), Edge(y + 1, down, size.Height));
            Vector4 sum = Vector4.Zero;
            for (int row = top; row < bottom; row++)
                for (int column = left; column < right; column++)
                    sum += sample(row * size.Width + column);
            return sum / ((right - left) * (bottom - top));
        }

        static int Edge(int cell, int cells, int length) => (int)((long)cell * length / cells);
    }

    private static Vector2 Slope(Vector4 normal) => new Vector2(-normal.X, normal.Y) / float.Max(normal.Z, 0.05f);

    private (float Share, float Alike) Compared(Func<int, int, (Vector2 First, Vector2 Second)> pair) {
        Vector3 whole = ParallelEnumerable.Range(1, int.Max(0, Down - 2)).Select(y => Enumerable.Range(1, int.Max(0, Across - 2)).Aggregate(Vector3.Zero, (sum, x) => {
            (Vector2 first, Vector2 second) = pair(x, y);
            return sum + new Vector3(Vector2.Dot(first, second), first.LengthSquared(), second.LengthSquared());
        })).Aggregate(Vector3.Zero, static (held, next) => held + next);
        return (whole.X / float.Max(whole.Z, float.Epsilon), whole.X / float.Max(float.Sqrt(whole.Y * whole.Z), float.Epsilon));
    }

    internal Option<(TextureFile File, Seq<TextureLane> Assumed)> Kind()
        => Values.Average(static texel => float.Abs((texel.AsVector3() * 2f - Vector3.One).Length() - 1f) + (texel.Z < 0.5f ? 1f : 0f)) < 0.1f
            ? TextureFile.Of(MaterialProperty.GeometryNormal).Head.Map(static file => (File: file, Assumed: Seq(file.Channels[1])))
            : Values.Average(static texel => float.Max(texel.X, float.Max(texel.Y, texel.Z)) - float.Min(texel.X, float.Min(texel.Y, texel.Z))) > 0.02f
                ? TextureFile.Of(MaterialProperty.Color).Head.Map(static file => (File: file, Assumed: Seq<TextureLane>()))
                : None;

    internal Option<bool> PointsDown() {
        float share = Compared((x, y) => (
            new Vector2(At(x, y + 1).X - At(x, y - 1).X, 0f), new Vector2(At(x + 1, y).Y - At(x - 1, y).Y, 0f))).Alike;
        return float.Abs(share) > 0.02f ? Some(share < 0f) : None;

        Vector2 At(int x, int y) => Slope(this[x, y] * 2f - Vector4.One);
    }

    internal static Option<float> Relief(Seq<TexturePart> parts, PixelExtent size, PixelExtent grid) {
        return from height in parts.Find(static part => part.Unscaled)
               from across in Normal(0)
               from up in Normal(1)
               let outward = Normal(2)
               let read = Of(size, grid, index => TexturePart.Facing(new Vector4(across.At(index), up.At(index), outward.Map(part => part.At(index)).IfNone(0f), height.At(index))))
               let found = read.Compared((x, y) => (Slope(read[x, y]), new Vector2(
                   (read[x + 1, y].W - read[x - 1, y].W) * read.Across / 2f, (read[x, y + 1].W - read[x, y - 1].W) * read.Down / (2f * read.Aspect))))
               where float.Abs(found.Alike) > 0.2f
               select found.Share;

        Option<TexturePart> Normal(int lane) => parts.Find(part => part.Lane.Property is MaterialProperty.GeometryNormal && part.Lane.Index == lane);
    }
}
