using System.Globalization;
using NodaTime;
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
        => Validate(value, CultureInfo.InvariantCulture, out StreamKey? item) is { } fault
            ? fault
            : item is { } held
                ? held
                : Fault.Of(StorageReason.Invalid, (Type: typeof(StreamKey), Value: value));

    public static Fault<StorageReason>? Validate(string? value, IFormatProvider? provider, out StreamKey? item) {
        (Fault<StorageReason>? rejection, item) = Fault.Validate(
            value,
            static Fin<StreamKey> (text) => text switch {
                _ when string.IsNullOrWhiteSpace(text) => Fault.Of(StorageReason.Invalid, (Type: typeof(StreamKey), Value: text)),
                [StringEscape, .. var unescaped] => string.IsNullOrWhiteSpace(unescaped)
                    ? Fault.Of(StorageReason.Invalid, (Type: typeof(StreamKey), Value: text))
                    : new StreamKey(unescaped),
                _ when Guid.TryParse(text, CultureInfo.InvariantCulture, out Guid id) => id == Guid.Empty
                    ? Fault.Of(StorageReason.Invalid, (Type: typeof(StreamKey), Value: text))
                    : new StreamKey(id),
                _ => new StreamKey(text),
            },
            StorageReason.Invalid);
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
                Precondition.Validate(when, PreconditionSubset.EventAppend),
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
        => (
                Fault.Unless(
                    stream.ForAll(static key => key.IsValid) && fromSequence >= 0 && limit.ForAll(static count => count >= 1),
                    StorageReason.Invalid,
                    (Stream: stream, FromSequence: fromSequence, Limit: limit)),
                ValidTags(tags))
            .Apply(static (_, distinct) => distinct)
            .As()
            .Reading((target, distinct) => target.ReadEvents<T>(stream, distinct, fromSequence, limit));

    public static Operation<EventPage<T>> ReadPage<T>(int pageSize, Option<StreamKey> stream = default, Seq<(string Kind, string Value)> tags = default,
        long afterSequence = 0) where T : class
        => (
                Fault.Unless(
                    stream.ForAll(static key => key.IsValid) && pageSize >= 1 && pageSize < int.MaxValue && afterSequence >= 0,
                    StorageReason.Invalid,
                    (Stream: stream, PageSize: pageSize, AfterSequence: afterSequence)),
                ValidTags(tags))
            .Apply(static (_, distinct) => distinct)
            .As()
            .Reading((target, distinct) => target.ReadEvents<T>(stream, distinct, afterSequence, Some(pageSize + 1))
                .Then(rows => IO.lift(Paged(rows, pageSize, afterSequence))));

    public static IO<EventHistoryOutcome<TState>> ConsumeHistory<T, TState>(
        Store store,
        TState initial,
        Func<TState, RecordedEvent<T>, IO<TState>> fold,
        int pageSize,
        Option<StreamKey> stream = default,
        Seq<(string Kind, string Value)> tags = default,
        long afterSequence = 0,
        Option<int> maxPages = default,
        Option<long> maxEvents = default) where T : class {
        Fin<Seq<(string Kind, string Value)>> valid = (
                Fault.Unless(
                    stream.ForAll(static key => key.IsValid)
                        && pageSize >= 1
                        && pageSize < int.MaxValue
                        && afterSequence >= 0
                        && maxPages.ForAll(static limit => limit >= 1)
                        && maxEvents.ForAll(static limit => limit >= 1),
                    StorageReason.Invalid,
                    (Stream: stream, PageSize: pageSize, AfterSequence: afterSequence, MaxPages: maxPages, MaxEvents: maxEvents)),
                ValidTags(tags))
            .Apply(static (_, distinct) => distinct)
            .As();

        return IO.lift(valid).Bind(distinct => Monad.recur<IO, (TState State, long Cursor, int Pages, long Read), EventHistoryOutcome<TState>>(
            (initial, afterSequence, 0, 0L),
            state => {
                int take = maxEvents.Match(
                    Some: cap => (int)long.Min(pageSize, cap - state.Read),
                    None: () => pageSize);
                return take <= 0 || maxPages.Exists(cap => state.Pages >= cap)
                    ? IO.pure(Next.Done<(TState State, long Cursor, int Pages, long Read), EventHistoryOutcome<TState>>(
                        new EventHistoryOutcome<TState>(state.State, state.Cursor, state.Read, EndOfHistory: false)))
                    : from page in store.Run(ReadPage<T>(take, stream, distinct, state.Cursor))
                      from nextState in page.Events.FoldM(state.State, fold)
                      let nextRead = state.Read + page.Events.Count
                      let nextPages = state.Pages + 1
                      let reachedBound = maxPages.Exists(cap => nextPages >= cap) || maxEvents.Exists(cap => nextRead >= cap)
                      select !page.HasMore || page.Events.IsEmpty
                          ? Next.Done<(TState State, long Cursor, int Pages, long Read), EventHistoryOutcome<TState>>(
                              new EventHistoryOutcome<TState>(nextState, page.NextSequence, nextRead, EndOfHistory: true))
                          : reachedBound
                              ? Next.Done<(TState State, long Cursor, int Pages, long Read), EventHistoryOutcome<TState>>(
                                  new EventHistoryOutcome<TState>(nextState, page.NextSequence, nextRead, EndOfHistory: false))
                              : Next.Loop<(TState State, long Cursor, int Pages, long Read), EventHistoryOutcome<TState>>(
                                  (nextState, page.NextSequence, nextPages, nextRead));
            }).As());
    }

    private static Fin<EventPage<T>> Paged<T>(Seq<RecordedEvent<T>> rows, int pageSize, long afterSequence) where T : class {
        bool ordered = rows.Fold(
            (Valid: true, Previous: afterSequence),
            static (state, item) => (state.Valid && item.Sequence > state.Previous, item.Sequence)).Valid;
        if (!ordered)
            return Fault.Of(StorageReason.Corrupt, (Row: typeof(T), AfterSequence: afterSequence, rows.Count));

        bool hasMore = rows.Count > pageSize;
        Seq<RecordedEvent<T>> slice = hasMore ? rows.Take(pageSize).Strict() : rows;
        long nextSequence = slice.Last.Map(static item => item.Sequence).IfNone(afterSequence);
        return new EventPage<T>(slice, nextSequence, hasMore);
    }

    private static Fin<Seq<(string Kind, string Value)>> ValidTags(Seq<(string Kind, string Value)> tags)
        => Fault
            .Unless(
                tags.ForAll(static tag => !string.IsNullOrWhiteSpace(tag.Kind) && !tag.Kind.Contains('\u001F', StringComparison.Ordinal)),
                StorageReason.Invalid,
                tags)
            .Map(_ => tags.Distinct().Strict());
}
