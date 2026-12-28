using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.RhinoCommon.Documents.Files;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed class CoordinatesJson<T, TNumber>(
    Func<TNumber, TNumber, TNumber, T> create, Func<T, (TNumber X, TNumber Y, Option<TNumber> Z)> coords,
    bool planar = false, bool legacyArray = false) : JsonConverter<T>
    where T : struct where TNumber : System.Numerics.IFloatingPointIeee754<TNumber> {
    public override T Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        return legacyArray && node is { ValueKind: JsonValueKind.Array } && node.GetArrayLength() is 3
            ? create(Finite(Node.Finite(node[0])), Finite(Node.Finite(node[1])), Finite(Node.Finite(node[2])))
            : create(Finite(Node.Number(node, nameof(Point3d.X))), Finite(Node.Number(node, nameof(Point3d.Y))),
                planar ? TNumber.Zero : Finite(Node.Number(node, nameof(Point3d.Z))));
    }

    public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options) {
        (TNumber x, TNumber y, Option<TNumber> z) = coords(value);
        writer.WriteStartObject();
        WriteNumber(nameof(Point3d.X), x);
        WriteNumber(nameof(Point3d.Y), y);
        z.Iter(number => WriteNumber(nameof(Point3d.Z), number));
        writer.WriteEndObject();

        void WriteNumber(string name, TNumber number) {
            writer.WritePropertyName(name);
            JsonSerializer.Serialize(writer, number, options);
        }
    }

    private static TNumber Finite(double number)
        => TNumber.CreateChecked(number) is var value && TNumber.IsFinite(value) ? value : throw new JsonException(number.ToString(CultureInfo.InvariantCulture));
}

file sealed class TransformJson : JsonConverter<Transform> {
    private static readonly int s_side = (int)double.Sqrt(Transform.Identity.ToDoubleArray(rowDominant: true).Length);
    private static readonly Seq<(int Row, int Column, string Name)> s_cells = toSeq(
        from row in Enumerable.Range(0, s_side)
        from column in Enumerable.Range(0, s_side)
        select (row, column, string.Create(CultureInfo.InvariantCulture, $"{nameof(Transform.M00)[0]}{row}{column}"))).Strict();

    public override Transform Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        JsonElement node = JsonElement.ParseValue(ref reader);
        return s_cells.Fold(Transform.Identity, (matrix, cell) => {
            matrix[cell.Row, cell.Column] = Node.Number(node, cell.Name);
            return matrix;
        });
    }

    public override void Write(Utf8JsonWriter writer, Transform value, JsonSerializerOptions options) {
        writer.WriteStartObject();
        s_cells.Iter(cell => writer.WriteNumber(cell.Name, value[cell.Row, cell.Column]));
        writer.WriteEndObject();
    }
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

file sealed class CommonObjectJson : JsonConverter<CommonObject> {
    public override bool CanConvert(Type typeToConvert) => typeToConvert.IsAssignableTo(typeof(CommonObject));

    public override CommonObject Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => RhinoArchive.FromJson(JsonElement.ParseValue(ref reader).GetRawText()).Bind(static archive => archive.ToObject<CommonObject>())
            .IfFail(static error => throw new JsonException(error.Message, error.ToException()));

    public override void Write(Utf8JsonWriter writer, CommonObject value, JsonSerializerOptions options)
        => writer.WriteRawValue(RhinoArchive.FromObject(value).IfFail(static error => throw new JsonException(error.Message, error.ToException())).ToJson());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ComputeJson {
    public static JsonSerializerOptions Options { get; } = new() {
        PropertyNameCaseInsensitive = true,
        RespectNullableAnnotations = true,
        RespectRequiredConstructorParameters = true,
        Converters = {
            new CoordinatesJson<Point3d, double>(static (x, y, z) => new(x, y, z), static value => (value.X, value.Y, Some(value.Z)), legacyArray: true),
            new CoordinatesJson<Point3f, float>(static (x, y, z) => new(x, y, z), static value => (value.X, value.Y, Some(value.Z))),
            new CoordinatesJson<Point2d, double>(static (x, y, _) => new(x, y), static value => (value.X, value.Y, None), planar: true),
            new CoordinatesJson<Point2f, float>(static (x, y, _) => new(x, y), static value => (value.X, value.Y, None), planar: true),
            new CoordinatesJson<Vector3d, double>(static (x, y, z) => new(x, y, z), static value => (value.X, value.Y, Some(value.Z))),
            new CoordinatesJson<Vector3f, float>(static (x, y, z) => new(x, y, z), static value => (value.X, value.Y, Some(value.Z))),
            new CoordinatesJson<Vector2d, double>(static (x, y, _) => new(x, y), static value => (value.X, value.Y, None), planar: true),
            new CoordinatesJson<Vector2f, float>(static (x, y, _) => new(x, y), static value => (value.X, value.Y, None), planar: true),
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
            new TransformJson(),
            new FieldsJson<MeshFace>(
                static (node, _) => new MeshFace(Node.Whole(node, nameof(MeshFace.A)), Node.Whole(node, nameof(MeshFace.B)), Node.Whole(node, nameof(MeshFace.C)), Node.Whole(node, nameof(MeshFace.D))),
                static value => [(nameof(value.A), value.A), (nameof(value.B), value.B), (nameof(value.C), value.C), (nameof(value.D), value.D)]),
            new RhinoArchiveJson(),
            new CommonObjectJson(),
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

file static class Node {
    public static double Finite(JsonElement field)
        => field.ValueKind is JsonValueKind.Number && field.TryGetDouble(out double value) && double.IsFinite(value) ? value : throw new JsonException(field.GetRawText());

    public static double Number(JsonElement node, string name) => node.TryGetProperty(name, out JsonElement field) ? Finite(field) : throw new JsonException(name);

    public static int Whole(JsonElement node, string name)
        => node.TryGetProperty(name, out JsonElement field) && field.ValueKind is JsonValueKind.Number && field.TryGetInt32(out int value) ? value : throw new JsonException(name);

    public static T Value<T>(JsonElement node, string name, JsonSerializerOptions options) where T : struct
        => node.TryGetProperty(name, out JsonElement field) ? field.Deserialize<T>(options) : throw new JsonException(name);
}
