using System.Text.Json;
using System.Text.Json.Serialization;
using NodaTime;
using Rasm.Storage.Watching;

namespace Rasm.Databases;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record NoticePayload([property: JsonPropertyName("k")] string Value, [property: JsonPropertyName("o")] ChangeKind Kind) {
    internal static string Encoded(string value, ChangeKind kind) => JsonSerializer.Serialize(new NoticePayload(value, kind), NoticeJson.Default.NoticePayload);

    internal static ChangeNotice Decoded(string channel, Option<string> payload, Instant at)
        => payload.Filter(static value => value.Length > 0).Match(
            Some: value => Try.lift(() => JsonSerializer.Deserialize(value, NoticeJson.Default.NoticePayload))
                .Run()
                .ToOption()
                .Bind(Optional)
                .Filter(static held => Enum.IsDefined(held.Kind))
                .Map(held => held.Kind switch {
                    ChangeKind.Channel => new ChangeNotice(channel, "", held.Kind, held.Value, at),
                    ChangeKind.Upserted or ChangeKind.Deleted or ChangeKind.Invalidated or ChangeKind.Renamed => new ChangeNotice(channel, held.Value, held.Kind, None, at),
                })
                .IfNone(() => new ChangeNotice(channel, "", ChangeKind.Channel, value, at)),
            None: () => new ChangeNotice(channel, "", ChangeKind.Invalidated, None, at));
}

[JsonSourceGenerationOptions(UseStringEnumConverter = true, RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true)]
[JsonSerializable(typeof(NoticePayload))]
internal sealed partial class NoticeJson : JsonSerializerContext;
