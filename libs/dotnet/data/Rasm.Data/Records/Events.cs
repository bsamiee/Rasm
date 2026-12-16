using System.Globalization;
using NodaTime;

namespace Rasm.Data.Records;

// --- [MODELS] --------------------------------------------------------------------------

[AdHocUnion<Guid, string>(SkipCSharpUnion = true, DefaultStringComparison = StringComparison.Ordinal)]
[ValidationError<Fault<DataReason>>]
[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.SystemTextJson)]
[TypeShape(Marshaler = typeof(KeyMarshaler<StreamKey, string, Fault<DataReason>>))]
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

public sealed record RecordedEvent<T>(StreamKey Stream, long Version, long Sequence, Instant At, T Data, Seq<(string Kind, string Value)> Tags) where T : class;

public sealed record StreamReceipt(StreamKey Stream, long Version, long LastSequence);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Events {
    public static Operation<StreamReceipt> Append<T>(StreamKey stream, Seq<T> events, Option<Precondition> when = default, Seq<(string Kind, string Value)> tags = default)
        where T : class
        => Fault
            .Unless(!events.IsEmpty, DataReason.Invalid, (Stream: stream, Events: typeof(T)))
            .Map(_ => tags.Distinct().Strict())
            .Writing(Replay.Atomic, (target, distinct) => target.AppendEvents(stream, events, when, distinct));

    public static Operation<Seq<RecordedEvent<T>>> Read<T>(Option<StreamKey> stream = default, Seq<(string Kind, string Value)> tags = default, long fromSequence = 0,
        Option<int> limit = default) where T : class
        => Fault
            .Unless(fromSequence >= 0 && limit.ForAll(static count => count >= 1), DataReason.Invalid, (Stream: stream, FromSequence: fromSequence, Limit: limit))
            .Map(_ => tags.Distinct().Strict())
            .Reading((target, distinct) => target.ReadEvents<T>(stream, distinct, fromSequence, limit));
}
