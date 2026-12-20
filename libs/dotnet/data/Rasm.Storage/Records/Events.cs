using System.Globalization;
using NodaTime;
using Rasm.Storage.Serialization;
using Rasm.Traversals;

namespace Rasm.Storage.Records;

// --- [MODELS] --------------------------------------------------------------------------

[AdHocUnion<Guid, string>(SkipCSharpUnion = true, DefaultStringComparison = StringComparison.Ordinal)]
[ValidationError<Fault<StorageReason>>]
[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.SystemTextJson)]
[TypeShape(Marshaler = typeof(KeyMarshaler<StreamKey, string, Fault<StorageReason>>))]
public sealed partial class StreamKey {
    private const char StringEscape = '\u001F';

    public bool IsValid
        => Switch(
            guid: static id => id != Guid.Empty,
            @string: static text => !string.IsNullOrWhiteSpace(text));

    public Fin<StreamKey> Validated()
        => Fault.Unless(IsValid, StorageReason.Invalid, (Type: typeof(StreamKey), Value: this)).Map(_ => this);

    public static Fin<StreamKey> Parse(string value)
        => value switch {
            [StringEscape, .. var unescaped] => Events.Stream(unescaped),
            _ when Guid.TryParse(value, CultureInfo.InvariantCulture, out Guid id) => Events.Stream(id),
            _ => Events.Stream(value),
        };

    public static Fault<StorageReason>? Validate(string? value, IFormatProvider? provider, out StreamKey? item) {
        (Fault<StorageReason>? rejection, item) = Fault.Validate(value, Parse, StorageReason.Invalid);
        return rejection;
    }

    public string ToValue()
        => Switch(
            guid: static id => id.ToString("D", CultureInfo.InvariantCulture),
            @string: static text => text.Length > 0 && (text[0] == StringEscape || Guid.TryParse(text, CultureInfo.InvariantCulture, out _))
                ? $"{StringEscape}{text}"
                : text);
}

public sealed record RecordedEvent<T>(StreamKey Stream, long Version, long Sequence, Instant At, T Data, Seq<(string Kind, string Value)> Tags) where T : class;

public sealed record StreamReceipt(StreamKey Stream, long Version, long LastSequence);

public sealed record EventPage<T>(Seq<RecordedEvent<T>> Events, long NextSequence, bool HasMore) where T : class;

public sealed record EventHistoryOutcome<TState>(TState State, long LastSequence, long EventsRead, bool EndOfHistory);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Events {
    public static Fin<StreamKey> Stream(Guid id)
        => Fault.Unless(id != Guid.Empty, StorageReason.Invalid, (Type: typeof(StreamKey), Value: id)).Map(_ => new StreamKey(id));

    public static Fin<StreamKey> Stream(string name)
        => Fault.Unless(!string.IsNullOrWhiteSpace(name), StorageReason.Invalid, (Type: typeof(StreamKey), Value: name)).Map(_ => new StreamKey(name));

    public static Operation<StreamReceipt> Append<T>(StreamKey stream, Seq<T> events, Option<Precondition> when = default, Seq<(string Kind, string Value)> tags = default)
        where T : class
        => (
                Fault.Unless(stream.IsValid && !events.IsEmpty, StorageReason.Invalid, (Stream: stream, Events: typeof(T), events.Count)),
                Precondition.Appending(when),
                Fault.Unless(
                    !when.Exists(rule => rule is Precondition.AtVersion { Version: var version } && version > long.MaxValue - events.Count),
                    StorageReason.Invalid,
                    (Stream: stream, When: when, events.Count)),
                ValidTags(tags))
            .Apply(static (_, _, _, distinct) => distinct)
            .As()
            .Writing(Replay.Atomic, (target, distinct) => target.AppendEvents(stream, events, when, distinct));

    public static Operation<Seq<RecordedEvent<T>>> Read<T>(Option<StreamKey> stream = default, Seq<(string Kind, string Value)> tags = default, long fromSequence = 0,
        Option<int> limit = default) where T : class
        => (ValidRead(stream, tags, fromSequence), Fault.Unless(limit.ForAll(static count => count >= 1), StorageReason.Invalid, (Stream: stream, Limit: limit)))
            .Apply(static (distinct, _) => distinct)
            .As()
            .Reading((target, distinct) => target.ReadEvents<T>(stream, distinct, fromSequence, limit));

    public static Operation<EventPage<T>> ReadPage<T>(int pageSize, Option<StreamKey> stream = default, Seq<(string Kind, string Value)> tags = default,
        long afterSequence = 0) where T : class
        => Page<T>(pageSize, stream, afterSequence, ValidPage(pageSize, stream, tags, afterSequence));

    public static IO<EventHistoryOutcome<TState>> ConsumeHistory<T, TState>(
        Store store,
        TState initial,
        Func<TState, RecordedEvent<T>, IO<TState>> fold,
        int pageSize,
        Option<StreamKey> stream = default,
        Seq<(string Kind, string Value)> tags = default,
        long afterSequence = 0,
        Option<int> maxPages = default,
        Option<long> maxEvents = default) where T : class
        => IO.lift((
                ValidPage(pageSize, stream, tags, afterSequence),
                Fault.Unless(maxPages.ForAll(static count => count >= 1) && maxEvents.ForAll(static count => count >= 1), StorageReason.Invalid, (maxPages, maxEvents)))
            .Apply(static (distinct, _) => distinct)
            .As()).Bind(distinct => +Monad.recur<IO, (EventHistoryOutcome<TState> Outcome, int Pages), EventHistoryOutcome<TState>>(
                (new EventHistoryOutcome<TState>(initial, afterSequence, 0L, EndOfHistory: false), 0),
                state =>
                    from page in store.Run(Page<T>((int)long.Min(pageSize, maxEvents.IfNone(long.MaxValue) - state.Outcome.EventsRead), stream, state.Outcome.LastSequence, distinct))
                    from next in page.Events.FoldM(state.Outcome.State, fold)
                    let outcome = new EventHistoryOutcome<TState>(next, page.NextSequence, state.Outcome.EventsRead + page.Events.Count, EndOfHistory: !page.HasMore)
                    let pages = state.Pages + 1
                    select outcome.EndOfHistory || maxPages.Exists(cap => pages >= cap) || maxEvents.Exists(cap => outcome.EventsRead >= cap)
                        ? Next.Done<(EventHistoryOutcome<TState> Outcome, int Pages), EventHistoryOutcome<TState>>(outcome)
                        : Next.Loop<(EventHistoryOutcome<TState> Outcome, int Pages), EventHistoryOutcome<TState>>((outcome, pages))));

    private static Operation<EventPage<T>> Page<T>(int size, Option<StreamKey> stream, long sequence, Fin<Seq<(string Kind, string Value)>> tags) where T : class
        => tags.Reading((target, distinct) => target.ReadEvents<T>(stream, distinct, sequence, Some(size + 1)))
            .MapFin(rows => {
                Seq<RecordedEvent<T>> slice = rows.Take(size).Strict();
                return Fault.Unless(
                    rows.Zip(rows.Tail).ForAll(static pair => pair.First.Sequence < pair.Second.Sequence)
                        && rows.Head.ForAll(first => first.Sequence > sequence),
                    StorageReason.Corrupt,
                    (Row: typeof(T), AfterSequence: sequence, rows.Count))
                    .Map(_ => new EventPage<T>(slice, slice.Last.Map(static item => item.Sequence).IfNone(sequence), rows.Count > size));
            });

    private static Fin<Seq<(string Kind, string Value)>> ValidPage(int size, Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long sequence)
        => (ValidRead(stream, tags, sequence), Fault.Unless(size is >= 1 and < int.MaxValue, StorageReason.Invalid, (Stream: stream, PageSize: size)))
            .Apply(static (distinct, _) => distinct)
            .As();

    private static Fin<Seq<(string Kind, string Value)>> ValidRead(Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long sequence)
        => (Fault.Unless(stream.ForAll(static key => key.IsValid) && sequence >= 0, StorageReason.Invalid, (Stream: stream, FromSequence: sequence)), ValidTags(tags))
            .Apply(static (_, distinct) => distinct)
            .As();

    private static Fin<Seq<(string Kind, string Value)>> ValidTags(Seq<(string Kind, string Value)> tags)
        => Fault
            .Unless(
                tags.ForAll(static tag => !string.IsNullOrWhiteSpace(tag.Kind) && !tag.Kind.Contains('\u001F', StringComparison.Ordinal)),
                StorageReason.Invalid,
                tags)
            .Map(_ => tags.Distinct().Strict());
}
