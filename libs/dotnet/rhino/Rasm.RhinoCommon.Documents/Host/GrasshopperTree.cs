using System.Buffers;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.IO.Compression;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.Data;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Host;

// --- [MODELS] --------------------------------------------------------------------------

[JsonConverter(typeof(GrasshopperPathJson))]
public sealed record GrasshopperPath : IComparable<GrasshopperPath> {
    private GrasshopperPath(Seq<int> indices) => Indices = indices;

    public static GrasshopperPath Root { get; } = new([0]);

    public Seq<int> Indices { get; }

    public int Depth => Indices.Count;

    public Option<GrasshopperPath> Parent => Indices.Count switch { > 1 => new GrasshopperPath(Indices.Init), _ => None };

    public static Fin<GrasshopperPath> From(params Seq<int> indices)
        => from present in Fault.Unless(!indices.IsEmpty, RhinoReason.Invalid, typeof(GrasshopperPath))
           from valid in Calls.Each(indices, static (segment, index) => Fault.Unless(segment >= 0, RhinoReason.OutOfRange, segment, index).Map(_ => segment))
           select new GrasshopperPath(valid);

    public static Fin<GrasshopperPath> Parse(string text)
        => (text.Trim() switch { ['{', .. var body, '}'] => body, var bare => bare }).Split(';', StringSplitOptions.TrimEntries) switch {
            [.. var segments, ""] when segments.Length > 0 => Segments(text, segments),
            var segments => Segments(text, segments),
        };

    public Fin<GrasshopperPath> Append(int index) => Fault.Unless(index >= 0, RhinoReason.OutOfRange, index).Map(_ => Child(index));

    public Fin<GrasshopperPath> Shift(int offset)
        => offset switch {
            0 => this,
            > 0 when offset < Indices.Count => new GrasshopperPath(Indices.Skip(offset)),
            < 0 when -offset < Indices.Count => new GrasshopperPath(Indices.Take(Indices.Count + offset)),
            _ => Fault.Of(RhinoReason.OutOfRange, (this, offset)),
        };

    internal GrasshopperPath Child(int index) => new(Indices.Add(index));

    public int CompareTo(GrasshopperPath? other)
        => other switch {
            null => 1,
            { Indices: var theirs } => Indices.Zip(theirs, static (left, right) => left.CompareTo(right)).Find(static order => order is not 0)
                .IfNone(() => Indices.Count.CompareTo(theirs.Count)),
        };

    public override string ToString() => $"{{{string.Join(';', Indices.Map(static segment => segment.ToString(CultureInfo.InvariantCulture)))}}}";

    public static bool operator <(GrasshopperPath left, GrasshopperPath right) => left.CompareTo(right) < 0;

    public static bool operator <=(GrasshopperPath left, GrasshopperPath right) => left.CompareTo(right) <= 0;

    public static bool operator >(GrasshopperPath left, GrasshopperPath right) => left.CompareTo(right) > 0;

    public static bool operator >=(GrasshopperPath left, GrasshopperPath right) => left.CompareTo(right) >= 0;

    private static Fin<GrasshopperPath> Segments(string text, string[] segments)
        => Calls.Each(toSeq(segments), (segment, index) => int.TryParse(segment, NumberStyles.None, CultureInfo.InvariantCulture, out int value)
                ? Fin.Succ(value)
                : Fault.Of(RhinoReason.Unqualified, (text, segment), index))
            .Map(static indices => new GrasshopperPath(indices));
}

public sealed record GrasshopperItem(string Type, string Data) {
    public static Fin<GrasshopperItem> Encode<T>(T value, GrasshopperCodec<T> codec) where T : notnull
        => codec.Encode(value).Map(data => new GrasshopperItem(codec.Kind(value), data));

    public Fin<T> Decode<T>(GrasshopperCodec<T> codec) where T : notnull => codec.Decode(Data);
}

public sealed record GrasshopperCodec<T>(Func<T, string> Kind, Func<T, Fin<string>> Encode, Func<string, Fin<T>> Decode) where T : notnull;

public static class GrasshopperTree {
    public static GrasshopperTree<T> Empty<T>() where T : notnull => new([]);

    public static GrasshopperTree<T> OfItem<T>(T value) where T : notnull => OfList(Seq(Some(value)));

    public static GrasshopperTree<T> OfValues<T>(Seq<T> items) where T : notnull => OfList(items.Map(static value => Some(value)));

    public static GrasshopperTree<T> OfList<T>(Seq<Option<T>> items) where T : notnull => new(Map((GrasshopperPath.Root, items.Strict())));

    public static Fin<GrasshopperTree<T>> OfBranches<T>(Seq<(GrasshopperPath Path, Seq<Option<T>> Items)> branches) where T : notnull
        => Conversions.Unique(branches.Strict(), static row => row.Path)
            .Map(static rows => new GrasshopperTree<T>(toMap(rows.Map(static row => (row.Path, row.Items.Strict())))));
}

public sealed record GrasshopperTree<T>(Map<GrasshopperPath, Seq<Option<T>>> Branches) where T : notnull {
    public Seq<GrasshopperPath> Paths => toSeq(Branches.Keys);

    public int BranchCount => Branches.Count;

    public int SlotCount => Branches.Values.Sum(static items => items.Count);

    public int ItemCount => Branches.Values.Sum(static items => items.Somes().Count);

    public Seq<T> Values => toSeq(Branches.Values).Bind(static items => items.Somes());

    public Option<Seq<Option<T>>> Branch(GrasshopperPath path) => Branches.Find(path);

    public Option<T> Item(GrasshopperPath path, int index)
        => Branches.Find(path).Bind(items => index switch { >= 0 when index < items.Count => items[index], _ => None });

    public GrasshopperTree<T> WithBranch(GrasshopperPath path, Seq<Option<T>> items) => new(Branches.AddOrUpdate(path, items.Strict()));

    public GrasshopperTree<TOut> Map<TOut>(Func<T, TOut> map) where TOut : notnull => Map((_, _, value) => map(value));

    public GrasshopperTree<TOut> Map<TOut>(Func<GrasshopperPath, int, T, TOut> map) where TOut : notnull
        => new(Branches.Map((path, items) => items.Map((item, index) => item.Map(held => map(path, index, held))).Strict()));

    public Fin<GrasshopperTree<TOut>> Traverse<TOut>(Func<GrasshopperPath, int, T, Fin<TOut>> step) where TOut : notnull
        => toSeq(Branches.Pairs)
            .Traverse(pair => pair.Value.Map((item, index) => item.Traverse(held => step(pair.Key, index, held)).As()).Traverse(static slot => slot).As()
                .Map(items => (pair.Key, items.Strict())))
            .As()
            .Map(static rows => new GrasshopperTree<TOut>(toMap(rows)));

    public Seq<Option<T>> Flatten() => toSeq(Branches.Values).Bind(static items => items);

    public Fin<GrasshopperTree<T>> Graft()
        => GrasshopperTree.OfBranches<T>(toSeq(Branches.Pairs).Bind(static pair => pair.Value switch {
            { IsEmpty: true } => Seq((pair.Key, Seq<Option<T>>())),
            var items => items.Map((item, index) => (pair.Key.Child(index), Seq(item))),
        }));
}

public sealed class RhinoArchive : IEquatable<RhinoArchive> {
    private RhinoArchive(int version, uint openNurbs, byte[] data) => (Version, OpenNurbs, _data, Digest) = (version, openNurbs, data, ContentDigest.Compute(DigestKind.Sha256, data));

    private readonly byte[] _data;

    public int Version { get; }

    public uint OpenNurbs { get; }

    public ContentDigest Digest { get; }

    public ReadOnlyMemory<byte> Data => _data;

    public static Fin<RhinoArchive> From(int version, uint openNurbs, ReadOnlySpan<byte> data) => Admitted(version, openNurbs, data.ToArray());

    public static Fin<RhinoArchive> FromJson(string json)
        => Try.lift(() => JsonSerializer.Deserialize(json, HostArchives.Default.HostArchive)).Run()
            .MapFail(static error => Fault.Of(RhinoReason.Unreadable, typeof(RhinoArchive), inner: error))
            .Bind(static archive => Conversions.Required(archive, subject: typeof(RhinoArchive)))
            .Bind(static held => Admitted(held.Version, held.OpenNurbs, held.Data));

    public static Fin<RhinoArchive> FromObject(CommonObject value, Option<SerializationOptions> options = default) => Serialized(value, options).Bind(FromJson);

    public string ToJson() => JsonSerializer.Serialize(new HostArchive(Version, OpenNurbs, _data), HostArchives.Default.HostArchive);

    public Fin<T> ToObject<T>() where T : CommonObject
        => Try.lift(() => CommonObject.FromBase64String(Version, unchecked((int)OpenNurbs), Convert.ToBase64String(_data))).Run()
            .MapFail(static error => Fault.Of(RhinoReason.Unreadable, typeof(T), inner: error))
            .Bind(static value => Calls.Checked<T>(value, typeof(T)));

    public bool Equals([NotNullWhen(true)] RhinoArchive? other)
        => other is not null && Version == other.Version && OpenNurbs == other.OpenNurbs && Digest == other.Digest && _data.AsSpan().SequenceEqual(other._data);

    public override bool Equals([NotNullWhen(true)] object? obj) => obj is RhinoArchive other && Equals(other);

    public override int GetHashCode() => HashCode.Combine(Version, OpenNurbs, Digest);

    internal static Fin<string> Serialized(CommonObject value, Option<SerializationOptions> options)
        => Try.lift(() => value.ToJSON(options.IfNone(static () => new SerializationOptions()))).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unwritable, value.GetType(), inner: error))
            .Bind(json => Conversions.Present(json).ToFin(Fault.Of(RhinoReason.Unwritable, value.GetType())));

    internal static Fin<T> Deserialized<T>(string json) where T : CommonObject
        => Try.lift(() => CommonObject.FromJSON(json)).Run()
            .MapFail(static error => Fault.Of(RhinoReason.Unreadable, typeof(T), inner: error))
            .Bind(static value => Calls.Checked<T>(value, typeof(T)));

    private static Fin<RhinoArchive> Admitted(int version, uint openNurbs, byte[] data)
        => from released in Fault.Unless(version > 0, RhinoReason.OutOfRange, version)
           from present in Fault.Unless(data.Length > 0, RhinoReason.Invalid, typeof(RhinoArchive))
           select new RhinoArchive(version, openNurbs, data);
}

public sealed class GrasshopperArchive : IEquatable<GrasshopperArchive> {
    private GrasshopperArchive(byte[] data) => (_data, CompressedDigest) = (data, ContentDigest.Compute(DigestKind.Sha256, data));

    private readonly byte[] _data;

    public ReadOnlyMemory<byte> Data => _data;

    public ContentDigest CompressedDigest { get; }

    public static Fin<GrasshopperArchive> FromBytes(ReadOnlySpan<byte> bytes) => Admitted(bytes.ToArray());

    public static Fin<GrasshopperArchive> FromBase64(string base64)
        => Try.lift(() => Convert.FromBase64String(base64)).Run()
            .MapFail(static error => Fault.Of(RhinoReason.Unreadable, typeof(GrasshopperArchive), inner: error))
            .Bind(Admitted);

    public string ToBase64() => Convert.ToBase64String(_data);

    public Fin<ReadOnlyMemory<byte>> Inflate(int limit)
        => Fault.Unless(limit > 0, RhinoReason.OutOfRange, limit)
            .Bind(_ => Decompressed(limit).RunSafe())
            .MapFail(static error => error.IsExceptional ? Fault.Of(RhinoReason.Unreadable, typeof(GrasshopperArchive), inner: error) : error);

    private IO<ReadOnlyMemory<byte>> Decompressed(int limit)
        => (from source in use(Decompressor)
            from target in use(static () => new MemoryStream())
            from scratch in use(static () => MemoryPool<byte>.Shared.Rent())
            from bytes in Monad.recur<IO, Unit, ReadOnlyMemory<byte>>(unit, _ => ReadChunk(source, target, scratch.Memory, limit)).As()
            select bytes).Bracket();

    private static IO<Next<Unit, ReadOnlyMemory<byte>>> ReadChunk(Stream source, MemoryStream target, Memory<byte> scratch, int limit)
        => from count in IO.lift(() => source.Read(scratch.Span[..(int)long.Min(scratch.Length, limit - target.Length + 1L)]))
           let total = target.Length + count
           from validated in IO.lift(Fault.Unless(total <= limit, RhinoReason.OutOfRange, (Limit: limit, Read: total)))
           from written in IO.lift(() => target.Write(scratch.Span[..count]))
           select count is 0 ? Next.Done<Unit, ReadOnlyMemory<byte>>(target.ToArray()) : Next.Loop<Unit, ReadOnlyMemory<byte>>(unit);

    public Fin<ContentDigest> InflatedDigest(int limit) => Inflate(limit).Map(static bytes => ContentDigest.Compute(DigestKind.Sha256, bytes.Span));

    public bool Equals([NotNullWhen(true)] GrasshopperArchive? other)
        => other is not null && CompressedDigest == other.CompressedDigest && _data.AsSpan().SequenceEqual(other._data);

    public override bool Equals([NotNullWhen(true)] object? obj) => obj is GrasshopperArchive other && Equals(other);

    public override int GetHashCode() => CompressedDigest.GetHashCode();

    private static Fin<GrasshopperArchive> Admitted(byte[] data) => Fault.Unless(data.Length > 0, RhinoReason.Invalid, typeof(GrasshopperArchive)).Map(_ => new GrasshopperArchive(data));

    private Stream Decompressor()
        => _data is [0x1F, 0x8B, ..]
            ? new GZipStream(new MemoryStream(_data, writable: false), CompressionMode.Decompress)
            : new DeflateStream(new MemoryStream(_data, writable: false), CompressionMode.Decompress);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ComputeJson {
    public static JsonSerializerOptions Options { get; } = new() {
        PropertyNameCaseInsensitive = true,
        RespectNullableAnnotations = true,
        RespectRequiredConstructorParameters = true,
        Converters = {
            new FieldsJson<Point3d>(
                static (node, _) => node is { ValueKind: JsonValueKind.Array } && node.GetArrayLength() is 3
                    ? new Point3d(Node.Finite(node[0]), Node.Finite(node[1]), Node.Finite(node[2]))
                    : new Point3d(Node.Number(node, nameof(Point3d.X)), Node.Number(node, nameof(Point3d.Y)), Node.Number(node, nameof(Point3d.Z))),
                static value => [(nameof(value.X), value.X), (nameof(value.Y), value.Y), (nameof(value.Z), value.Z)]),
            new FieldsJson<Point3f>(
                static (node, _) => new Point3f((float)Node.Number(node, nameof(Point3f.X)), (float)Node.Number(node, nameof(Point3f.Y)), (float)Node.Number(node, nameof(Point3f.Z))),
                static value => [(nameof(value.X), value.X), (nameof(value.Y), value.Y), (nameof(value.Z), value.Z)]),
            new FieldsJson<Point2d>(
                static (node, _) => new Point2d(Node.Number(node, nameof(Point2d.X)), Node.Number(node, nameof(Point2d.Y))),
                static value => [(nameof(value.X), value.X), (nameof(value.Y), value.Y)]),
            new FieldsJson<Point2f>(
                static (node, _) => new Point2f((float)Node.Number(node, nameof(Point2f.X)), (float)Node.Number(node, nameof(Point2f.Y))),
                static value => [(nameof(value.X), value.X), (nameof(value.Y), value.Y)]),
            new FieldsJson<Vector3d>(
                static (node, _) => new Vector3d(Node.Number(node, nameof(Vector3d.X)), Node.Number(node, nameof(Vector3d.Y)), Node.Number(node, nameof(Vector3d.Z))),
                static value => [(nameof(value.X), value.X), (nameof(value.Y), value.Y), (nameof(value.Z), value.Z)]),
            new FieldsJson<Vector3f>(
                static (node, _) => new Vector3f((float)Node.Number(node, nameof(Vector3f.X)), (float)Node.Number(node, nameof(Vector3f.Y)), (float)Node.Number(node, nameof(Vector3f.Z))),
                static value => [(nameof(value.X), value.X), (nameof(value.Y), value.Y), (nameof(value.Z), value.Z)]),
            new FieldsJson<Vector2d>(
                static (node, _) => new Vector2d(Node.Number(node, nameof(Vector2d.X)), Node.Number(node, nameof(Vector2d.Y))),
                static value => [(nameof(value.X), value.X), (nameof(value.Y), value.Y)]),
            new FieldsJson<Vector2f>(
                static (node, _) => new Vector2f((float)Node.Number(node, nameof(Vector2f.X)), (float)Node.Number(node, nameof(Vector2f.Y))),
                static value => [(nameof(value.X), value.X), (nameof(value.Y), value.Y)]),
            new FieldsJson<Interval>(
                static (node, _) => new Interval(Node.Number(node, nameof(Interval.T0)), Node.Number(node, nameof(Interval.T1))),
                static value => [(nameof(value.T0), value.T0), (nameof(value.T1), value.T1)]),
            new FieldsJson<Line>(
                static (node, options) => new Line(Node.Value<Point3d>(node, nameof(Line.From), options), Node.Value<Point3d>(node, nameof(Line.To), options)),
                static value => [(nameof(value.From), value.From), (nameof(value.To), value.To)]),
            new FieldsJson<Plane>(
                static (node, options) => new Plane(
                    Node.Value<Point3d>(node, nameof(Plane.Origin), options), Node.Value<Vector3d>(node, nameof(Plane.XAxis), options), Node.Value<Vector3d>(node, nameof(Plane.YAxis), options)),
                static value => [(nameof(value.Origin), value.Origin), (nameof(value.XAxis), value.XAxis), (nameof(value.YAxis), value.YAxis), (nameof(value.ZAxis), value.ZAxis)]),
            new FieldsJson<Circle>(
                static (node, options) => new Circle(Node.Value<Plane>(node, nameof(Circle.Plane), options), Node.Number(node, nameof(Circle.Radius))),
                static value => [(nameof(value.Plane), value.Plane), (nameof(value.Radius), value.Radius)]),
            new FieldsJson<Arc>(
                static (node, options) => node.TryGetProperty(nameof(Arc.AngleDomain), out JsonElement domain)
                    ? new Arc(new Circle(Node.Value<Plane>(node, nameof(Arc.Plane), options), Node.Number(node, nameof(Arc.Radius))), domain.Deserialize<Interval>(options))
                    : new Arc(new Circle(Node.Value<Plane>(node, nameof(Arc.Plane), options), Node.Number(node, nameof(Arc.Radius))), Node.Number(node, nameof(Arc.Angle))),
                static value => [(nameof(value.Plane), value.Plane), (nameof(value.Radius), value.Radius), (nameof(value.AngleDomain), value.AngleDomain), (nameof(value.Angle), value.Angle)]),
            new FieldsJson<Rectangle3d>(
                static (node, options) => new Rectangle3d(
                    Node.Value<Plane>(node, nameof(Rectangle3d.Plane), options), Node.Value<Interval>(node, nameof(Rectangle3d.X), options), Node.Value<Interval>(node, nameof(Rectangle3d.Y), options)),
                static value => [(nameof(value.Plane), value.Plane), (nameof(value.X), value.X), (nameof(value.Y), value.Y)]),
            new FieldsJson<Box>(
                static (node, options) => new Box(
                    Node.Value<Plane>(node, nameof(Box.Plane), options),
                    Node.Value<Interval>(node, nameof(Box.X), options),
                    Node.Value<Interval>(node, nameof(Box.Y), options),
                    Node.Value<Interval>(node, nameof(Box.Z), options)),
                static value => [(nameof(value.Plane), value.Plane), (nameof(value.X), value.X), (nameof(value.Y), value.Y), (nameof(value.Z), value.Z)]),
            new FieldsJson<BoundingBox>(
                static (node, options) => new BoundingBox(Node.Value<Point3d>(node, nameof(BoundingBox.Min), options), Node.Value<Point3d>(node, nameof(BoundingBox.Max), options)),
                static value => [(nameof(value.Min), value.Min), (nameof(value.Max), value.Max)]),
            new FieldsJson<Transform>(
                static (node, _) => new Transform {
                    M00 = Node.Number(node, nameof(Transform.M00)), M01 = Node.Number(node, nameof(Transform.M01)),
                    M02 = Node.Number(node, nameof(Transform.M02)), M03 = Node.Number(node, nameof(Transform.M03)),
                    M10 = Node.Number(node, nameof(Transform.M10)), M11 = Node.Number(node, nameof(Transform.M11)),
                    M12 = Node.Number(node, nameof(Transform.M12)), M13 = Node.Number(node, nameof(Transform.M13)),
                    M20 = Node.Number(node, nameof(Transform.M20)), M21 = Node.Number(node, nameof(Transform.M21)),
                    M22 = Node.Number(node, nameof(Transform.M22)), M23 = Node.Number(node, nameof(Transform.M23)),
                    M30 = Node.Number(node, nameof(Transform.M30)), M31 = Node.Number(node, nameof(Transform.M31)),
                    M32 = Node.Number(node, nameof(Transform.M32)), M33 = Node.Number(node, nameof(Transform.M33)),
                },
                static value => [
                    (nameof(value.M00), value.M00), (nameof(value.M01), value.M01), (nameof(value.M02), value.M02), (nameof(value.M03), value.M03),
                    (nameof(value.M10), value.M10), (nameof(value.M11), value.M11), (nameof(value.M12), value.M12), (nameof(value.M13), value.M13),
                    (nameof(value.M20), value.M20), (nameof(value.M21), value.M21), (nameof(value.M22), value.M22), (nameof(value.M23), value.M23),
                    (nameof(value.M30), value.M30), (nameof(value.M31), value.M31), (nameof(value.M32), value.M32), (nameof(value.M33), value.M33),
                ]),
            new FieldsJson<MeshFace>(
                static (node, _) => new MeshFace(Node.Whole(node, nameof(MeshFace.A)), Node.Whole(node, nameof(MeshFace.B)), Node.Whole(node, nameof(MeshFace.C)), Node.Whole(node, nameof(MeshFace.D))),
                static value => [(nameof(value.A), value.A), (nameof(value.B), value.B), (nameof(value.C), value.C), (nameof(value.D), value.D)]),
            new RhinoArchiveJson(),
        },
    };

    public static Fin<JsonElement> Element<T>(T value)
        => Try.lift(() => JsonSerializer.SerializeToElement(value, Options)).Run().MapFail(static error => Fault.Of(RhinoReason.Unwritable, typeof(T), inner: error));

    public static Fin<string> Serialize<T>(T value)
        => Try.lift(() => JsonSerializer.Serialize(value, Options)).Run().MapFail(static error => Fault.Of(RhinoReason.Unwritable, typeof(T), inner: error));

    public static Fin<T> Deserialize<T>(string json) where T : notnull => Decoded(() => JsonSerializer.Deserialize<T>(json, Options));

    public static Fin<T> Deserialize<T>(JsonElement element) where T : notnull => Decoded(() => element.Deserialize<T>(Options));

    private static Fin<T> Decoded<T>(Func<T?> read) where T : notnull
        => Try.lift(read).Run()
            .MapFail(static error => Fault.Of(RhinoReason.Unreadable, typeof(T), inner: error))
            .Bind(static value => Optional(value).ToFin(Fault.Of(RhinoReason.Unreadable, typeof(T))));
}

public static class GrasshopperCodecs {
    public static GrasshopperCodec<bool> Boolean { get; } = Json<bool>(static _ => true, RhinoReason.Invalid);

    public static GrasshopperCodec<int> Integer { get; } = Json<int>(static _ => true, RhinoReason.Invalid);

    public static GrasshopperCodec<double> Number { get; } = Json<double>(double.IsFinite, RhinoReason.OutOfRange);

    public static GrasshopperCodec<string> Text { get; } = new(Kind, ComputeJson.Serialize, static data => data is ['"', .., '"'] ? ComputeJson.Deserialize<string>(data) : data);

    public static GrasshopperCodec<Point3d> Point { get; } = Json<Point3d>(static value => value.IsValid, RhinoReason.Invalid);

    public static GrasshopperCodec<Vector3d> Vector { get; } = Json<Vector3d>(static value => value.IsValid, RhinoReason.Invalid);

    public static GrasshopperCodec<Line> Line { get; } = Json<Line>(static value => value.IsValid, RhinoReason.Invalid);

    public static GrasshopperCodec<Plane> Plane { get; } = Json<Plane>(static value => value.IsValid, RhinoReason.Invalid);

    public static GrasshopperCodec<Circle> Circle { get; } = Json<Circle>(static value => value.IsValid, RhinoReason.Invalid);

    public static GrasshopperCodec<Arc> Arc { get; } = Json<Arc>(static value => value.IsValid, RhinoReason.Invalid);

    public static GrasshopperCodec<Rectangle3d> Rectangle { get; } = Json<Rectangle3d>(static value => value.IsValid, RhinoReason.Invalid);

    public static GrasshopperCodec<Box> Box { get; } = Json<Box>(static value => value.IsValid, RhinoReason.Invalid);

    public static GrasshopperCodec<Interval> Interval { get; } = Json<Interval>(static value => value.IsValid, RhinoReason.Invalid);

    public static GrasshopperCodec<RhinoArchive> Archive { get; } = new(static _ => typeof(CommonObject).ToString(), static archive => archive.ToJson(), RhinoArchive.FromJson);

    public static GrasshopperCodec<T> Common<T>(Option<SerializationOptions> options = default) where T : CommonObject
        => new(Kind, value => RhinoArchive.Serialized(value, options), RhinoArchive.Deserialized<T>);

    public static Fin<GrasshopperTree<GrasshopperItem>> EncodeTree<T>(GrasshopperTree<T> tree, GrasshopperCodec<T> codec) where T : notnull
        => tree.Traverse((path, index, value) => GrasshopperItem.Encode(value, codec).MapFail(error => Fault.Of(RhinoReason.Unwritable, (path, index), inner: error)));

    public static Fin<GrasshopperTree<T>> DecodeTree<T>(GrasshopperTree<GrasshopperItem> tree, GrasshopperCodec<T> codec) where T : notnull
        => tree.Traverse((path, index, item) => item.Decode(codec).MapFail(error => Fault.Of(RhinoReason.Mismatched, (path, index, item.Type, typeof(T).ToString()), inner: error)));

    private static string Kind<T>(T value) where T : notnull => value.GetType().ToString();

    private static GrasshopperCodec<T> Json<T>(Func<T, bool> valid, RhinoReason reason) where T : notnull
        => new(
            Kind,
            value => Fault.Unless(valid(value), reason, value).Bind(_ => ComputeJson.Serialize(value)),
            data => ComputeJson.Deserialize<T>(data).Bind(value => Fault.Unless(valid(value), reason, value).Map(_ => value)));
}

// --- [CONVERTERS] ----------------------------------------------------------------------

internal sealed class GrasshopperPathJson : JsonConverter<GrasshopperPath> {
    public override GrasshopperPath Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) => Decoded(reader.GetString());

    public override void Write(Utf8JsonWriter writer, GrasshopperPath value, JsonSerializerOptions options) => writer.WriteStringValue(value.ToString());

    public override GrasshopperPath ReadAsPropertyName(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) => Decoded(reader.GetString());

    public override void WriteAsPropertyName(Utf8JsonWriter writer, GrasshopperPath value, JsonSerializerOptions options) => writer.WritePropertyName(value.ToString());

    private static GrasshopperPath Decoded(string? text)
        => Conversions.Present(text).ToFin(Fault.Of(RhinoReason.Unqualified, typeof(GrasshopperPath))).Bind(GrasshopperPath.Parse)
            .IfFail(static error => throw new JsonException(error.Message, error.ToException()));
}

file sealed class FieldsJson<T>(Func<JsonElement, JsonSerializerOptions, T> read, Func<T, Seq<(string Name, object Value)>> fields) : JsonConverter<T> where T : struct {
    public override T Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) => read(JsonElement.ParseValue(ref reader), options);

    public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, fields(value).ToDictionary(static field => field.Name, static field => field.Value, StringComparer.Ordinal), options);
}

file sealed class RhinoArchiveJson : JsonConverter<RhinoArchive> {
    public override RhinoArchive Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => RhinoArchive.FromJson(JsonElement.ParseValue(ref reader).GetRawText()).IfFail(static error => throw new JsonException(error.Message, error.ToException()));

    public override void Write(Utf8JsonWriter writer, RhinoArchive value, JsonSerializerOptions options) => writer.WriteRawValue(value.ToJson());
}

file static class Node {
    public static double Finite(JsonElement field)
        => field.ValueKind is JsonValueKind.Number && field.TryGetDouble(out double value) && double.IsFinite(value) ? value : throw new JsonException(field.GetRawText());

    public static double Number(JsonElement node, string name) => node.TryGetProperty(name, out JsonElement field) ? Finite(field) : throw new JsonException(name);

    public static int Whole(JsonElement node, string name)
        => node.TryGetProperty(name, out JsonElement field) && field.ValueKind is JsonValueKind.Number && field.TryGetInt32(out int value) ? value : throw new JsonException(name);

    public static T Value<T>(JsonElement node, string name, JsonSerializerOptions options) where T : struct
        => node.TryGetProperty(name, out JsonElement field) ? field.Deserialize<T>(options) : throw new JsonException(name);
}
