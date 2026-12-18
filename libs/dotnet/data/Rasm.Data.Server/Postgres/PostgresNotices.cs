using System.Collections.Generic;
using System.Text.Json;
using NodaTime;
using Npgsql;
using Npgsql.Replication;
using Npgsql.Replication.PgOutput;
using Npgsql.Replication.PgOutput.Messages;
using Rasm.Traversals;

namespace Rasm.Data.Server.Postgres;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PostgresListener : IAsyncDisposable {
    private readonly CancellationTokenSource _stop = new();
    private readonly TaskCompletionSource _ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly IO<Instant> _now;
    private readonly Action<Fin<string>> _raise = static _ => { };
    private readonly Event<Fin<string>> _notices;
    private readonly Microsoft.VisualStudio.Threading.AsyncLazy<Unit> _listening;

    internal PostgresListener(NpgsqlDataSource direct, string channel, IO<Instant> now) {
        _now = now;
        _notices = new Event<Fin<string>>(ref _raise);
        _listening = new(
            () => PostgresSources.Opened(direct).Using(connection =>
                    from heard in IO.lift(() => connection.Notification += (_, notice) => _raise(notice.Payload))
                    from listened in IO.lift(() => new NpgsqlCommand($"LISTEN {PostgresSources.Quote(channel)}", connection))
                        .Using(command => IO.liftAsync(env => command.ExecuteNonQueryAsync(env.Token)))
                    from first in IO.lift(_ready.TrySetResult)
                    from missed in unless(first, IO.lift(() => _raise(""))).As()
                    from waited in IO.liftAsync(env => connection.WaitAsync(env.Token).ToUnit()).Repeat(Schedule.Forever)
                    select unit)
                .RetryWhile(Reconnecting, static error => error.Is(Errors.TimedOut) || error.Exception.Exists(static thrown => thrown is NpgsqlException { IsTransient: true }))
                .IfFail(error => IO.lift(() => _ready.TrySetException(error.ToException())).Bind(_ => IO.lift(() => _raise(error))))
                .RunAsync(_stop.Token)
                .AsTask(),
            joinableTaskFactory: null);
    }

    public async ValueTask DisposeAsync() {
        await _stop.CancelAsync().ConfigureAwait(false);
        _ = _ready.TrySetCanceled(_stop.Token);
        await _listening.DisposeValueAsync().ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
        _notices.Dispose();
        _stop.Dispose();
    }

    internal static Schedule Reconnecting { get; } = Schedule.exponential(TimeSpan.FromMilliseconds(100)) | Schedule.maxDelay(TimeSpan.FromSeconds(30));

    internal IO<Source<ChangeNotice>> Listen(string channel)
        => from notices in _notices.Subscribe()
           from started in IO.lift(() => ignore(_listening.GetValueAsync(_stop.Token)))
           from ready in IO.liftAsync(env => _ready.Task.WaitAsync(env.Token).ToUnit())
           select new Source<ChangeNotice>(
                   from notice in (Source.pure<Fin<string>>("") + notices).runSource
                   from payload in IO.lift(notice)
                   from at in _now
                   select Read(payload, at))
               .Filter(notice => notice.Channel.Length is 0 || string.Equals(notice.Channel, channel, StringComparison.Ordinal))
               .Map(notice => notice with { Channel = channel });

    internal static ChangeNotice Read(string payload, Instant at)
        => payload.Split('\n', 2) is [var scope, var body]
            ? Try.lift(() => Optional(JsonSerializer.Deserialize<string>(scope))).Run().ToOption().Flatten()
                .Map(channel => NoticePayload.Decoded(channel, body, at))
                .IfNone(() => NoticePayload.Decoded("", "", at))
            : NoticePayload.Decoded("", "", at);
}

internal sealed class PostgresFeed(LogicalReplicationConnection connection, string channel, string slot, CancellationToken token) : IAsyncDisposable {
    private readonly LogicalReplicationConnection _connection = connection;
    private readonly IAsyncEnumerator<PgOutputReplicationMessage> _messages = connection
        .StartReplication(new PgOutputReplicationSlot(slot), new PgOutputReplicationOptions(channel, PgOutputProtocolVersion.V4, messages: true), token)
        .GetAsyncEnumerator(token);
    private readonly Atom<Instant> _committed = Atom(Instant.MinValue);

    internal static Source<ChangeNotice> Followed(IO<PostgresFeed> connect, Seq<string> channels, Func<Error, Error> faulted)
        => new(SourceT
            .liftIO<IO, Ref<Option<PostgresFeed>>>(use(static () => Ref(Option<PostgresFeed>.None), Closed))
            .Bind(open => SourceT.foreverM(Next(open, connect).MapFail(faulted)
                    .Map(found => found.ToSeq().Bind(notice => channels
                        .Filter(held => notice.Channel.Length is 0 || string.Equals(held, notice.Channel, StringComparison.Ordinal))
                        .Map(held => notice with { Channel = held }))))
                .Filter(static pending => !pending.IsEmpty)
                .Bind(static pending => pending.FoldMap(Source.pure).runSource)));

    private static IO<Option<ChangeNotice>> Next(Ref<Option<PostgresFeed>> open, IO<PostgresFeed> connect)
        => (from held in open.ValueIO
            from feed in held.Match(
                Some: IO.pure,
                None: () => connect.Transferring(created => atomicIO(() => open.Swap(_ => Some(created))).Map(_ => created)))
            from notice in feed.Read()
            select notice)
            .IfFail(error => Closed(open).Bind(_ => IO.fail<Option<ChangeNotice>>(error)))
            .RetryWhile(PostgresListener.Reconnecting, static error => error.Is(Errors.Closed) || error.Exception.Exists(static thrown => thrown is NpgsqlException {
                IsTransient: true,
            } and not PostgresException { SqlState: PostgresErrorCodes.ConfigurationLimitExceeded or PostgresErrorCodes.ObjectNotInPrerequisiteState }));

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
                    select Some(PostgresListener.Read(payload, _committed.Value))).Bracket(),
               CommitMessage { TransactionEndLsn: var end } =>
                   from applied in IO.lift(() => _connection.SetReplicationStatus(end))
                   from acknowledged in IO.liftAsync(env => _connection.SendStatusUpdate(env.Token).ToUnit())
                   select Option<ChangeNotice>.None,
               _ => IO.pure(Option<ChangeNotice>.None),
           }
           select notice;

    public ValueTask DisposeAsync() => new(IO.liftVAsync(() => _connection.DisposeAsync().ToUnit())
        .Ensuring(IO.liftVAsync(() => _messages.DisposeAsync().ToUnit())).RunAsync(CancellationToken.None).AsTask());

    private static IO<Unit> Closed(Ref<Option<PostgresFeed>> open)
        => (from held in atomicIO(() => (Held: open.Value, Detached: open.Swap(static _ => None)).Held)
            from closed in held.Traverse(static feed => IO.liftVAsync(() => feed.DisposeAsync().ToUnit())).As()
            select unit).Uninterrupted;
}
