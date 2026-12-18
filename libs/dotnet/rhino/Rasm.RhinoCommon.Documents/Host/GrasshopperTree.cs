using System.Buffers;
using System.IO.Compression;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Globalization;
using Rasm.Data;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Host;

// --- [MODELS] --------------------------------------------------------------------------

public sealed class GrasshopperPath : IEquatable<GrasshopperPath>, IComparable<GrasshopperPath> {
    private GrasshopperPath(Seq<int> indices) => Indices = indices;

    public static GrasshopperPath Root { get; } = new([0]);

    public Seq<int> Indices { get; }

    public int Depth => Indices.Count;

    public Option<GrasshopperPath> Parent => Indices.Count > 1 ? Some(new GrasshopperPath(Indices.Take(Indices.Count - 1).Strict())) : None;

    public static Fin<GrasshopperPath> From(params Seq<int> indices) {
        Seq<int> strict = indices.Strict();
        return from nonEmpty in Fault.Unless(!strict.IsEmpty, RhinoReason.Invalid, strict)
               from valid in Calls.Each(strict, static (segment, index) => Fault.Unless(segment >= 0, RhinoReason.OutOfRange, segment, index))
               select new GrasshopperPath(strict);
    }

    public static Fin<GrasshopperPath> Parse(string text) => Parse(text.AsSpan());

    public static Fin<GrasshopperPath> Parse(ReadOnlySpan<char> text) {
        ReadOnlySpan<char> trimmed = text.Trim();
        ReadOnlySpan<char> inner = trimmed is ['{', .. var body, '}'] ? body.Trim() : trimmed;
        if (inner.IsEmpty)
            return Fault.Of(RhinoReason.Unqualified, text.ToString());

        Seq<int> parsed = [];
        int index = 0;
        while (!inner.IsEmpty) {
            int separator = inner.IndexOf(';');
            ReadOnlySpan<char> token = (separator < 0 ? inner : inner[..separator]).Trim();
            if (token.IsEmpty) {
                if (separator < 0 || inner[(separator + 1)..].Trim().IsEmpty)
                    break;

                return Fault.Of(RhinoReason.Unqualified, text.ToString(), index);
            }

            if (!int.TryParse(token, NumberStyles.None, CultureInfo.InvariantCulture, out int value))
                return Fault.Of(RhinoReason.Unqualified, token.ToString(), index);

            parsed = parsed.Add(value);
            index++;
            inner = separator < 0 ? ReadOnlySpan<char>.Empty : inner[(separator + 1)..].Trim();
        }

        return parsed.IsEmpty ? Fault.Of(RhinoReason.Unqualified, text.ToString()) : new GrasshopperPath(parsed.Strict());
    }

    public Fin<GrasshopperPath> Append(int index)
        => Fault.Unless(index >= 0, RhinoReason.OutOfRange, index).Map(_ => new GrasshopperPath(Indices.Add(index).Strict()));

    public Fin<GrasshopperPath> Shift(int offset)
        => offset switch {
            0 => this,
            > 0 when offset < Indices.Count => new GrasshopperPath(Indices.Skip(offset).Strict()),
            < 0 when -offset < Indices.Count => new GrasshopperPath(Indices.Take(Indices.Count + offset).Strict()),
            _ => Fault.Of(RhinoReason.OutOfRange, (this, offset)),
        };

    public int CompareTo(GrasshopperPath? other) {
        if (other is null)
            return 1;

        int shared = int.Min(Indices.Count, other.Indices.Count);
        for (int i = 0; i < shared; i++) {
            int comparison = Indices[i].CompareTo(other.Indices[i]);
            if (comparison is not 0)
                return comparison;
        }

        return Indices.Count.CompareTo(other.Indices.Count);
    }

    public bool Equals(GrasshopperPath? other) => other is not null && Indices.Equals(other.Indices);

    public override bool Equals(object? obj) => obj is GrasshopperPath other && Equals(other);

    public override int GetHashCode() => Indices.GetHashCode();

    public override string ToString() => $"{{{string.Join(';', Indices.Map(static segment => segment.ToString(CultureInfo.InvariantCulture)))}}}";

    public static bool operator ==(GrasshopperPath? left, GrasshopperPath? right) => Equals(left, right);

    public static bool operator !=(GrasshopperPath? left, GrasshopperPath? right) => !Equals(left, right);

    public static bool operator <(GrasshopperPath left, GrasshopperPath right) => left.CompareTo(right) < 0;

    public static bool operator <=(GrasshopperPath left, GrasshopperPath right) => left.CompareTo(right) <= 0;

    public static bool operator >(GrasshopperPath left, GrasshopperPath right) => left.CompareTo(right) > 0;

    public static bool operator >=(GrasshopperPath left, GrasshopperPath right) => left.CompareTo(right) >= 0;
}

public sealed record GrasshopperItem(string Type, string Data) {
    public static Fin<GrasshopperItem> Encode<T>(T value, GrasshopperCodec<T> codec) where T : notnull
        => codec.Encode(value).Map(encoded => new GrasshopperItem(codec.TypeName, encoded));

    public Fin<T> Decode<T>(GrasshopperCodec<T> codec) where T : notnull => codec.Decode(Data);
}

public sealed class RhinoArchive : IEquatable<RhinoArchive> {
    private RhinoArchive(int version, uint openNurbs, ReadOnlyMemory<byte> data) => (Version, OpenNurbs, Data) = (version, openNurbs, data);

    public int Version { get; }

    public uint OpenNurbs { get; }

    public ReadOnlyMemory<byte> Data { get; }

    public ContentDigest Digest => ContentDigest.Compute(DigestKind.Sha256, Data.Span);

    public static Fin<RhinoArchive> From(int version, uint openNurbs, ReadOnlyMemory<byte> data)
        => (Fault.Unless(version > 0, RhinoReason.OutOfRange, version), Fault.Unless(!data.IsEmpty, RhinoReason.Invalid, data.Length))
            .Apply((_, _) => new RhinoArchive(version, openNurbs, data.ToArray()))
            .As();

    public static Fin<RhinoArchive> FromJson(string json)
        => Try.lift(() => JsonSerializer.Deserialize(json, HostArchives.Default.HostArchive)).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, typeof(RhinoArchive), inner: error))
            .Bind(static archive => Conversions.Required(archive, subject: typeof(RhinoArchive))
                .Bind(static held => From(held.Version, held.OpenNurbs, held.Data)));

    public static Fin<RhinoArchive> FromObject(CommonObject value, Option<SerializationOptions> options = default)
        => Try.lift(() => value.ToJSON(options.ValueUnsafe())).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unwritable, value.GetType(), inner: error))
            .Bind(static json => Conversions.Present(json).ToFin(Fault.Of(RhinoReason.Unwritable, typeof(CommonObject))))
            .Bind(FromJson);

    public string ToJson() => JsonSerializer.Serialize(new HostArchive(Version, OpenNurbs, Data.ToArray()), HostArchives.Default.HostArchive);

    public Fin<T> ToObject<T>() where T : CommonObject
        => Try.lift(() => CommonObject.FromBase64String(Version, unchecked((int)OpenNurbs), Convert.ToBase64String(Data.Span))).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, typeof(T), inner: error))
            .Bind(static value => Calls.Checked<T>(value, typeof(T)));

    public bool Equals(RhinoArchive? other) => other is not null && Version == other.Version && OpenNurbs == other.OpenNurbs && Data.Span.SequenceEqual(other.Data.Span);

    public override bool Equals(object? obj) => obj is RhinoArchive other && Equals(other);

    public override int GetHashCode() {
        HashCode hash = new();
        hash.Add(Version);
        hash.Add(OpenNurbs);
        hash.AddBytes(Data.Span);
        return hash.ToHashCode();
    }
}

public sealed class GrasshopperArchive : IEquatable<GrasshopperArchive> {
    private const int DefaultInflationLimit = 64 * 1024 * 1024;

    private GrasshopperArchive(ReadOnlyMemory<byte> data) => Data = data;

    public ReadOnlyMemory<byte> Data { get; }

    public ContentDigest CompressedDigest => ContentDigest.Compute(DigestKind.Sha256, Data.Span);

    public static Fin<GrasshopperArchive> FromBytes(ReadOnlyMemory<byte> bytes)
        => Fault.Unless(!bytes.IsEmpty, RhinoReason.Invalid, bytes.Length).Map(_ => new GrasshopperArchive(bytes.ToArray()));

    public static Fin<GrasshopperArchive> FromBase64(string base64)
        => Conversions.Present(base64)
            .ToFin(Fault.Of(RhinoReason.Invalid, typeof(GrasshopperArchive)))
            .Bind(static text => Try.lift(() => Convert.FromBase64String(text)).Run()
                .MapFail(error => Fault.Of(RhinoReason.Unreadable, typeof(GrasshopperArchive), inner: error)))
            .Bind(static bytes => FromBytes(bytes));

    public string ToBase64() => Convert.ToBase64String(Data.Span);

    public Fin<ReadOnlyMemory<byte>> Inflate(Option<int> maxBytes = default)
        => maxBytes.Match<Fin<int>>(
                Some: static value => Fault.Unless(value > 0, RhinoReason.OutOfRange, value).Map(_ => value),
                None: static () => DefaultInflationLimit)
            .Bind(limit => Try.lift(() => {
                byte[] source = Data.ToArray();
                using MemoryStream input = new(source, writable: false);
                using Stream stream = source is [0x1F, 0x8B, ..]
                    ? new GZipStream(input, CompressionMode.Decompress, leaveOpen: false)
                    : new DeflateStream(input, CompressionMode.Decompress, leaveOpen: false);
                using MemoryStream output = new();
                byte[] buffer = ArrayPool<byte>.Shared.Rent(8192);
                try {
                    long total = 0;
                    while (stream.Read(buffer, 0, buffer.Length) is > 0 and int read) {
                        total += read;
                        if (total > limit)
                            return (Fin<ReadOnlyMemory<byte>>)Fault.Of(RhinoReason.OutOfRange, (Limit: limit, Read: total));

                        output.Write(buffer, 0, read);
                    }

                    return (Fin<ReadOnlyMemory<byte>>)(ReadOnlyMemory<byte>)output.ToArray();
                } finally {
                    ArrayPool<byte>.Shared.Return(buffer);
                }
            }).Run()
                .MapFail(error => error.IsType<Fault<RhinoReason>>() ? error : Fault.Of(RhinoReason.Unreadable, typeof(GrasshopperArchive), inner: error))
                .Bind(identity));

    public Fin<ContentDigest> InflatedDigest(Option<int> maxBytes = default)
        => Inflate(maxBytes).Map(static bytes => ContentDigest.Compute(DigestKind.Sha256, bytes.Span));

    public bool Equals(GrasshopperArchive? other) => other is not null && Data.Span.SequenceEqual(other.Data.Span);

    public override bool Equals(object? obj) => obj is GrasshopperArchive other && Equals(other);

    public override int GetHashCode() {
        HashCode hash = new();
        hash.AddBytes(Data.Span);
        return hash.ToHashCode();
    }
}

public sealed record GrasshopperTree<T>(Map<GrasshopperPath, Seq<Option<T>>> Branches) where T : notnull {
    public static GrasshopperTree<T> Empty { get; } = new([]);

    public Seq<GrasshopperPath> Paths => toSeq(Branches.Keys).Strict();

    public int BranchCount => Branches.Count;

    public int SlotCount => toSeq(Branches.Values).Sum(static items => items.Count);

    public int ItemCount => toSeq(Branches.Values).Sum(static items => items.Somes().Count);

    public bool IsEmpty => Branches.IsEmpty;

    public Seq<T> Values => toSeq(Branches.Values).Bind(static items => items.Somes()).Strict();

    public static GrasshopperTree<T> OfItem(T value) => new([(GrasshopperPath.Root, [Some(value)])]);

    public static GrasshopperTree<T> OfList(Seq<Option<T>> items) => new([(GrasshopperPath.Root, items.Strict())]);

    public static GrasshopperTree<T> OfValues(Seq<T> items) => new([(GrasshopperPath.Root, items.Map(Some).Strict())]);

    public static Fin<GrasshopperTree<T>> OfBranches(Seq<(GrasshopperPath Path, Seq<Option<T>> Items)> branches)
        => Conversions.Unique(branches.Strict(), static row => row.Path)
            .Map(static rows => new GrasshopperTree<T>(toMap(rows.Map(static row => (row.Path, row.Items.Strict())))));

    public Option<Seq<Option<T>>> Branch(GrasshopperPath path) => Branches.Find(path);

    public Option<T> Item(GrasshopperPath path, int index)
        => index < 0 ? None : Branches.Find(path).Bind(items => index < items.Count ? items[index] : None);

    public GrasshopperTree<T> WithBranch(GrasshopperPath path, Seq<Option<T>> items) => new(Branches.AddOrUpdate(path, items.Strict()));

    public GrasshopperTree<TOut> Map<TOut>(Func<T, TOut> map) where TOut : notnull => Map((_, _, value) => map(value));

    public GrasshopperTree<TOut> Map<TOut>(Func<GrasshopperPath, int, T, TOut> map) where TOut : notnull
        => new(toMap(toSeq(Branches.Pairs).Map(pair => (pair.Key, pair.Value.Map((item, index) => item.Map(held => map(pair.Key, index, held))).Strict()))));

    public Fin<GrasshopperTree<TOut>> Traverse<TOut>(Func<GrasshopperPath, int, T, Fin<TOut>> step) where TOut : notnull
        => toSeq(Branches.Pairs)
            .Traverse(pair => pair.Value
                .Map((item, index) => item.Traverse(held => step(pair.Key, index, held)).As())
                .Traverse(identity).As()
                .Map(items => (pair.Key, items.Strict())))
            .As()
            .Map(static rows => new GrasshopperTree<TOut>(toMap(rows)));

    public Seq<Option<T>> Flatten() => toSeq(Branches.Values).Bind(identity).Strict();

    public Fin<GrasshopperTree<T>> Graft()
        => toSeq(Branches.Pairs)
            .Bind(static pair => pair.Value.IsEmpty
                ? Seq<(GrasshopperPath Path, int? Index, Option<T> Item)>((pair.Key, null, None))
                : pair.Value.Map((item, index) => (pair.Key, (int?)index, item)))
            .Traverse(static Fin<(GrasshopperPath Path, Seq<Option<T>> Items)> (entry) => entry.Index is int itemIndex
                ? entry.Path.Append(itemIndex).Map(grafted => (grafted, Seq(entry.Item)))
                : (entry.Path, []))
            .As()
            .Bind(OfBranches);
}

public sealed record GrasshopperCodec<T>(string TypeName, Func<T, Fin<string>> Encode, Func<string, Fin<T>> Decode) where T : notnull;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ComputeJson {
    public static JsonSerializerOptions Options { get; } = new() {
        PropertyNameCaseInsensitive = true,
        Converters = {
            new Point3dJson(),
            new Point3fJson(),
            new Point2dJson(),
            new Point2fJson(),
            new Vector3dJson(),
            new Vector3fJson(),
            new Vector2dJson(),
            new Vector2fJson(),
            new LineJson(),
            new PlaneJson(),
            new IntervalJson(),
            new CircleJson(),
            new ArcJson(),
            new Rectangle3dJson(),
            new BoxJson(),
            new BoundingBoxJson(),
            new TransformJson(),
            new MeshFaceJson(),
            new RhinoArchiveJson(),
        },
    };

    public static Fin<JsonElement> Element<T>(T value)
        => Try.lift(() => JsonSerializer.SerializeToElement(value, Options)).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unwritable, typeof(T), inner: error));

    public static Fin<string> Serialize<T>(T value)
        => Try.lift(() => JsonSerializer.Serialize(value, Options)).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unwritable, typeof(T), inner: error));

    public static Fin<T> Deserialize<T>(string json) where T : notnull
        => Try.lift(() => JsonSerializer.Deserialize<T>(json, Options)).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, typeof(T), inner: error))
            .Bind(static Fin<T> (value) => value is { } held ? held : Fault.Of(RhinoReason.Unreadable, typeof(T)));

    public static Fin<T> Deserialize<T>(JsonElement element) where T : notnull
        => Try.lift(() => element.Deserialize<T>(Options)).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, typeof(T), inner: error))
            .Bind(static Fin<T> (value) => value is { } held ? held : Fault.Of(RhinoReason.Unreadable, typeof(T)));

    internal static double FiniteDouble(JsonElement field, string subject)
        => field.ValueKind is JsonValueKind.Number && field.TryGetDouble(out double value) && double.IsFinite(value)
            ? value
            : throw new JsonException($"Non-finite or non-numeric value for '{subject}'.");

    internal static double RequiredDouble(JsonElement node, string property)
        => node.TryGetProperty(property, out JsonElement field)
            ? FiniteDouble(field, property)
            : throw new JsonException($"Missing numeric property '{property}'.");

    internal static int RequiredInt(JsonElement node, string property)
        => node.TryGetProperty(property, out JsonElement field) && field.ValueKind is JsonValueKind.Number && field.TryGetInt32(out int value)
            ? value
            : throw new JsonException($"Missing integer property '{property}'.");

    internal static T RequiredObject<T>(JsonElement node, string property, JsonSerializerOptions options) where T : struct
        => node.TryGetProperty(property, out JsonElement field)
            ? field.Deserialize<T>(options)
            : throw new JsonException($"Missing property '{property}'.");
}

public static class GrasshopperCodecs {
    public static GrasshopperCodec<bool> Boolean { get; } = Json<bool>("System.Boolean");

    public static GrasshopperCodec<int> Integer { get; } = Json<int>("System.Int32");

    public static GrasshopperCodec<double> Number { get; } = new(
        "System.Double",
        static Fin<string> (value) => double.IsFinite(value) ? ComputeJson.Serialize(value) : Fault.Of(RhinoReason.OutOfRange, value),
        static data => ComputeJson.Deserialize<double>(data).Bind(static Fin<double> (value) => double.IsFinite(value) ? value : Fault.Of(RhinoReason.OutOfRange, value)));

    public static GrasshopperCodec<string> Text { get; } = new(
        "System.String",
        static value => ComputeJson.Serialize(value),
        static data => data.Length >= 2 && data[0] is '"' && data[^1] is '"' ? ComputeJson.Deserialize<string>(data) : data);

    public static GrasshopperCodec<Point3d> Point { get; } = ValidGeometry<Point3d>("Rhino.Geometry.Point3d", static value => value.IsValid);

    public static GrasshopperCodec<Vector3d> Vector { get; } = ValidGeometry<Vector3d>("Rhino.Geometry.Vector3d", static value => value.IsValid);

    public static GrasshopperCodec<Line> Line { get; } = ValidGeometry<Line>("Rhino.Geometry.Line", static value => value.IsValid);

    public static GrasshopperCodec<Plane> Plane { get; } = ValidGeometry<Plane>("Rhino.Geometry.Plane", static value => value.IsValid);

    public static GrasshopperCodec<Circle> Circle { get; } = ValidGeometry<Circle>("Rhino.Geometry.Circle", static value => value.IsValid);

    public static GrasshopperCodec<Arc> Arc { get; } = ValidGeometry<Arc>("Rhino.Geometry.Arc", static value => value.IsValid);

    public static GrasshopperCodec<Rectangle3d> Rectangle { get; } = ValidGeometry<Rectangle3d>("Rhino.Geometry.Rectangle3d", static value => value.IsValid);

    public static GrasshopperCodec<Box> Box { get; } = ValidGeometry<Box>("Rhino.Geometry.Box", static value => value.IsValid);

    public static GrasshopperCodec<Interval> Interval { get; } = ValidGeometry<Interval>("Rhino.Geometry.Interval", static value => value.IsValid);

    public static GrasshopperCodec<RhinoArchive> Archive { get; } = new(
        "Rhino.Runtime.CommonObject",
        static archive => archive.ToJson(),
        RhinoArchive.FromJson);

    public static GrasshopperCodec<JsonElement> JsonElement { get; } = new(
        "System.Text.Json.JsonElement",
        static element => element.GetRawText(),
        static data => Try.lift(() => System.Text.Json.JsonElement.Parse(data)).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, typeof(JsonElement), inner: error)));

    public static GrasshopperCodec<T> Common<T>(Option<SerializationOptions> options = default) where T : CommonObject
        => new(
            typeof(T).FullName ?? typeof(T).Name,
            value => RhinoArchive.FromObject(value, options).Map(static archive => archive.ToJson()),
            static data => RhinoArchive.FromJson(data).Bind(static archive => archive.ToObject<T>()));

    public static Fin<GrasshopperTree<GrasshopperItem>> EncodeTree<T>(GrasshopperTree<T> tree, GrasshopperCodec<T> codec) where T : notnull
        => tree.Traverse((path, index, value) => GrasshopperItem.Encode(value, codec)
            .MapFail(error => Fault.Of(RhinoReason.Unwritable, (path, index), inner: error)));

    public static Fin<GrasshopperTree<T>> DecodeTree<T>(GrasshopperTree<GrasshopperItem> tree, GrasshopperCodec<T> codec) where T : notnull
        => tree.Traverse((path, index, item) => item.Decode(codec)
            .MapFail(error => Fault.Of(RhinoReason.Mismatched, (path, index, item.Type, codec.TypeName), inner: error)));

    private static GrasshopperCodec<T> Json<T>(string typeName) where T : notnull
        => new(typeName, ComputeJson.Serialize, ComputeJson.Deserialize<T>);

    private static GrasshopperCodec<T> ValidGeometry<T>(string typeName, Func<T, bool> isValid) where T : struct
        => new(
            typeName,
            value => Fault.Unless(isValid(value), RhinoReason.Invalid, value).Bind(_ => ComputeJson.Serialize(value)),
            data => ComputeJson.Deserialize<T>(data).Bind(value => Fault.Unless(isValid(value), RhinoReason.Invalid, value).Map(_ => value)));
}

// --- [CONVERTERS] ----------------------------------------------------------------------

file sealed class Point3dJson : JsonConverter<Point3d> {
    public override Point3d Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        return node.ValueKind is JsonValueKind.Array && node.GetArrayLength() is 3
            ? new Point3d(
                ComputeJson.FiniteDouble(node[0], nameof(Point3d.X)),
                ComputeJson.FiniteDouble(node[1], nameof(Point3d.Y)),
                ComputeJson.FiniteDouble(node[2], nameof(Point3d.Z)))
            : new Point3d(ComputeJson.RequiredDouble(node, nameof(Point3d.X)), ComputeJson.RequiredDouble(node, nameof(Point3d.Y)), ComputeJson.RequiredDouble(node, nameof(Point3d.Z)));
    }

    public override void Write(Utf8JsonWriter writer, Point3d value, JsonSerializerOptions options) {
        writer.WriteStartObject();
        writer.WriteNumber(nameof(Point3d.X), value.X);
        writer.WriteNumber(nameof(Point3d.Y), value.Y);
        writer.WriteNumber(nameof(Point3d.Z), value.Z);
        writer.WriteEndObject();
    }
}

file sealed class Point3fJson : JsonConverter<Point3f> {
    public override Point3f Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        return new Point3f(
            (float)ComputeJson.RequiredDouble(node, nameof(Point3f.X)),
            (float)ComputeJson.RequiredDouble(node, nameof(Point3f.Y)),
            (float)ComputeJson.RequiredDouble(node, nameof(Point3f.Z)));
    }

    public override void Write(Utf8JsonWriter writer, Point3f value, JsonSerializerOptions options) {
        writer.WriteStartObject();
        writer.WriteNumber(nameof(Point3f.X), value.X);
        writer.WriteNumber(nameof(Point3f.Y), value.Y);
        writer.WriteNumber(nameof(Point3f.Z), value.Z);
        writer.WriteEndObject();
    }
}

file sealed class Point2dJson : JsonConverter<Point2d> {
    public override Point2d Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        return new Point2d(ComputeJson.RequiredDouble(node, nameof(Point2d.X)), ComputeJson.RequiredDouble(node, nameof(Point2d.Y)));
    }

    public override void Write(Utf8JsonWriter writer, Point2d value, JsonSerializerOptions options) {
        writer.WriteStartObject();
        writer.WriteNumber(nameof(Point2d.X), value.X);
        writer.WriteNumber(nameof(Point2d.Y), value.Y);
        writer.WriteEndObject();
    }
}

file sealed class Point2fJson : JsonConverter<Point2f> {
    public override Point2f Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        return new Point2f((float)ComputeJson.RequiredDouble(node, nameof(Point2f.X)), (float)ComputeJson.RequiredDouble(node, nameof(Point2f.Y)));
    }

    public override void Write(Utf8JsonWriter writer, Point2f value, JsonSerializerOptions options) {
        writer.WriteStartObject();
        writer.WriteNumber(nameof(Point2f.X), value.X);
        writer.WriteNumber(nameof(Point2f.Y), value.Y);
        writer.WriteEndObject();
    }
}

file sealed class Vector3dJson : JsonConverter<Vector3d> {
    public override Vector3d Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        return new Vector3d(ComputeJson.RequiredDouble(node, nameof(Vector3d.X)), ComputeJson.RequiredDouble(node, nameof(Vector3d.Y)), ComputeJson.RequiredDouble(node, nameof(Vector3d.Z)));
    }

    public override void Write(Utf8JsonWriter writer, Vector3d value, JsonSerializerOptions options) {
        writer.WriteStartObject();
        writer.WriteNumber(nameof(Vector3d.X), value.X);
        writer.WriteNumber(nameof(Vector3d.Y), value.Y);
        writer.WriteNumber(nameof(Vector3d.Z), value.Z);
        writer.WriteEndObject();
    }
}

file sealed class Vector3fJson : JsonConverter<Vector3f> {
    public override Vector3f Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        return new Vector3f(
            (float)ComputeJson.RequiredDouble(node, nameof(Vector3f.X)),
            (float)ComputeJson.RequiredDouble(node, nameof(Vector3f.Y)),
            (float)ComputeJson.RequiredDouble(node, nameof(Vector3f.Z)));
    }

    public override void Write(Utf8JsonWriter writer, Vector3f value, JsonSerializerOptions options) {
        writer.WriteStartObject();
        writer.WriteNumber(nameof(Vector3f.X), value.X);
        writer.WriteNumber(nameof(Vector3f.Y), value.Y);
        writer.WriteNumber(nameof(Vector3f.Z), value.Z);
        writer.WriteEndObject();
    }
}

file sealed class Vector2dJson : JsonConverter<Vector2d> {
    public override Vector2d Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        return new Vector2d(ComputeJson.RequiredDouble(node, nameof(Vector2d.X)), ComputeJson.RequiredDouble(node, nameof(Vector2d.Y)));
    }

    public override void Write(Utf8JsonWriter writer, Vector2d value, JsonSerializerOptions options) {
        writer.WriteStartObject();
        writer.WriteNumber(nameof(Vector2d.X), value.X);
        writer.WriteNumber(nameof(Vector2d.Y), value.Y);
        writer.WriteEndObject();
    }
}

file sealed class Vector2fJson : JsonConverter<Vector2f> {
    public override Vector2f Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        return new Vector2f((float)ComputeJson.RequiredDouble(node, nameof(Vector2f.X)), (float)ComputeJson.RequiredDouble(node, nameof(Vector2f.Y)));
    }

    public override void Write(Utf8JsonWriter writer, Vector2f value, JsonSerializerOptions options) {
        writer.WriteStartObject();
        writer.WriteNumber(nameof(Vector2f.X), value.X);
        writer.WriteNumber(nameof(Vector2f.Y), value.Y);
        writer.WriteEndObject();
    }
}

file sealed class LineJson : JsonConverter<Line> {
    public override Line Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        return new Line(ComputeJson.RequiredObject<Point3d>(node, nameof(Line.From), options), ComputeJson.RequiredObject<Point3d>(node, nameof(Line.To), options));
    }

    public override void Write(Utf8JsonWriter writer, Line value, JsonSerializerOptions options) {
        writer.WriteStartObject();
        writer.WritePropertyName(nameof(Line.From));
        JsonSerializer.Serialize(writer, value.From, options);
        writer.WritePropertyName(nameof(Line.To));
        JsonSerializer.Serialize(writer, value.To, options);
        writer.WriteEndObject();
    }
}

file sealed class PlaneJson : JsonConverter<Plane> {
    public override Plane Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        return new Plane(
            ComputeJson.RequiredObject<Point3d>(node, nameof(Plane.Origin), options),
            ComputeJson.RequiredObject<Vector3d>(node, nameof(Plane.XAxis), options),
            ComputeJson.RequiredObject<Vector3d>(node, nameof(Plane.YAxis), options));
    }

    public override void Write(Utf8JsonWriter writer, Plane value, JsonSerializerOptions options) {
        writer.WriteStartObject();
        writer.WritePropertyName(nameof(Plane.Origin));
        JsonSerializer.Serialize(writer, value.Origin, options);
        writer.WritePropertyName(nameof(Plane.XAxis));
        JsonSerializer.Serialize(writer, value.XAxis, options);
        writer.WritePropertyName(nameof(Plane.YAxis));
        JsonSerializer.Serialize(writer, value.YAxis, options);
        writer.WritePropertyName(nameof(Plane.ZAxis));
        JsonSerializer.Serialize(writer, value.ZAxis, options);
        writer.WriteEndObject();
    }
}

file sealed class IntervalJson : JsonConverter<Interval> {
    public override Interval Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        return new Interval(ComputeJson.RequiredDouble(node, nameof(Interval.T0)), ComputeJson.RequiredDouble(node, nameof(Interval.T1)));
    }

    public override void Write(Utf8JsonWriter writer, Interval value, JsonSerializerOptions options) {
        writer.WriteStartObject();
        writer.WriteNumber(nameof(Interval.T0), value.T0);
        writer.WriteNumber(nameof(Interval.T1), value.T1);
        writer.WriteEndObject();
    }
}

file sealed class CircleJson : JsonConverter<Circle> {
    public override Circle Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        return new Circle(ComputeJson.RequiredObject<Plane>(node, nameof(Circle.Plane), options), ComputeJson.RequiredDouble(node, nameof(Circle.Radius)));
    }

    public override void Write(Utf8JsonWriter writer, Circle value, JsonSerializerOptions options) {
        writer.WriteStartObject();
        writer.WritePropertyName(nameof(Circle.Plane));
        JsonSerializer.Serialize(writer, value.Plane, options);
        writer.WriteNumber(nameof(Circle.Radius), value.Radius);
        writer.WriteEndObject();
    }
}

file sealed class ArcJson : JsonConverter<Arc> {
    public override Arc Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        Plane plane = ComputeJson.RequiredObject<Plane>(node, nameof(Arc.Plane), options);
        double radius = ComputeJson.RequiredDouble(node, nameof(Arc.Radius));
        return node.TryGetProperty(nameof(Arc.AngleDomain), out JsonElement domain)
            ? new Arc(new Circle(plane, radius), domain.Deserialize<Interval>(options))
            : new Arc(plane, radius, ComputeJson.RequiredDouble(node, nameof(Arc.Angle)));
    }

    public override void Write(Utf8JsonWriter writer, Arc value, JsonSerializerOptions options) {
        writer.WriteStartObject();
        writer.WritePropertyName(nameof(Arc.Plane));
        JsonSerializer.Serialize(writer, value.Plane, options);
        writer.WriteNumber(nameof(Arc.Radius), value.Radius);
        writer.WritePropertyName(nameof(Arc.AngleDomain));
        JsonSerializer.Serialize(writer, value.AngleDomain, options);
        writer.WriteNumber(nameof(Arc.Angle), value.Angle);
        writer.WriteEndObject();
    }
}

file sealed class Rectangle3dJson : JsonConverter<Rectangle3d> {
    public override Rectangle3d Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        return new Rectangle3d(
            ComputeJson.RequiredObject<Plane>(node, nameof(Rectangle3d.Plane), options),
            ComputeJson.RequiredObject<Interval>(node, nameof(Rectangle3d.X), options),
            ComputeJson.RequiredObject<Interval>(node, nameof(Rectangle3d.Y), options));
    }

    public override void Write(Utf8JsonWriter writer, Rectangle3d value, JsonSerializerOptions options) {
        writer.WriteStartObject();
        writer.WritePropertyName(nameof(Rectangle3d.Plane));
        JsonSerializer.Serialize(writer, value.Plane, options);
        writer.WritePropertyName(nameof(Rectangle3d.X));
        JsonSerializer.Serialize(writer, value.X, options);
        writer.WritePropertyName(nameof(Rectangle3d.Y));
        JsonSerializer.Serialize(writer, value.Y, options);
        writer.WriteEndObject();
    }
}

file sealed class BoxJson : JsonConverter<Box> {
    public override Box Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        return new Box(
            ComputeJson.RequiredObject<Plane>(node, nameof(Box.Plane), options),
            ComputeJson.RequiredObject<Interval>(node, nameof(Box.X), options),
            ComputeJson.RequiredObject<Interval>(node, nameof(Box.Y), options),
            ComputeJson.RequiredObject<Interval>(node, nameof(Box.Z), options));
    }

    public override void Write(Utf8JsonWriter writer, Box value, JsonSerializerOptions options) {
        writer.WriteStartObject();
        writer.WritePropertyName(nameof(Box.Plane));
        JsonSerializer.Serialize(writer, value.Plane, options);
        writer.WritePropertyName(nameof(Box.X));
        JsonSerializer.Serialize(writer, value.X, options);
        writer.WritePropertyName(nameof(Box.Y));
        JsonSerializer.Serialize(writer, value.Y, options);
        writer.WritePropertyName(nameof(Box.Z));
        JsonSerializer.Serialize(writer, value.Z, options);
        writer.WriteEndObject();
    }
}

file sealed class BoundingBoxJson : JsonConverter<BoundingBox> {
    public override BoundingBox Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        return new BoundingBox(ComputeJson.RequiredObject<Point3d>(node, nameof(BoundingBox.Min), options), ComputeJson.RequiredObject<Point3d>(node, nameof(BoundingBox.Max), options));
    }

    public override void Write(Utf8JsonWriter writer, BoundingBox value, JsonSerializerOptions options) {
        writer.WriteStartObject();
        writer.WritePropertyName(nameof(BoundingBox.Min));
        JsonSerializer.Serialize(writer, value.Min, options);
        writer.WritePropertyName(nameof(BoundingBox.Max));
        JsonSerializer.Serialize(writer, value.Max, options);
        writer.WriteEndObject();
    }
}

file sealed class TransformJson : JsonConverter<Transform> {
    public override Transform Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        return new Transform {
            M00 = ComputeJson.RequiredDouble(node, nameof(Transform.M00)),
            M01 = ComputeJson.RequiredDouble(node, nameof(Transform.M01)),
            M02 = ComputeJson.RequiredDouble(node, nameof(Transform.M02)),
            M03 = ComputeJson.RequiredDouble(node, nameof(Transform.M03)),
            M10 = ComputeJson.RequiredDouble(node, nameof(Transform.M10)),
            M11 = ComputeJson.RequiredDouble(node, nameof(Transform.M11)),
            M12 = ComputeJson.RequiredDouble(node, nameof(Transform.M12)),
            M13 = ComputeJson.RequiredDouble(node, nameof(Transform.M13)),
            M20 = ComputeJson.RequiredDouble(node, nameof(Transform.M20)),
            M21 = ComputeJson.RequiredDouble(node, nameof(Transform.M21)),
            M22 = ComputeJson.RequiredDouble(node, nameof(Transform.M22)),
            M23 = ComputeJson.RequiredDouble(node, nameof(Transform.M23)),
            M30 = ComputeJson.RequiredDouble(node, nameof(Transform.M30)),
            M31 = ComputeJson.RequiredDouble(node, nameof(Transform.M31)),
            M32 = ComputeJson.RequiredDouble(node, nameof(Transform.M32)),
            M33 = ComputeJson.RequiredDouble(node, nameof(Transform.M33)),
        };
    }

    public override void Write(Utf8JsonWriter writer, Transform value, JsonSerializerOptions options) {
        writer.WriteStartObject();
        writer.WriteNumber(nameof(Transform.M00), value.M00);
        writer.WriteNumber(nameof(Transform.M01), value.M01);
        writer.WriteNumber(nameof(Transform.M02), value.M02);
        writer.WriteNumber(nameof(Transform.M03), value.M03);
        writer.WriteNumber(nameof(Transform.M10), value.M10);
        writer.WriteNumber(nameof(Transform.M11), value.M11);
        writer.WriteNumber(nameof(Transform.M12), value.M12);
        writer.WriteNumber(nameof(Transform.M13), value.M13);
        writer.WriteNumber(nameof(Transform.M20), value.M20);
        writer.WriteNumber(nameof(Transform.M21), value.M21);
        writer.WriteNumber(nameof(Transform.M22), value.M22);
        writer.WriteNumber(nameof(Transform.M23), value.M23);
        writer.WriteNumber(nameof(Transform.M30), value.M30);
        writer.WriteNumber(nameof(Transform.M31), value.M31);
        writer.WriteNumber(nameof(Transform.M32), value.M32);
        writer.WriteNumber(nameof(Transform.M33), value.M33);
        writer.WriteEndObject();
    }
}

file sealed class MeshFaceJson : JsonConverter<MeshFace> {
    public override MeshFace Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        return new MeshFace(
            ComputeJson.RequiredInt(node, nameof(MeshFace.A)),
            ComputeJson.RequiredInt(node, nameof(MeshFace.B)),
            ComputeJson.RequiredInt(node, nameof(MeshFace.C)),
            ComputeJson.RequiredInt(node, nameof(MeshFace.D)));
    }

    public override void Write(Utf8JsonWriter writer, MeshFace value, JsonSerializerOptions options) {
        writer.WriteStartObject();
        writer.WriteNumber(nameof(MeshFace.A), value.A);
        writer.WriteNumber(nameof(MeshFace.B), value.B);
        writer.WriteNumber(nameof(MeshFace.C), value.C);
        writer.WriteNumber(nameof(MeshFace.D), value.D);
        writer.WriteEndObject();
    }
}

file sealed class RhinoArchiveJson : JsonConverter<RhinoArchive> {
    public override RhinoArchive Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        return RhinoArchive.FromJson(node.GetRawText()).IfFail(static error => throw new JsonException(error.Message, error.ToException()));
    }

    public override void Write(Utf8JsonWriter writer, RhinoArchive value, JsonSerializerOptions options) {
        using JsonDocument document = JsonDocument.Parse(value.ToJson());
        document.RootElement.WriteTo(writer);
    }
}
