using System.Collections.Generic;
using System.Text.Json;
using NodaTime;
using Npgsql;
using Npgsql.Replication;
using Npgsql.Replication.PgOutput;
using Npgsql.Replication.PgOutput.Messages;
using Rasm.Storage.Watching;
using Rasm.Traversals;

namespace Rasm.Databases.Postgres;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct ReplicationIdentity(string SystemId, uint Timeline, string Slot);

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PostgresListener : IAsyncDisposable {
    private readonly NpgsqlDataSource _direct;
    private readonly string _channel;
    private readonly IO<Instant> _now;
    private readonly Lock _lifecycle = new();
    private readonly CancellationTokenSource _stop = new();
    private readonly TaskCompletionSource _ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly Action<Fin<Option<string>>> _raise = static _ => { };
    private readonly Event<Fin<Option<string>>> _notices;
    private Task? _loop;
    private Task? _stopping;

    internal PostgresListener(NpgsqlDataSource direct, string channel, IO<Instant> now) {
        (_direct, _channel, _now) = (direct, channel, now);
        _notices = new Event<Fin<Option<string>>>(ref _raise);
    }

    public ValueTask DisposeAsync() {
        lock (_lifecycle)
            return new(_stopping ??= StopAsync());
    }

    internal static Schedule Reconnecting { get; } = Schedule.exponential(TimeSpan.FromMilliseconds(100)) | Schedule.maxDelay(TimeSpan.FromSeconds(30));

    internal IO<Source<ChangeNotice>> Listen(string channel)
        => from notices in _notices.Subscribe()
           from started in IO.lift(Start)
           from ready in IO.liftAsync(env => _ready.Task.WaitAsync(env.Token).ToUnit())
           select new Source<ChangeNotice>(
                   from notice in (Source.pure<Fin<Option<string>>>(Option<string>.None) + notices).runSource
                   from payload in IO.lift(notice)
                   from at in _now
                   select Read(payload, at))
               .Filter(notice => notice.Channel.Length is 0 || string.Equals(notice.Channel, channel, StringComparison.Ordinal))
               .Map(notice => notice with { Channel = channel });

    internal static ChangeNotice Read(Option<string> payload, Instant at)
        => payload.Bind(value => value.Split('\n', 2) is [var scope, var body]
                ? Try.lift(() => Optional(JsonSerializer.Deserialize<string>(scope))).Run().ToOption().Flatten()
                    .Map(channel => NoticePayload.Decoded(channel, Some(body), at))
                : None)
            .IfNone(() => NoticePayload.Decoded("", None, at));

    private Fin<Unit> Start() {
        lock (_lifecycle) {
            if (_stopping is not null)
                return Errors.Closed;

            _loop ??= Task.Run(RunLoopAsync, CancellationToken.None);
            return unit;
        }
    }

    private async Task RunLoopAsync() {
        IO<Unit> session = PostgresSources.Opened(_direct).Using(connection =>
                from direct in PostgresSources.VerifyDirect(connection)
                from heard in IO.lift(() => connection.Notification += (_, notice) => _raise(Some(notice.Payload)))
                from listened in IO.lift(() => new NpgsqlCommand($"LISTEN {PostgresSources.Quote(_channel)}", connection))
                    .Using(static command => IO.liftAsync(env => command.ExecuteNonQueryAsync(env.Token)))
                from first in IO.lift(_ready.TrySetResult)
                from missed in unless(first, IO.lift(() => _raise(Option<string>.None))).As()
                from waited in IO.liftAsync(env => connection.WaitAsync(env.Token).ToUnit()).Repeat(Schedule.Forever)
                select unit)
            .RetryWhile(Reconnecting, static error => error.Is(Errors.TimedOut) || error.Exception.Exists(static thrown => thrown is NpgsqlException { IsTransient: true }))
            .IfFail(error => _stop.IsCancellationRequested && StorageReason.IsCancelled(error)
                ? IO.lift(() => ignore(_ready.TrySetCanceled(_stop.Token)))
                : IO.lift(() => {
                    _ = _ready.TrySetException(error.ToException());
                    _raise(error);
                }));
        using EnvIO scope = EnvIO.New(token: _stop.Token);
        _ = await session.RunSafeAsync(scope).ConfigureAwait(false);
    }

    private async Task StopAsync() {
        await _stop.CancelAsync().ConfigureAwait(false);
        _ = _ready.TrySetCanceled(_stop.Token);
        Task? loop;
        lock (_lifecycle)
            loop = _loop;
        if (loop is not null)
            await loop.ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
        _notices.Dispose();
        _stop.Dispose();
    }
}

internal sealed class PostgresFeed(LogicalReplicationConnection connection, string channel, string slot, ReplicationIdentity identity, CancellationToken token)
    : IAsyncDisposable {
    private readonly LogicalReplicationConnection _connection = connection;
    private readonly IAsyncEnumerator<PgOutputReplicationMessage> _messages = connection
        .StartReplication(new PgOutputReplicationSlot(slot), new PgOutputReplicationOptions(channel, PgOutputProtocolVersion.V4, messages: true), token)
        .GetAsyncEnumerator(token);
    private readonly Atom<Instant> _committed = Atom(Instant.MinValue);
    private int _pendingAck;

    internal ReplicationIdentity Identity { get; } = identity;

    internal static Source<ChangeNotice> Followed(Func<Option<ReplicationIdentity>, IO<PostgresFeed>> connect, Seq<string> channels, Func<Error, Error> faulted)
        => new(SourceT
            .liftIO<IO, (Ref<Option<PostgresFeed>> Open, Ref<Option<ReplicationIdentity>> Established)>(
                use(static () => (Open: Ref(Option<PostgresFeed>.None), Established: Ref(Option<ReplicationIdentity>.None)), static state => Closed(state.Open)))
            .Bind(state => SourceT.foreverM(Next(state.Open, state.Established, connect).MapFail(faulted)
                    .Map(found => found.ToSeq().Bind(notice => channels
                        .Filter(held => notice.Channel.Length is 0 || string.Equals(held, notice.Channel, StringComparison.Ordinal))
                        .Map(held => notice with { Channel = held }))))
                .Filter(static pending => !pending.IsEmpty)
                .Bind(static pending => pending.FoldMap(Source.pure).runSource)));

    private static IO<Option<ChangeNotice>> Next(Ref<Option<PostgresFeed>> open, Ref<Option<ReplicationIdentity>> established,
        Func<Option<ReplicationIdentity>, IO<PostgresFeed>> connect) {
        return open.ValueIO
            .Bind(held => held.Match(Some: IO.pure, None: () => established.ValueIO.Bind(connect).Transferring(Publish)))
            .Bind(static feed => feed.Read())
            .IfFail(error => Closed(open).Bind(_ => IO.fail<Option<ChangeNotice>>(error)))
            .RetryWhile(PostgresListener.Reconnecting, static error => error.Is(Errors.Closed) || error.Exception.Exists(static thrown => thrown is NpgsqlException {
                IsTransient: true,
            } and not PostgresException { SqlState: PostgresErrorCodes.ConfigurationLimitExceeded or PostgresErrorCodes.ObjectNotInPrerequisiteState }));

        IO<PostgresFeed> Publish(PostgresFeed created) => atomicIO(() => {
            _ = established.Swap(existing => existing || Some(created.Identity));
            _ = open.Swap(_ => Some(created));
            return created;
        });
    }

    private IO<Option<ChangeNotice>> Read()
        => from arrived in IO.liftVAsync(_messages.MoveNextAsync)
               .MapFail(static error => error.HasException<NpgsqlException>() && !error.HasException<PostgresException>() ? Errors.Closed : error)
           from streaming in guard(arrived, Errors.Closed)
           from notice in _messages.Current switch {
               BeginMessage { TransactionCommitTimestamp: var at } => _committed.SwapIO(_ => Instant.FromDateTimeUtc(at)).Map(static _ => Option<ChangeNotice>.None),
               LogicalDecodingMessage { Prefix: var prefix, Data: var data }
                   when string.Equals(prefix, channel, StringComparison.Ordinal) || string.Equals(prefix, slot, StringComparison.Ordinal) =>
                   (from reader in use(() => new StreamReader(data, leaveOpen: true))
                    from payload in IO.liftAsync(env => reader.ReadToEndAsync(env.Token))
                    select Some(PostgresListener.Read(Some(payload), _committed.Value))).Bracket(),
               CommitMessage { TransactionEndLsn: var end } => IO.lift(() => {
                   _connection.SetReplicationStatus(end);
                   _ = Interlocked.Exchange(ref _pendingAck, 1);
                   return Option<ChangeNotice>.None;
               }),
               _ => IO.pure(Option<ChangeNotice>.None),
           }
           select notice;

    public ValueTask DisposeAsync()
        => new(when(Interlocked.Exchange(ref _pendingAck, 0) is 1,
                IO.liftAsync(() => _connection.SendStatusUpdate(CancellationToken.None).ToUnit()).IfFail(static _ => unitIO))
            .As()
            .Ensuring(IO.liftVAsync(() => _connection.DisposeAsync().ToUnit())
                .Ensuring(IO.liftVAsync(() => _messages.DisposeAsync().ToUnit())))
            .RunAsync(CancellationToken.None)
            .AsTask());

    private static IO<Unit> Closed(Ref<Option<PostgresFeed>> open)
        => (from held in atomicIO(() => (Held: open.Value, Detached: open.Swap(static _ => None)).Held)
            from closed in held.Traverse(static feed => IO.liftVAsync(() => feed.DisposeAsync().ToUnit())).As()
            select unit).Uninterrupted;
}
