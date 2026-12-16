using System.Collections.Generic;
using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading.Channels;
using NodaTime;
using Rasm.Data.Documents;
using Rasm.Traversals;
using StackExchange.Redis;
using StackExchange.Redis.Availability;

namespace Rasm.Data.Server.Caching;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum KeyFamily {
    Value,
    Document,
    Entry,
    Tag,
}

// --- [MODELS] --------------------------------------------------------------------------

internal closed record CommandScope(IDatabaseAsync Target) {
    internal sealed record Direct(IDatabase Database) : CommandScope(Database);

    internal sealed record Batch(IBatch Pending) : CommandScope(Pending);

    internal sealed record Transaction(ITransaction Pending, Atom<Seq<(ConditionResult Held, Error Unmet)>> Guards, Atom<bool> Sent) : CommandScope(Pending);

    internal Fin<Unit> Answerable
        => this switch {
            Transaction { Sent.Value: false } => Fault.Of(DataReason.Unsupported, (Engine: typeof(ValkeyInterpreter), Read: typeof(ITransaction))),
            Direct or Batch or Transaction => unit,
        };
}

internal sealed record WriteGuard(RedisKey Stored, When Native, params Seq<(Condition Rule, DataReason Unmet)> Conditions);

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed partial class ValkeyInterpreter(IO<Instant> now, ValkeyAddress address, ValkeyConnection connection, IDatabase database, CommandScope commands)
    : StoreInterpreter(now) {

    // --- [LIFECYCLE]

    public override async ValueTask DisposeAsync() {
        await connection.DisposeAsync().ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    private Fin<Unit> Serving<TMode>() where TMode : ValkeyMode => Fault.Unless(address.Mode is TMode, DataReason.Unsupported, (Engine: typeof(ValkeyInterpreter), address.Mode));

    private static IO<TResult> Sent<TResult>(Func<Task<TResult>> command) => IO.liftAsync(command).MapFail(Faulted);

    private IO<IO<TResult>> Staged<TStaged, TResult>(IO<Task<TStaged>> stage, Func<TStaged, IO<TResult>> read)
        => stage.MapFail(Faulted).Map(staged => IO.lift(Fin<Unit> () => commands.Answerable).Bind(_ => IO.liftAsync(env => staged.WaitAsync(env.Token))).Bind(read).MapFail(Faulted));

    // --- [SCOPES]

    protected override Fin<Unit> Accepts(Scope scope)
        => (scope, address.Mode) switch {
            (Scope.Batch, _) or (Scope.WriteTransaction, ValkeyMode.DurableKeyValue) => unit,
            (Scope.ReadTransaction, _) or (Scope.WriteTransaction, ValkeyMode.Cache) => base.Accepts(scope),
        };

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => scope switch {
            Scope.Batch => from batch in IO.lift(() => database.CreateBatch())
                           from read in IO.lift(() => plan(Within(new CommandScope.Batch(batch)))).Flatten()
                           from sent in IO.lift(batch.Execute)
                           from value in read
                           select value,
            Scope.WriteTransaction => Transacted(plan),
            Scope.ReadTransaction => base.RunScope(scope, plan),
        };

    private ValkeyInterpreter Within(CommandScope scope) => new(Now, address, connection, database, scope);

    private IO<TResult> Transacted<TResult>(Func<ValkeyInterpreter, Fin<IO<IO<TResult>>>> plan)
        => from open in IO.lift(() => new CommandScope.Transaction(database.CreateTransaction(), Atom(Seq<(ConditionResult Held, Error Unmet)>()), Atom(value: false)))
           from read in IO.lift(() => plan(Within(open))).Flatten()
           from sending in open.Sent.SwapIO(static _ => true)
           from committed in Sent(() => open.Pending.ExecuteAsync())
           from value in committed
               ? read
               : read
                   .Bind(static _ => IO.fail<TResult>(Errors.Cancelled))
                   .MapFail(error => error.Is(Errors.Cancelled)
                       ? open.Guards.Value.Find(static guard => !guard.Held.WasSatisfied).Map(static guard => guard.Unmet).IfNone(() => Fault.Of(DataReason.Conflict, typeof(ITransaction)))
                       : error)
           select value;

    // --- [WRITES]

    private Fin<IO<IO<TResult>>> Written<TResult>(KeyFamily family, string space, string key, ChangeKind kind, Option<Precondition> when,
        Func<IDatabaseAsync, RedisKey, When, IO<Task<(bool Wrote, TResult Answer)>>> write)
        => (Serving<ValkeyMode.DurableKeyValue>(), Guarded(family, Key(family, space, key), kind, when))
            .Apply((_, guard) => (commands, guard) switch {
                (CommandScope.Transaction open, _) => Staged(
                    from held in IO.lift(() => guard.Conditions
                        .Map(row => (Held: open.Pending.AddCondition(row.Rule), Unmet: (Error)Fault.Of(row.Unmet, (Space: space, Key: key))))
                        .Strict())
                    from guards in open.Guards.SwapIO(rows => rows + held)
                    from sent in write(open.Target, guard.Stored, When.Always)
                    from noticed in Noticed(open.Target, space, key, kind)
                    select sent,
                    static held => IO.pure(held.Answer)),
                (CommandScope.Direct, { Native: When.Always, Conditions.IsEmpty: false })
                    => Transacted(own => own.Written(family, space, key, kind, when, write)).Map(static answer => IO.pure(answer)),
                (CommandScope.Direct or CommandScope.Batch, _) => Staged(
                    write(commands.Target, guard.Stored, guard.Native),
                    held => from met in guard.Conditions.Filter(_ => !held.Wrote).Traverse(row => IO.fail<Unit>(Fault.Of(row.Unmet, (Space: space, Key: key)))).As()
                            from noticed in iff(held.Wrote, Noticed(database, space, key, kind), IO.pure(unit))
                            select held.Answer),
            })
            .As();

    private Fin<WriteGuard> Guarded(KeyFamily family, RedisKey stored, ChangeKind kind, Option<Precondition> when)
        => when
            .Map(Fin<WriteGuard> (stated) => (stated, family, kind, commands) switch {
                (Precondition.Absent, _, ChangeKind.Upserted, _) => new WriteGuard(stored, When.NotExists, (Condition.KeyNotExists(stored), DataReason.Taken)),
                (Precondition.Absent, _, _, _) => Fault.Of(DataReason.Invalid, (Change: kind, When: stated)),
                (Precondition.Exists, _, _, _) => new WriteGuard(stored, When.Exists, (Condition.KeyExists(stored), DataReason.NotFound)),
                (Precondition.Matching { Revision: var revision }, KeyFamily.Document, _, CommandScope.Direct or CommandScope.Transaction) => new WriteGuard(
                    stored,
                    When.Always,
                    (Condition.KeyExists(stored), DataReason.NotFound),
                    (Condition.HashEqual(stored, RevisionField, revision.To()), DataReason.Conflict)),
                (Precondition.Matching or Precondition.AtVersion, _, _, _) => Fault.Of(DataReason.Unsupported, (Engine: typeof(ValkeyInterpreter), Family: family, When: stated)),
            })
            .IfNone(new WriteGuard(stored, When.Always));

    private Fin<IO<IO<bool>>> Deleted(KeyFamily family, string space, string key, Option<Precondition> when)
        => Written(family, space, key, ChangeKind.Deleted, when, static (through, stored, _) => IO.lift(() => through.KeyDeleteAsync(stored).Map(static gone => (gone, gone))));

    private static IO<Unit> Noticed(IDatabaseAsync through, string channel, string key, ChangeKind kind)
        => IO.lift(() => ignore(through.PublishAsync(RedisChannel.Literal(channel), NoticePayload.Encoded(key, kind), CommandFlags.FireAndForget)));

    // --- [VALUES]

    protected override Fin<IO<IO<Option<EncodedBytes>>>> GetValue(string keyspace, string key)
        => Serving<ValkeyMode.DurableKeyValue>().Map(_ => Staged(
            IO.lift(() => commands.Target.StringGetAsync(Key(KeyFamily.Value, keyspace, key))),
            static held => IO.lift(Unsealed(held))));

    protected override Fin<IO<IO<Unit>>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => Written(KeyFamily.Value, keyspace, key, ChangeKind.Upserted, when, (through, stored, native) => IO.lift(() => through
            .StringSetAsync(stored, Sealed(value), expiry.Map(static span => new Expiration(span.ToTimeSpan())).IfNone(Expiration.Default), native)
            .Map(static wrote => (wrote, unit))));

    protected override Fin<IO<IO<bool>>> RemoveValue(string keyspace, string key, Option<Precondition> when) => Deleted(KeyFamily.Value, keyspace, key, when);

    protected override Fin<IO<IO<Seq<string>>>> ScanValues(string keyspace, Option<string> prefix, Option<int> limit)
        => Serving<ValkeyMode.DurableKeyValue>().Map(_ => Scanned(KeyFamily.Value, keyspace, prefix, limit).MapFail(Faulted).Map(static keys => IO.pure(keys)));

    // --- [DOCUMENTS]

    private const string RevisionField = "revision";

    private static readonly RedisValue[] s_stamp = [RevisionField, "at", "bytes", "version"];
    private static readonly RedisValue[] s_document = [.. s_stamp, "codec", "content"];

    protected override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key)
        => Serving<ValkeyMode.DurableKeyValue>().Map(_ => Staged(
            IO.lift(() => commands.Target.HashGetAsync(Key(KeyFamily.Document, collection, key), s_document)),
            fields => IO.lift(Opened<EncodedBytes>(
                key,
                fields,
                fields is [.., var codec, var content] && (string?)codec is { } name && CodecKind.TryGet(name, out CodecKind? kind)
                    ? new EncodedBytes(kind, content)
                    : Fault.Of(DataReason.Corrupt, (Collection: collection, Key: key))))));

    protected override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => Written(KeyFamily.Document, collection, key, ChangeKind.Upserted, when, (through, stored, native) =>
            from at in Now
            let ticks = at.ToUnixTimeTicks()
            let revision = Revision.Create(ContentKeys
                .Of(content.Kind.Key, hash => hash.Integer(ticks).Integer(version.IfNone(-1)).Bytes(content.Bytes.Span))
                .ToString("x32", CultureInfo.InvariantCulture))
            from sent in IO.lift(() => through.HashFieldSetAndSetExpiryAsync(
                stored,
                [
                    .. s_document.Zip<RedisValue, RedisValue, HashEntry>(
                        [revision.To(), ticks, content.Bytes.Length, version.Map(static held => (RedisValue)held).IfNone(RedisValue.EmptyString), content.Kind.Key, content.Bytes],
                        static (name, value) => new HashEntry(name, value)),
                ],
                when: native))
            select sent.Map(wrote => ((bool)wrote, revision)));

    protected override Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when) => Deleted(KeyFamily.Document, collection, key, when);

    protected override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Option<string> prefix, Option<int> limit)
        => Serving<ValkeyMode.DurableKeyValue>().Map(_ => (
                from keys in Scanned(KeyFamily.Document, collection, prefix, limit)
                from found in keys
                    .Traverse(key => IO.liftAsync(() => database.HashGetAsync(Key(KeyFamily.Document, collection, key), s_stamp)).Bind(fields => IO.lift(Opened(key, fields, Fin.Succ(unit)))))
                    .As()
                select found.Somes())
            .MapFail(Faulted)
            .Map(static listed => IO.pure(listed)));

    private static Fin<Option<Stored<TValue>>> Opened<TValue>(string key, RedisValue[] fields, Fin<TValue> value)
        => fields switch {
            [{ IsNull: true }, ..] => Option<Stored<TValue>>.None,
            [var revision, var at, var bytes, var version, ..] when (string?)revision is { } text && at.TryParse(out long ticks) && bytes.TryParse(out long count) => (Revision.From(text), value)
                .Apply((stamp, held) => Some(new Stored<TValue>(
                    key,
                    held,
                    stamp,
                    Instant.FromUnixTimeTicks(ticks),
                    count,
                    Some(version).Filter(static stated => stated.HasValue).Map(static stated => (int)stated))))
                .As(),
            _ => Fault.Of(DataReason.Corrupt, (Key: key, Fields: fields.Length)),
        };

    // --- [CACHE]

    protected override Fin<IO<IO<TValue>>> GetOrAdd<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec, Option<CacheEntryPolicy> policy)
        => address.Mode switch {
            ValkeyMode.Cache { DefaultPolicy: var fallback } => (policy.ToSeq() + fallback.ToSeq())
                .Traverse(stated => Fault
                    .Unless(stated is { FailSafeMax.IsNone: true, SoftTimeout.IsNone: true }, DataReason.Unsupported, (Engine: typeof(ValkeyInterpreter), Region: region, Policy: stated))
                    .Map(_ => stated))
                .As()
                .Map(stated => Cached(
                        region,
                        key,
                        factory,
                        codec,
                        stated.Choose(static held => held.Duration).Head.Map(static span => span.ToTimeSpan()),
                        stated.Bind(static held => held.Tags))
                    .Map(static value => IO.pure(value))),
            ValkeyMode.DurableKeyValue => Fault.Of(DataReason.Unsupported, (Engine: typeof(ValkeyInterpreter), address.Mode)),
        };

    protected override Fin<IO<IO<Unit>>> EvictKey(string region, string key)
        => Serving<ValkeyMode.Cache>().Map(_ => Staged(
            IO.lift(() => commands.Target.KeyDeleteAsync(Key(KeyFamily.Entry, region, key))),
            static _ => IO.pure(unit)));

    protected override Fin<IO<IO<Unit>>> EvictTag(string region, string tag)
        => Serving<ValkeyMode.Cache>().Map(_ => Staged(
            IO.liftVAsync(env => database.HashScanNoValuesAsync(Key(KeyFamily.Tag, region, tag)).ToArrayAsync(env.Token))
                .Map(members => Task.WhenAll(members.SelectMany(member => Seq(
                    commands.Target.KeyDeleteAsync(Key(KeyFamily.Entry, region, member.ToString())),
                    commands.Target.HashDeleteAsync(Key(KeyFamily.Tag, region, tag), member))))),
            static _ => IO.pure(unit)));

    private readonly Atom<HashMap<string, Microsoft.VisualStudio.Threading.AsyncLazy<RedisValue>>> _misses = Atom(HashMap<string, Microsoft.VisualStudio.Threading.AsyncLazy<RedisValue>>());

    private IO<TValue> Cached<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec, Option<TimeSpan> duration, Seq<string> tags)
        => Sent(() => database.StringGetAsync(Key(KeyFamily.Entry, region, key))).Bind(held => Unsealed(held).ToOption().Flatten().Bind(found => codec.Decode(found).ToOption()).Match(
            Some: static found => IO.pure(found),
            None: () => Filled(
                    Key(KeyFamily.Entry, region, key),
                    from made in factory()
                    from encoded in IO.lift(codec.Encode(made))
                    from tagged in Sent(() => Task.WhenAll(tags.Map(tag => database.HashFieldSetAndSetExpiryAsync(
                        Key(KeyFamily.Tag, region, tag),
                        key,
                        RedisValue.EmptyString,
                        duration.ToNullable()))))
                    from present in Sent(() => database.StringSetAndGetAsync(
                        Key(KeyFamily.Entry, region, key),
                        Sealed(encoded),
                        duration.ToNullable(),
                        when: held.IsNull ? When.NotExists : When.Always))
                    select held.IsNull && !present.IsNull ? present : Sealed(encoded))
                .Bind(IO<TValue> (RedisValue filled) => IO.lift(Unsealed(filled).Bind(Fin<TValue> (Option<EncodedBytes> found) => found.ToFin(Fault.Of(DataReason.Corrupt, (Region: region, Key: key))).Bind(codec.Decode))))));

    private IO<RedisValue> Filled(string entry, IO<RedisValue> fill)
        => IO.lift(env => _misses.Swap(held => held.ContainsKey(entry)
                ? held
                : held.Add(entry, new Microsoft.VisualStudio.Threading.AsyncLazy<RedisValue>(() => fill.RunAsync(env).AsTask(), joinableTaskFactory: null)))[entry])
            .Bind(pending => IO.liftAsync(env => pending.GetValueAsync(env.Token))
                .Ensuring(IO.lift(() => _misses.Swap(held => held.Find(entry).Exists(current => ReferenceEquals(current, pending)) ? held.Remove(entry) : held))));

    // --- [NOTICES]

    protected override Fin<IO<IO<Source<ChangeNotice>>>> Watch(string channel, Option<string> prefix)
        => IO.pure(IO.pure(new Source<ChangeNotice>(SourceT
            .liftIO<IO, IAsyncEnumerable<ChangeNotice>>(
                from inbox in IO.lift(static () => Channel.CreateUnbounded<ChangeNotice>(new UnboundedChannelOptions { SingleReader = true }))
                let missed = new Action(() => inbox.Writer.TryWrite(new ChangeNotice(channel, "", ChangeKind.Invalidated, None, Now.Run())))
                let restored = new EventHandler<ConnectionFailedEventArgs>((_, _) => missed())
                from reconnecting in use(
                    IO.lift(() => connection.Multiplexer.ConnectionRestored += restored),
                    _ => IO.lift(() => connection.Multiplexer.ConnectionRestored -= restored))
                from messages in use(
                    IO.liftAsync(() => connection.Multiplexer.GetSubscriber().SubscribeAsync(RedisChannel.Literal(address.KeyPrefix + channel))),
                    static queue => IO.liftAsync(() => queue.UnsubscribeAsync().ToUnit()))
                from receiving in IO.lift(() => messages.OnMessage(message => inbox.Writer.TryWrite(NoticePayload.Decoded(channel, message.Message.ToString(), Now.Run()))))
                from subscribed in IO.lift(missed)
                from token in IO.token
                select inbox.Reader.ReadAllAsync(token))
            .Bind(static notices => Source.lift(notices).runSource))
            .Filter(notice => NoticePayload.Passes(notice, prefix))));

    protected override Fin<IO<IO<Option<long>>>> Publish(string channel, string message)
        => Staged(
            IO.lift(() => commands.Target.PublishAsync(RedisChannel.Literal(channel), message)),
            static count => IO.pure(Some(count)));

    // --- [KEYS]

    [GeneratedRegex(@"[*?\[\]\\]")]
    private static partial Regex Glob { get; }

    private static string Key(KeyFamily family, string space, string key)
        => string.Join(
            ':',
            family switch {
                KeyFamily.Value => "kv",
                KeyFamily.Document => "doc",
                KeyFamily.Entry => "cache",
                KeyFamily.Tag => "tag",
            },
            Uri.EscapeDataString(space),
            key);

    private IO<Seq<string>> Scanned(KeyFamily family, string space, Option<string> prefix, Option<int> limit) {
        string root = address.KeyPrefix + Key(family, space, "");
        return toSeq(connection.Multiplexer.GetServers())
            .Filter(static server => !server.IsReplica)
            .Traverse(server => IO.liftVAsync(env => server
                .KeysAsync(pattern: $"{Glob.Replace(prefix.Fold(root, string.Concat), @"\$0")}*")
                .ToArrayAsync(env.Token)))
            .As()
            .Map(found => toSeq(found
                .Bind(static keys => toSeq(keys))
                .Map(held => held.ToString()[root.Length..])
                .Distinct()
                .Order(StringComparer.Ordinal)
                .Take(limit.IfNone(int.MaxValue))));
    }

    // --- [CONTENT]

    private const byte Mark = (byte)':';

    private static RedisValue Sealed(EncodedBytes content) => (byte[])[.. Encoding.UTF8.GetBytes(content.Kind.Key), Mark, .. content.Bytes.Span];

    private static Fin<Option<EncodedBytes>> Unsealed(RedisValue held)
        => (ReadOnlyMemory<byte>)held switch {
            _ when held.IsNull => Option<EncodedBytes>.None,
            var bytes when bytes.Span.IndexOf(Mark) is >= 0 and var mark && CodecKind.TryGet(Encoding.UTF8.GetString(bytes.Span[..mark]), out CodecKind? kind)
                => Some(new EncodedBytes(kind, bytes[(mark + 1)..])),
            var bytes => Fault.Of(DataReason.Corrupt, (Stored: typeof(EncodedBytes), bytes.Length)),
        };

    // --- [FAULTS]

    internal static Error Faulted(Error error)
        => (error.Is(Errors.TimedOut)
                ? Some(DataReason.Unavailable)
                : error.Exception.Bind(static Option<DataReason> (thrown) => new FaultContext(thrown).ErrorKind switch {
                    RedisErrorKind.ConnectionFault or RedisErrorKind.Timeout or RedisErrorKind.Loading or RedisErrorKind.ReadOnly or RedisErrorKind.ClusterDown or RedisErrorKind.MasterDown
                        or RedisErrorKind.TryAgain or RedisErrorKind.NoReplicas or RedisErrorKind.Misconfigured or RedisErrorKind.UnknownRedirectTarget => DataReason.Unavailable,
                    RedisErrorKind.NoPermission or RedisErrorKind.NoAuth or RedisErrorKind.WrongPass or RedisErrorKind.NotPermitted => DataReason.AccessDenied,
                    RedisErrorKind.OutOfMemory or RedisErrorKind.Busy or RedisErrorKind.MaxClients => DataReason.Throttled,
                    RedisErrorKind.None when thrown is not (RedisCommandException or ArgumentException) => None,
                    _ => DataReason.Invalid,
                }))
            .Map<Error>(reason => Fault.Of(reason, typeof(ValkeyAddress), inner: error))
            .IfNone(error);
}
