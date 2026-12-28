using System.ComponentModel;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using NodaTime;
using NodaTime.Serialization.SystemTextJson;

namespace Rasm.Traversals;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("JSON of the durations, instants, dates, times and zones of NodaTime, in the text its own JSON package writes. A converter in the options for one of these comes first")]
public sealed class NodaTimeJson : IJsonTypeInfoResolver {
    private static readonly Seq<JsonConverter> s_converters = toSeq(
        new JsonSerializerOptions { RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true }.ConfigureForNodaTime(DateTimeZoneProviders.Tzdb).Converters).Strict();
    private static readonly Func<JsonSerializerOptions, JsonConverter, JsonTypeInfo> s_value = JsonMetadataServices.CreateValueInfo<object>;

    public static NodaTimeJson Instance { get; } = new();

    public JsonTypeInfo? GetTypeInfo(Type type, JsonSerializerOptions options)
        => s_converters.Find(converter => converter.CanConvert(type))
            .Filter(_ => !options.Converters.Any(own => own.CanConvert(type)))
            .Map(converter => s_value.Method.GetGenericMethodDefinition().MakeGenericMethod(type)
                .CreateDelegate<Func<JsonSerializerOptions, JsonConverter, JsonTypeInfo>>()(options, converter))
            .ValueUnsafe();
}
