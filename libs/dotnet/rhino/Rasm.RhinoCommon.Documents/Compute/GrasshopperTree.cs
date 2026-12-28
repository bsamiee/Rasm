using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

[JsonConverter(typeof(GrasshopperPathJson))]
public sealed record GrasshopperPath : IComparable<GrasshopperPath> {
    public static GrasshopperPath Root { get; } = new([0]);

    public Seq<int> Indices { get; }

    private GrasshopperPath(Seq<int> indices) => Indices = indices;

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
            < 0 when offset > -Indices.Count => new GrasshopperPath(Indices.Take(Indices.Count + offset)),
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
    public static Fin<GrasshopperItem> Of(object value, Option<int> rhinoVersion = default)
        => value switch {
            GrasshopperItem item => item,
            RhinoArchive archive => new GrasshopperItem(typeof(CommonObject).ToString(), archive.ToJson()),
            CommonObject geometry => RhinoArchive.FromObject(geometry, rhinoVersion.Map(static version => new SerializationOptions { RhinoVersion = version }))
                .Map(archive => new GrasshopperItem(geometry.GetType().ToString(), archive.ToJson())),
            _ => Valid(value).Bind(_ => ComputeJson.Serialize(value)).Map(data => new GrasshopperItem(value.GetType().ToString(), data)),
        };

    public Fin<T> Read<T>() where T : notnull
        => (typeof(T) == typeof(string) && Data is not ['"', .., '"'] ? Conversions.Cast<T>(Data) : ComputeJson.Deserialize<T>(Data))
            .Bind(static value => Valid(value).Map(_ => value));

    private static Fin<Unit> Valid(object value)
        => Fault.Unless(value switch {
            double number => double.IsFinite(number),
            Point3d point => point.IsValid,
            Vector3d vector => vector.IsValid,
            Line line => line.IsValid,
            Plane plane => plane.IsValid,
            Circle circle => circle.IsValid,
            Arc arc => arc.IsValid,
            Rectangle3d rectangle => rectangle.IsValid,
            Box box => box.IsValid,
            Interval interval => interval.IsValid,
            _ => true,
        }, value is double ? RhinoReason.OutOfRange : RhinoReason.Invalid, value);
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
        => GrasshopperTree.OfBranches(toSeq(Branches.Pairs).Bind(static pair => pair.Value switch {
            { IsEmpty: true } => Seq((pair.Key, Seq<Option<T>>())),
            var items => items.Map((item, index) => (pair.Key.Child(index), Seq(item))),
        }));
}

internal sealed class GrasshopperPathJson : JsonConverter<GrasshopperPath> {
    public override GrasshopperPath Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) => Decoded(reader.GetString());

    public override void Write(Utf8JsonWriter writer, GrasshopperPath value, JsonSerializerOptions options) => writer.WriteStringValue(value.ToString());

    public override GrasshopperPath ReadAsPropertyName(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) => Decoded(reader.GetString());

    public override void WriteAsPropertyName(Utf8JsonWriter writer, GrasshopperPath value, JsonSerializerOptions options) => writer.WritePropertyName(value.ToString());

    private static GrasshopperPath Decoded(string? text)
        => Conversions.Present(text).ToFin(Fault.Of(RhinoReason.Unqualified, typeof(GrasshopperPath))).Bind(GrasshopperPath.Parse)
            .IfFail(static error => throw new JsonException(error.Message, error.ToException()));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GrasshopperTree {
    public static GrasshopperTree<T> Of<T>(params Seq<T> values) where T : notnull => OfList(values.Map(static value => Some(value)));

    public static GrasshopperTree<T> OfList<T>(Seq<Option<T>> items) where T : notnull => new(Map((GrasshopperPath.Root, items.Strict())));

    public static Fin<GrasshopperTree<T>> OfBranches<T>(Seq<(GrasshopperPath Path, Seq<Option<T>> Items)> branches) where T : notnull
        => Conversions.Unique(branches.Strict(), static row => row.Path)
            .Map(static rows => new GrasshopperTree<T>(toMap(rows.Map(static row => (row.Path, row.Items.Strict())))));

    extension(GrasshopperTree<GrasshopperItem> tree) {
        public Fin<GrasshopperTree<T>> Read<T>() where T : notnull
            => tree.Traverse((path, index, item) => item.Read<T>().MapFail(error => Fault.Of(RhinoReason.Mismatched, (path, index, item.Type, typeof(T).ToString()), inner: error)));
    }
}
