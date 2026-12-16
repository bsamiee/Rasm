using System.Globalization;
using MessagePack;
using NodaTime;

namespace Rasm.Data.Records;

// --- [MODELS] --------------------------------------------------------------------------

[AdHocUnion<Guid, string>(SkipCSharpUnion = true, DefaultStringComparison = StringComparison.Ordinal)]
[ValidationError<Fault<DataReason>>]
[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.SystemTextJson)]
public sealed partial class StreamKey {
    public static Fault<DataReason>? Validate(string? value, IFormatProvider? provider, out StreamKey? item) {
        (Fault<DataReason>? rejection, item) = Fault.Validate(
            value,
            static Fin<StreamKey> (text) => (string.IsNullOrWhiteSpace(text), Guid.TryParse(text, CultureInfo.InvariantCulture, out Guid id)) switch {
                (true, _) => Fault.Of(DataReason.Invalid, (Type: typeof(StreamKey), Value: text)),
                (false, true) => new StreamKey(id),
                (false, false) => new StreamKey(text),
            },
            DataReason.Invalid);
        return rejection;
    }

    public string ToValue() => Switch(guid: static id => id.ToString("D", CultureInfo.InvariantCulture), @string: static text => text);
}

[MessagePackObject(true)]
public sealed record RecordedEvent<T>(StreamKey Stream, long Version, long Sequence, Instant At, T Data, Seq<(string Kind, string Value)> Tags) where T : class;

[MessagePackObject(true)]
public sealed record StreamReceipt(StreamKey Stream, long Version, long LastSequence);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Events {
    public static Op<StreamReceipt> Append<T>(StreamKey stream, Seq<T> events, Option<Precondition> when = default, Seq<(string Kind, string Value)> tags = default)
        where T : class => new Planned<StreamReceipt>(Idempotent: false, (target, _) => target.AppendEvents(stream, events, when, tags));

    public static Op<Seq<RecordedEvent<T>>> Read<T>(Option<StreamKey> stream = default, Seq<(string Kind, string Value)> tags = default, long fromSequence = 0,
        Option<int> limit = default) where T : class
        => new Planned<Seq<RecordedEvent<T>>>(Idempotent: true, (target, _) => target.ReadEvents<T>(stream, tags, fromSequence, limit));
}
