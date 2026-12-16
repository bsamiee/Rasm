using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using JasperFx;
using JasperFx.Events;
using JasperFx.Events.Daemon;
using JasperFx.Events.Projections;
using JasperFx.Events.Tags;
using JasperFx.OpenTelemetry;
using Marten;
using Marten.Events.Daemon.Coordination;
using Microsoft.Extensions.Logging.Abstractions;
using NodaTime;
using Npgsql;
using Weasel.Core;

namespace Rasm.Data.Server.Postgres;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct TextTag(string Value) {
    internal const char Separator = '\u001F';

    internal Option<(string Kind, string Value)> Pair => Value.Split(Separator, 2) is [var kind, var value] ? Some((kind, value)) : None;

    internal static TextTag Of((string Kind, string Value) tag) => new($"{tag.Kind}{Separator}{tag.Value}");
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class StoreTimeProvider(IO<Instant> now) : TimeProvider {
    public override DateTimeOffset GetUtcNow() => now.Run().ToDateTimeOffset();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PostgresMarten {

    // --- [STORE]

    internal static IO<(DocumentStore Store, Option<ProjectionCoordinator> Daemon)> Open(PostgresAddress address, NpgsqlDataSource direct, IO<Instant> now)
        => from store in IO.lift(() => DocumentStore.For(options => Configure(options, address, direct, now)))
           from daemon in address.Daemon
               .Filter(static mode => mode is DaemonMode.Solo or DaemonMode.HotCold)
               .Traverse(_ => IO
                   .lift(() => new ProjectionCoordinator(store, NullLogger<ProjectionCoordinator>.Instance))
                   .Bind(static coordinator => IO.liftAsync(env => coordinator.StartAsync(env.Token).ToUnit()).Map(_ => coordinator)))
               .As()
               .IfFail(error => IO.liftVAsync(() => store.DisposeAsync().ToUnit()).Bind(_ => IO.fail<Option<ProjectionCoordinator>>(error)))
           select (store, daemon);

    internal static IO<Unit> Close(PostgresSources sources)
        => sources.Daemon
            .Traverse(static coordinator => IO.liftAsync(env => coordinator.StopAsync(env.Token).ToUnit()).Finally(IO.liftVAsync(() => coordinator.DisposeAsync().ToUnit())))
            .As()
            .Finally(IO.liftVAsync(() => sources.Events.DisposeAsync().ToUnit()))
            .Map(static _ => unit);

    internal static Seq<ISchemaObject> Objects(PostgresSources sources) => toSeq(sources.Events.Storage.AllObjects());

    private static void Configure(StoreOptions options, PostgresAddress address, NpgsqlDataSource direct, IO<Instant> now) {
        JsonSerializerOptions source = address.JsonOptions.IfNone(static () => StoreCodec.JsonOptions());
        options.Connection(direct);
        options.AutoCreateSchemaObjects = AutoCreate.None;
        options.DatabaseSchemaName = address.DatabaseSchema;
        options.UseSystemTextJsonForSerialization(
            new JsonSerializerOptions(source) { TypeInfoResolver = JsonTypeInfoResolver.Combine(source.TypeInfoResolver, new DefaultJsonTypeInfoResolver()) },
            EnumStorage.AsString);
        options.Events.StreamIdentity = address.StreamIdentity;
        options.Events.TimeProvider = new StoreTimeProvider(now);
        options.Events.AppendMode = EventAppendMode.Rich;
        options.Events.UseListenNotifyForEventAppends = address.Daemon.Exists(static mode => mode is DaemonMode.Solo or DaemonMode.HotCold);
        options.Events.AddEventTypes(address.EventTypes);
        _ = options.Events.RegisterTagType<TextTag, string>(static tag => tag.Value, "text_tag");
        _ = address.EventTagTypes.Iter(register => register(options.Events));
        _ = address.Projections.Iter(row => options.Projections.Add(row.Projection, row.Lifecycle));
        _ = address.Daemon.Iter(mode => options.Projections.AsyncMode = mode);
        options.OpenTelemetry.TrackConnections = TrackLevel.Normal;
    }

    // --- [EVENTS]

    internal static Fin<IO<IO<StreamReceipt>>> Append<TEvent>(PostgresInterpreter target, StreamKey stream, Seq<TEvent> events, Option<Precondition> when,
        Seq<(string Kind, string Value)> tags) where TEvent : class
        => (Fault.Unless(!events.IsEmpty, DataReason.Invalid, (Stream: stream, Events: typeof(TEvent))),
                Fault.Unless(!tags.Exists(static tag => tag.Kind.Contains(TextTag.Separator)), DataReason.Invalid, (Stream: stream, Tags: tags)),
                Fault.Unless(!when.Exists(static held => held is Precondition.Matching), DataReason.Unsupported, (Stream: stream, When: when)),
                Keyed(target, stream))
            .Apply(static (_, _, _, key) => key)
            .As()
            .Bind(key => target.Leased(
                PostgresRole.Pooled,
                held => Appended(held.Events, key, events, when, tags),
                action => IO.lift(() => new StreamReceipt(stream, action.Version, action.Events[^1].Sequence))));

    internal static Fin<IO<IO<Seq<RecordedEvent<TEvent>>>>> Read<TEvent>(PostgresInterpreter target, Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long fromSequence,
        Option<int> limit) where TEvent : class
        => stream.Traverse(held => Keyed(target, held)).As().Bind(key => target.Leased(PostgresRole.Read, held => tags.Head
            .Match(
                None: () => IO
                    .liftAsync(env => ((IReadOnlyEventStore)held.Events.Events).QueryEventsAsync(
                        new EventQuery {
                            StreamId = key.Map(static stated => stated.Match(Left: static id => id.ToString("D", CultureInfo.InvariantCulture), Right: static text => text)).ValueUnsafe(),
                            SequenceFloor = fromSequence + 1,
                            PageSize = limit.IfNone(int.MaxValue),
                            IncludeTags = true,
                        },
                        env.Token))
                    .Map(static page => toSeq(page.Events)),
                Some: first => IO
                    .liftAsync(env => held.Events.Events.QueryByTagsAsync(EventTagQuery.For(TextTag.Of(first)), includeTags: true, env.Token))
                    .Map(found => limit.Fold(
                        toSeq(found).Filter(recorded => recorded.Sequence > fromSequence
                            && key.ForAll(stated => stated.Match(Left: id => recorded.StreamId == id, Right: text => string.Equals(recorded.StreamKey, text, StringComparison.Ordinal)))
                            && tags.ForAll(tag => Tagged(recorded).Exists(pair => pair == tag))),
                        static (events, count) => events.Take(count))))
            .Map(static found => found.Choose(static recorded => recorded.Data is TEvent data
                ? Some(new RecordedEvent<TEvent>(StreamOf(recorded), recorded.Version, recorded.Sequence, Instant.FromDateTimeOffset(recorded.Timestamp), data, Tagged(recorded)))
                : None))));

    internal static Fin<Either<Guid, string>> Keyed(PostgresInterpreter target, StreamKey stream)
        => stream.Switch(
            target.Sources.Address.StreamIdentity,
            guid: static (identity, id) => identity is StreamIdentity.AsGuid ? Fin.Succ(Left<Guid, string>(id)) : Fault.Of(DataReason.Invalid, (Stream: id, Identity: identity)),
            @string: static (identity, text) => identity is StreamIdentity.AsString ? Fin.Succ(Right<Guid, string>(text)) : Fault.Of(DataReason.Invalid, (Stream: text, Identity: identity)));

    internal static StreamKey StreamOf(IEvent recorded) => recorded.StreamKey is { } text ? new StreamKey(text) : new StreamKey(recorded.StreamId);

    private static Seq<(string Kind, string Value)> Tagged(IEvent recorded)
        => Optional(recorded.Tags).ToSeq().Bind(static tags => toSeq(tags)).Filter(static tag => tag.TagType == typeof(TextTag)).Choose(static tag => tag.Value switch {
            TextTag text => text.Pair,
            string joined => new TextTag(joined).Pair,
            _ => None,
        });

    private static IO<StreamAction> Appended<TEvent>(IDocumentSession session, Either<Guid, string> key, Seq<TEvent> events, Option<Precondition> when,
        Seq<(string Kind, string Value)> tags) where TEvent : class
        => IO
            .lift(object[] () => [.. events.Map(data => tags.Fold(session.Events.BuildEvent(data), static (built, tag) => {
                built.AddTag(TextTag.Of(tag));
                return built;
            }))])
            .Bind(built => when.Match(
                None: () => IO.lift(() => key.Match(Left: id => session.Events.Append(id, built), Right: text => session.Events.Append(text, built))),
                Some: held => held switch {
                    Precondition.Absent => IO.lift(() => key.Match(Left: id => session.Events.StartStream(id, built), Right: text => session.Events.StartStream(text, built))),
                    Precondition.Exists => IO
                        .liftAsync(env => key.Match(Left: id => session.Events.AppendOptimistic(id, env.Token, built), Right: text => session.Events.AppendOptimistic(text, env.Token, built)).ToUnit())
                        .Bind(_ => IO.lift(() => Optional(session.PendingChanges.Streams().LastOrDefault()).ToFin(Fault.Of(DataReason.Unavailable, key)))),
                    Precondition.AtVersion { Version: var version } => IO.lift(() => key.Match(
                        Left: id => session.Events.Append(id, version + built.Length, built),
                        Right: text => session.Events.Append(text, version + built.Length, built))),
                    Precondition.Matching => IO.fail<StreamAction>(Fault.Of(DataReason.Unsupported, held)),
                }));
}

internal sealed record StreamAggregate<TState>(StreamKey Stream, Option<long> AtVersion) : PostgresLeaf<Option<TState>>(true, LeafScopes.Unscoped | LeafScopes.Read | LeafScopes.Write)
    where TState : class {
    protected override Fin<IO<IO<Option<TState>>>> Planned(PostgresInterpreter postgres)
        => PostgresMarten.Keyed(postgres, Stream).Bind(key => postgres.Leased(PostgresRole.Read, held => AtVersion
            .Match(
                None: () => IO.liftVAsync(env => key.Match(
                    Left: id => held.Events.Events.FetchLatest<TState>(id, env.Token),
                    Right: text => held.Events.Events.FetchLatest<TState>(text, env.Token))),
                Some: version => IO.liftAsync(env => key.Match(
                    Left: id => held.Events.Events.AggregateStreamAsync<TState>(id, version: version, token: env.Token),
                    Right: text => held.Events.Events.AggregateStreamAsync<TState>(text, version: version, token: env.Token))))
            .Map(static state => Optional(state))));
}

internal sealed record StreamDecide<TState, TEvent>(DecisionTarget Target, Func<Option<TState>, Fin<Seq<TEvent>>> Decide) : PostgresLeaf<StreamReceipt>(false, LeafScopes.Unscoped | LeafScopes.Write)
    where TState : class where TEvent : class {
    protected override Fin<IO<IO<StreamReceipt>>> Planned(PostgresInterpreter postgres)
        => Target switch {
            StreamKey stream => PostgresMarten.Keyed(postgres, stream).Bind(key => postgres.Leased(
                PostgresRole.Pooled,
                held => IO
                    .liftAsync(env => key.Match(
                        Left: id => held.Events.Events.FetchForWriting<TState>(id, env.Token),
                        Right: text => held.Events.Events.FetchForWriting<TState>(text, env.Token)))
                    .Bind(writing => Decided(held.Events, writing.Aggregate, writing.AppendMany, new StreamReceipt(stream, writing.CurrentVersion ?? 0, 0))),
                Receipt)),
            EventTagQuery query => postgres.Leased(
                PostgresRole.Pooled,
                held => IO
                    .liftAsync(env => held.Events.Events.FetchForWritingByTags<TState>(query, env.Token))
                    .Bind(boundary => Decided(held.Events, boundary.Aggregate, boundary.AppendMany, new StreamReceipt(new StreamKey(Guid.Empty), boundary.LastSeenSequence, 0))),
                Receipt),
        };

    private static IO<StreamReceipt> Receipt((StreamReceipt Unchanged, Option<StreamAction> Appended) decided)
        => IO.lift(() => decided.Appended
            .Map(static action => action.Events[^1])
            .Map(static last => new StreamReceipt(PostgresMarten.StreamOf(last), last.Version, last.Sequence))
            .IfNone(decided.Unchanged));

    private IO<(StreamReceipt Unchanged, Option<StreamAction> Appended)> Decided(IDocumentSession session, TState? state, Action<IEnumerable<object>> append, StreamReceipt unchanged)
        => IO.lift(() => Decide(Optional(state))).Bind(events => IO.lift(() => (unchanged, events.IsEmpty
            ? Option<StreamAction>.None
            : fun(() => append(events.Map(static object (data) => data)))().Return(() => Optional(session.PendingChanges.Streams().LastOrDefault())))));
}

internal sealed record ProjectionWait(long HighWaterSequence, NodaTime.Duration Timeout) : PostgresLeaf<Unit>(true, LeafScopes.Unscoped) {
    protected override Fin<IO<IO<Unit>>> Planned(PostgresInterpreter postgres)
        => IO
            .liftAsync(env => postgres.Sources.Events.WaitForProjectionsAsync(
                new EventStorePosition(null, null, HighWaterSequence),
                [.. postgres.Sources.Address.Projections.Filter(static row => row.Lifecycle is ProjectionLifecycle.Async).Map(static row => row.Projection.GetType())],
                Timeout.ToTimeSpan(),
                env.Token))
            .Bind(waited => waited.Reached ? IO.pure(unit) : IO.fail<Unit>(Fault.Of(DataReason.Unavailable, (HighWaterSequence, waited.Status))))
            .MapFail(PostgresInterpreter.Faulted)
            .Map(static held => IO.pure(held));
}

internal sealed record ProjectionRebuild<TProjection>() : PostgresLeaf<Unit>(true, LeafScopes.Unscoped) where TProjection : IProjectionSource<IDocumentOperations, IQuerySession> {
    protected override Fin<IO<IO<Unit>>> Planned(PostgresInterpreter postgres)
        => postgres.Sources.Daemon
            .Match(
                Some: static coordinator => IO.lift(coordinator.DaemonForMainDatabase).Bind(Rebuilt),
                None: () => use(IO.liftVAsync(() => postgres.Sources.Events.BuildProjectionDaemonAsync())).Bind(Rebuilt).Bracket())
            .MapFail(PostgresInterpreter.Faulted)
            .Map(static held => IO.pure(held));

    private static IO<Unit> Rebuilt(IProjectionDaemon daemon) => IO.liftAsync(env => daemon.RebuildProjectionAsync(typeof(TProjection), env.Token).ToUnit());
}
