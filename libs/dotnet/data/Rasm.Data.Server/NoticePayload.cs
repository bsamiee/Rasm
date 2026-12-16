using System.Text.Json;
using System.Text.Json.Serialization;
using NodaTime;
using Rasm.Data.Documents;

namespace Rasm.Data.Server;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record NoticePayload([property: JsonPropertyName("k")] string Key, [property: JsonPropertyName("o")] ChangeKind Kind) {
    internal static string Encoded(string key, ChangeKind kind) => JsonSerializer.Serialize(new NoticePayload(key, kind), NoticeJson.Default.NoticePayload);

    internal static ChangeNotice Decoded(string channel, string payload, Instant at)
        => payload is ""
            ? new ChangeNotice(channel, "", ChangeKind.Invalidated, None, at)
            : Try.lift(() => Optional(JsonSerializer.Deserialize(payload, NoticeJson.Default.NoticePayload)))
                .Run()
                .ToOption()
                .Flatten()
                .Map(held => new ChangeNotice(channel, held.Key, held.Kind, None, at))
                .IfNone(() => new ChangeNotice(channel, "", ChangeKind.Channel, payload, at));

    internal static bool Passes(ChangeNotice notice, Option<string> prefix)
        => notice.Kind is ChangeKind.Invalidated or ChangeKind.Channel || prefix.ForAll(stated => notice.Key.StartsWith(stated, StringComparison.Ordinal));
}

[JsonSourceGenerationOptions(UseStringEnumConverter = true, RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true)]
[JsonSerializable(typeof(NoticePayload))]
internal sealed partial class NoticeJson : JsonSerializerContext;
