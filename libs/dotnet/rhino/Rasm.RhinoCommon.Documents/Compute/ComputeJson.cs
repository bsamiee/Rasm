using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed class NumberJson : JsonConverter<double> {
    public override double Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) => Known(reader.GetDouble());

    public override void Write(Utf8JsonWriter writer, double value, JsonSerializerOptions options) => writer.WriteNumberValue(Known(value));

    private static double Known(double number) => RhinoMath.IsValidDouble(number) ? number : throw new JsonException(number.ToString(CultureInfo.InvariantCulture));
}

file sealed class ArchiveJson : JsonConverter<RhinoArchive> {
    public override RhinoArchive Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => RhinoArchive.FromJson(JsonElement.ParseValue(ref reader).GetRawText()).IfFail(static error => throw new JsonException(error.Message, error.ToException()));

    public override void Write(Utf8JsonWriter writer, RhinoArchive value, JsonSerializerOptions options) => writer.WriteRawValue(value.ToJson());
}

file sealed class ObjectJson(int rhinoVersion) : JsonConverter<CommonObject> {
    public override bool CanConvert(Type typeToConvert) => typeToConvert.IsAssignableTo(typeof(CommonObject));

    public override CommonObject Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => RhinoArchive.Deserialized<CommonObject>(JsonElement.ParseValue(ref reader).GetRawText()).IfFail(static error => throw new JsonException(error.Message, error.ToException()));

    public override void Write(Utf8JsonWriter writer, CommonObject value, JsonSerializerOptions options)
        => writer.WriteRawValue(RhinoArchive.Serialized(value, new SerializationOptions { RhinoVersion = rhinoVersion })
            .IfFail(static error => throw new JsonException(error.Message, error.ToException())));
}

file sealed class OptionJson<T> : JsonConverter<Option<T>> {
    public override Option<T> Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => reader.TokenType is JsonTokenType.Null ? None : Optional(JsonSerializer.Deserialize<T>(ref reader, options));

    public override void Write(Utf8JsonWriter writer, Option<T> value, JsonSerializerOptions options)
        => value.Match(Some: held => JsonSerializer.Serialize(writer, held, options), None: writer.WriteNullValue);
}

file sealed class OptionJson : JsonConverterFactory {
    public override bool CanConvert(Type typeToConvert) => typeToConvert.IsConstructedGenericType && typeToConvert.GetGenericTypeDefinition() == typeof(Option<>);

    public override JsonConverter? CreateConverter(Type typeToConvert, JsonSerializerOptions options)
        => (JsonConverter?)Activator.CreateInstance(typeof(OptionJson<>).MakeGenericType(typeToConvert.GenericTypeArguments));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ComputeJson {
    internal const int ServerVersion = 7;

    private static readonly FrozenDictionary<Type, string[]> s_stated = new Dictionary<Type, string[]> {
        [typeof(Line)] = [nameof(Line.From), nameof(Line.To)],
        [typeof(Plane)] = [nameof(Plane.Origin), nameof(Plane.XAxis), nameof(Plane.YAxis), nameof(Plane.ZAxis)],
        [typeof(Circle)] = [nameof(Circle.Plane), nameof(Circle.Radius)],
        [typeof(Arc)] = [nameof(Arc.Plane), nameof(Arc.Radius), nameof(Arc.AngleDomain)],
    }.ToFrozenDictionary();

    private static readonly ConcurrentDictionary<int, JsonSerializerOptions> s_options = new();

    private static JsonSerializerOptions Options(int rhinoVersion)
        => s_options.GetOrAdd(rhinoVersion, static version => new JsonSerializerOptions {
            DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
            PropertyNameCaseInsensitive = true,
            RespectNullableAnnotations = true,
            RespectRequiredConstructorParameters = true,
            TypeInfoResolver = new DefaultJsonTypeInfoResolver { Modifiers = { KeepSettable } },
            Converters = { new NumberJson(), new ArchiveJson(), new ObjectJson(version), new OptionJson() },
        });

    private static void KeepSettable(JsonTypeInfo info) {
        (Seq<JsonPropertyInfo> settable, Seq<JsonPropertyInfo> derived) = info.Type.IsValueType && string.Equals(info.Type.Namespace, typeof(Point3d).Namespace, StringComparison.Ordinal)
            ? toSeq(info.Properties).Strict().Partition(part => part.Set is not null
                && (!s_stated.TryGetValue(info.Type, out string[]? stated) || stated.Contains(part.Name, StringComparer.Ordinal)))
            : default;
        _ = settable.Iter(static part => part.IsRequired = true);
        _ = (settable.IsEmpty ? [] : derived).Iter(part => info.Properties.Remove(part));
    }

    // --- [WRITING]

    internal static Fin<byte[]> Written(object value, int rhinoVersion)
        => Try.lift(() => JsonSerializer.SerializeToUtf8Bytes(value, Options(rhinoVersion))).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, value.GetType(), inner: error));

    internal static int Release(object? value)
        => value switch {
            RhinoArchive { Version: var version } => version < 50 ? version : version / 10,
            IEnumerable<RhinoArchive> archives => archives.Max(static archive => (int?)Release(archive)) ?? 0,
            object?[] many => many.Max(static item => (int?)Release(item)) ?? 0,
            _ => 0,
        };

    // --- [READING]

    internal static Fin<JsonElement> Parsed(ReadOnlyMemory<byte> json)
        => Try.lift(() => JsonElement.Parse(json.Span)).Run().MapFail(static error => Fault.Of(RhinoReason.Unreadable, typeof(JsonElement), inner: error));

    internal static Fin<T> Read<T>(JsonElement answer) where T : notnull
        => typeof(T).IsValueType && typeof(T).IsAssignableTo(typeof(ITuple))
            ? Conversions.Required(typeof(T).GetConstructor(typeof(T).GenericTypeArguments), subject: typeof(T)).Bind(tuple => Read<T>(tuple, answer))
            : Decoded(() => answer.Deserialize<T>(Options(ServerVersion)));

    internal static Fin<T> Read<T>(ConstructorInfo made, JsonElement answer) where T : notnull
        => Decoded(() => (T)made.Invoke([.. answer.EnumerateArray().Zip(made.GetParameters(), static (part, parameter) => part.Deserialize(parameter.ParameterType, Options(ServerVersion)))]));

    private static Fin<T> Decoded<T>(Func<T?> read) where T : notnull
        => Try.lift(read).Run()
            .MapFail(static error => Fault.Of(RhinoReason.Unreadable, typeof(T), inner: error))
            .Bind(static value => Optional(value).ToFin(Fault.Of(RhinoReason.Missing, typeof(T))));
}
