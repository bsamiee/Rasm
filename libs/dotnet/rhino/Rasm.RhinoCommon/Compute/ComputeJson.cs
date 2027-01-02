using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using Rasm.Traversals;
using Rhino;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

[JsonSourceGenerationOptions(RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true)]
[JsonSerializable(typeof(GrasshopperItem))]
[JsonSerializable(typeof(TreeWire))]
internal sealed partial class GrasshopperJson : JsonSerializerContext;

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

file sealed class ObjectJson(int rhinoVersion, Action<CommonObject>? acquired = null) : JsonConverter<CommonObject> {
    public override bool CanConvert(Type typeToConvert) => typeToConvert.IsAssignableTo(typeof(CommonObject));

    public override CommonObject Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
        CommonObject value = RhinoArchive.Deserialized<CommonObject>(JsonElement.ParseValue(ref reader).GetRawText()).IfFail(static error => throw new JsonException(error.Message, error.ToException()));
        acquired?.Invoke(value);
        return value;
    }

    public override void Write(Utf8JsonWriter writer, CommonObject value, JsonSerializerOptions options)
        => writer.WriteRawValue(RhinoArchive.Serialized(value, new SerializationOptions { RhinoVersion = rhinoVersion })
            .IfFail(static error => throw new JsonException(error.Message, error.ToException())));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ComputeJson {
    internal static int ServerVersion { get; } = typeof(SerializationOptions).Assembly.GetName().Version?.Major ?? SolveWire.DefaultVersion;

    private static readonly FrozenDictionary<Type, string[]> s_stated = new Dictionary<Type, string[]> {
        [typeof(Line)] = [nameof(Line.From), nameof(Line.To)],
        [typeof(Plane)] = [nameof(Plane.Origin), nameof(Plane.XAxis), nameof(Plane.YAxis), nameof(Plane.ZAxis)],
        [typeof(Circle)] = [nameof(Circle.Plane), nameof(Circle.Radius)],
        [typeof(Arc)] = [nameof(Arc.Plane), nameof(Arc.Radius), nameof(Arc.AngleDomain)],
    }.ToFrozenDictionary();

    private static readonly ConcurrentDictionary<int, Lazy<JsonSerializerOptions>> s_options = new();

    private static JsonSerializerOptions Options(int rhinoVersion)
        => s_options.GetOrAdd(rhinoVersion, static version => new Lazy<JsonSerializerOptions>(() => new JsonSerializerOptions {
            DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
            PropertyNameCaseInsensitive = true,
            RespectNullableAnnotations = true,
            RespectRequiredConstructorParameters = true,
            TypeInfoResolver = JsonTypeInfoResolver.Combine(GrasshopperJson.Default, LanguageExtJson.Instance, new DefaultJsonTypeInfoResolver { Modifiers = { KeepSettable } }),
            Converters = { new NumberJson(), new ArchiveJson(), new ObjectJson(version) },
        })).Value;

    private static void KeepSettable(JsonTypeInfo info) {
        string[]? stated = s_stated.GetValueOrDefault(info.Type);
        (Seq<JsonPropertyInfo> settable, Seq<JsonPropertyInfo> derived) = info.Type.IsValueType && string.Equals(info.Type.Namespace, typeof(Point3d).Namespace, StringComparison.Ordinal)
            ? toSeq(info.Properties).Strict().Partition(part => part.Set is not null && stated?.Contains(part.Name, StringComparer.Ordinal) is not false)
            : default;
        _ = settable.Iter(static part => part.IsRequired = true);
        _ = (settable.IsEmpty ? [] : derived).Iter(part => info.Properties.Remove(part));
    }

    // --- [WRITING]

    internal static Fin<byte[]> Written(object value, int rhinoVersion)
        => Try.lift(() => JsonSerializer.SerializeToUtf8Bytes(value, Options(rhinoVersion))).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, value.GetType(), inner: error));

    internal static int Release(IEnumerable<object?> values, int rhinoVersion)
        => values.Aggregate(0, (release, value) => int.Max(release, value switch {
            RhinoArchive { Version: var version } => version < 50 ? version : version / 10,
            CommonObject => rhinoVersion,
            object?[] nested => Release(nested, rhinoVersion),
            IEnumerable<RhinoArchive> archives => Release(archives, rhinoVersion),
            _ => 0,
        }));

    // --- [READING]

    internal static Option<NodaTime.Duration> Elapsed(double milliseconds)
        => milliseconds is >= 0d and < double.PositiveInfinity ? Try.lift(() => NodaTime.Duration.FromMilliseconds(milliseconds)).Run().ToOption() : None;

    internal static Fin<T> Read<T>(GrasshopperItem item) where T : notnull => Decoded(() => JsonElement.Parse(item.Data)).Bind(static json => Read<T>(json));

    internal static Fin<T> Read<T>(JsonElement answer) where T : notnull
        => typeof(T).IsValueType && typeof(T).IsAssignableTo(typeof(ITuple))
            ? Conversions.Required(typeof(T).GetConstructor(typeof(T).GenericTypeArguments), subject: typeof(T)).Bind(tuple => Read<T>(tuple, answer))
            : Decoded(() => answer.Deserialize<T>(Options(ServerVersion)));

    internal static Fin<JsonElement.ArrayEnumerator> Slots(JsonElement answer, int expected, object subject)
        => answer.ValueKind switch {
            JsonValueKind.Array when answer.GetArrayLength() is var actual && actual != expected => Fault.Of(RhinoReason.Mismatched, (subject, expected, actual)),
            JsonValueKind.Array => answer.EnumerateArray(),
            var kind => Fault.Of(RhinoReason.Mismatched, (subject, expected, kind)),
        };

    internal static Fin<T> Read<T>(ConstructorInfo made, JsonElement answer) where T : notnull {
        ParameterInfo[] parameters = made.GetParameters();
        return Slots(answer, parameters.Length, made).Bind(slots => {
            Stack<CommonObject> owned = new();
            JsonSerializerOptions options = new(Options(ServerVersion));
            options.Converters.Insert(0, new ObjectJson(ServerVersion, owned.Push));
            return Decoded(() => (T)made.Invoke([.. slots.Zip(parameters, (part, parameter) => part.Deserialize(parameter.ParameterType, options))]))
                .MapFail(error => Try.lift(() => Calls.Disposed(toSeq(owned))).Run().Match(Succ: _ => error, Fail: failure => error + failure));
        });
    }

    internal static Fin<T> Decoded<T>(Func<T?> read) where T : notnull
        => Try.lift(read).Run()
            .MapFail(static error => Fault.Of(RhinoReason.Unreadable, typeof(T), inner: error))
            .Bind(static value => value is { } held ? Fin.Succ(held) : Fault.Of(RhinoReason.Missing, typeof(T)));
}
