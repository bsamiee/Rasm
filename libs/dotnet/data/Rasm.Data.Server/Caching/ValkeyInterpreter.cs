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

[SmartEnum<string>]
internal sealed partial class KeyFamily {
    public static readonly KeyFamily Value = new("kv");
    public static readonly KeyFamily Document = new("doc");
    public static readonly KeyFamily Entry = new("cache");
    public static readonly KeyFamily Tag = new("tag");

    internal string Of(string space, string key) => string.Join(':', Key, Uri.EscapeDataString(space), key);
}

// --- [MODELS] --------------------------------------------------------------------------

internal closed record Cell(KeyFamily Family, string Space, string Key) {
    internal const string RevisionField = "revision";

    internal static readonly RedisValue[] s_stamp = [RevisionField, "at", "bytes", "version"];
    private static readonly RedisValue[] s_document = [.. s_stamp, "codec", "content"];

    internal string Stored => Family.Of(Space, Key);

    internal sealed record Value(string Space, string Key) : Cell(KeyFamily.Value, Space, Key);

    internal sealed record Document(string Space, string Key) : Cell(KeyFamily.Document, Space, Key);

    internal Task<RedisValue[]> Fetched(IDatabaseAsync through)
        => this switch {
            Value => through.StringGetAsync(Stored).Map(static held => (RedisValue[])[held]),
            Document => through.HashGetAsync(Stored, s_document),
        };

    internal Task<bool> Sent(IDatabaseAsync through, Option<(RedisValue[] Fields, Expiration Expiry)> content, When native)
        => content.Match(
            Some: put => this switch {
                Value => through.StringSetAsync(Stored, put.Fields[0], put.Expiry, native),
                Document => through
                    .HashFieldSetAndSetExpiryAsync(Stored, [.. s_document.Zip(put.Fields, static (name, value) => new HashEntry(name, value))], when: native)
                    .Map(static wrote => (bool)wrote),
            },
            None: () => through.KeyDeleteAsync(Stored));

    internal Condition Unchanged(RedisValue[] held)
        => held[0].IsNull
            ? Condition.KeyNotExists(Stored)
            : this switch {
                Value => Condition.StringEqual(Stored, held[0]),
                Document => Condition.HashEqual(Stored, RevisionField, held[0]),
            };

    internal Fin<Option<Revision>> Revised(RedisValue[] held)
        => this switch {
            Value => Unsealed(held[0]).Map(static found => found.Map(static row => row.Revision)),
            Document => Optional((string?)held[0]).Traverse(Revision.From).As(),
        };

    // --- [CONTENT]

    private const byte Mark = (byte)':';

    internal static RedisValue Sealed(Revision revision, EncodedBytes content)
        => (byte[])[.. Encoding.UTF8.GetBytes(content.Kind.Key), Mark, .. Encoding.UTF8.GetBytes(revision.To()), Mark, .. content.Bytes.Span];

    internal static Fin<Option<(EncodedBytes Value, Revision Revision)>> Unsealed(RedisValue held)
        => (ReadOnlyMemory<byte>)held switch {
            _ when held.IsNull => Option<(EncodedBytes Value, Revision Revision)>.None,
            var bytes when bytes.Span.IndexOf(Mark) is >= 0 and var named
                && bytes.Span[(named + 1)..].IndexOf(Mark) is > 0 and var stamped
                && CodecKind.TryGet(Encoding.UTF8.GetString(bytes.Span[..named]), out CodecKind? kind)
                => Revision
                    .From(Encoding.UTF8.GetString(bytes.Span.Slice(named + 1, stamped)))
                    .Map(revision => Some((new EncodedBytes(kind, bytes[(named + stamped + 2)..]), revision))),
            var bytes => Fault.Of(DataReason.Corrupt, (Stored: typeof(EncodedBytes), bytes.Length)),
        };
}

internal closed record CommandScope(IDatabaseAsync Target) {
    internal sealed record Direct(IDatabase Database) : CommandScope(Database);

    internal sealed record Batch(IBatch Pending) : CommandScope(Pending);

    internal sealed record Transaction(ITransaction Pending) : CommandScope(Pending) {
        internal Atom<HashMap<Cell, RedisValue[]>> Cells { get; } = Atom(HashMap<Cell, RedisValue[]>());

        internal Atom<Seq<(ConditionResult Held, Error Moved)>> Guards { get; } = Atom(Seq<(ConditionResult Held, Error Moved)>());

        internal Atom<Seq<Task>> Queued { get; } = Atom(Seq<Task>());
    }
}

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

    private static IO<IO<TResult>> Staged<TStaged, TResult>(IO<Task<TStaged>> stage, Func<TStaged, IO<TResult>> read)
        => stage.MapFail(Faulted).Map(staged => IO.liftAsync(env => staged.WaitAsync(env.Token)).Bind(read).MapFail(Faulted));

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
        => from open in IO.lift(() => new CommandScope.Transaction(database.CreateTransaction()))
           from read in IO.lift(() => plan(Within(open))).Flatten()
           from committed in Sent(() => open.Pending.ExecuteAsync())
           let guards = open.Guards.Value
           from settled in Sent(() => Task.WhenAll(open.Queued.Value).ToUnit())
               .Bind(done => committed ? IO.pure(done) : IO.fail<Unit>(Errors.Cancelled))
               .MapFail(error => error.Is(Errors.Cancelled)
                   ? (guards.Find(static guard => !guard.Held.WasSatisfied) || (guards.Count is 1 ? guards.Head : None))
                       .Map(static guard => guard.Moved)
                       .IfNone(static () => Fault.Of(DataReason.Contended, typeof(ITransaction)))
                   : error)
           from value in read
           select value;

    private IO<RedisValue[]> Held(CommandScope.Transaction open, Cell cell, DataReason moved)
        => IO.lift(() => open.Cells.Value.Find(cell)).Bind(seen => seen.Match(
            Some: static held => IO.pure(held),
            None: () => from held in Sent(() => cell.Fetched(database))
                        from guard in IO.lift(() => open.Pending.AddCondition(cell.Unchanged(held)))
                        from guarded in open.Guards.SwapIO(guards => guards.Add((guard, Fault.Of(moved, (cell.Space, cell.Key)))))
                        from kept in open.Cells.SwapIO(cells => cells.AddOrUpdate(cell, held))
                        select held));

    // --- [CELLS]

    private Fin<IO<IO<TResult>>> Read<TResult>(Cell cell, Func<RedisValue[], Fin<TResult>> read)
        => Serving<ValkeyMode.DurableKeyValue>().Map(_ => commands switch {
            CommandScope.Transaction open => Held(open, cell, DataReason.Contended).Bind(held => IO.lift(read(held))).Map(static answer => IO.pure(answer)),
            CommandScope.Direct or CommandScope.Batch => Staged(IO.lift(() => cell.Fetched(commands.Target)), held => IO.lift(read(held))),
        });

    private Fin<IO<IO<Revision>>> Put(Cell cell, EncodedBytes content, Option<int> version, Expiration expiry, Option<Precondition> when, Func<Revision, long, RedisValue[]> fields)
        => Writable(when).Map(_ =>
            from at in Now
            let revision = Stamped(at, content, version)
            from read in Written(cell, Some((Fields: fields(revision, at.ToUnixTimeTicks()), Expiry: expiry)), when)
            select read.Map(_ => revision));

    private Fin<Unit> Writable(Option<Precondition> when)
        => (Serving<ValkeyMode.DurableKeyValue>(),
                Fault.Unless(
                    when.ForAll(stated => (stated, commands) is not ((Precondition.AtVersion, _) or (Precondition.Matching, CommandScope.Batch))),
                    DataReason.Unsupported,
                    (Engine: typeof(ValkeyInterpreter), When: when)))
            .Apply(static (_, _) => unit)
            .As();

    private IO<IO<bool>> Written(Cell cell, Option<(RedisValue[] Fields, Expiration Expiry)> content, Option<Precondition> when)
        => (commands, when.Exists(static stated => stated is Precondition.Matching)) switch {
            (CommandScope.Transaction open, _) => Queued(open, cell, content, when).Map(static wrote => IO.pure(wrote)),
            (CommandScope.Direct, true) => Transacted(own => Fin.Succ(own.Written(cell, content, when))).Map(static wrote => IO.pure(wrote)),
            (CommandScope.Direct or CommandScope.Batch, _) => Staged(
                IO.lift(() => cell.Sent(commands.Target, content, when.Map(static stated => stated is Precondition.Absent ? When.NotExists : When.Exists).IfNone(When.Always))),
                wrote => from met in when
                             .Filter(_ => !wrote)
                             .Traverse(stated => IO.fail<Unit>(Fault.Of(stated is Precondition.Absent ? DataReason.Taken : DataReason.NotFound, (cell.Space, cell.Key))))
                             .As()
                         from noticed in iff(wrote, Noticed(database, cell, content.IsSome ? ChangeKind.Upserted : ChangeKind.Deleted), IO.pure(unit))
                         select wrote),
        };

    private IO<bool> Queued(CommandScope.Transaction open, Cell cell, Option<(RedisValue[] Fields, Expiration Expiry)> content, Option<Precondition> when)
        => from held in when.IsNone && content.IsSome
               ? IO.pure<RedisValue[]>([RedisValue.Null])
               : Held(open, cell, when.Map(static stated => stated switch {
                   Precondition.Absent => DataReason.Taken,
                   Precondition.Matching => DataReason.Conflict,
                   Precondition.Exists or Precondition.AtVersion => DataReason.Contended,
               }).IfNone(DataReason.Contended))
           from met in IO.lift(when.Traverse(stated => cell.Revised(held).Bind(revision => stated.Met(revision, (cell.Space, cell.Key)))).As())
           let wrote = content.IsSome || !held[0].IsNull
           from sent in IO.lift(() => cell.Sent(open.Pending, content, When.Always))
           from queued in open.Queued.SwapIO(tasks => tasks.Add(sent))
           from kept in open.Cells.SwapIO(cells => cells.AddOrUpdate(cell, content.Map(static put => put.Fields).IfNone([RedisValue.Null])))
           from noticed in iff(wrote, Noticed(open.Pending, cell, content.IsSome ? ChangeKind.Upserted : ChangeKind.Deleted), IO.pure(unit))
           select wrote;

    private static IO<Unit> Noticed(IDatabaseAsync through, Cell cell, ChangeKind kind)
        => IO.lift(() => ignore(through.PublishAsync(RedisChannel.Literal(cell.Space), NoticePayload.Encoded(cell.Key, kind), CommandFlags.FireAndForget)));

    private static Revision Stamped(Instant at, EncodedBytes content, Option<int> version)
        => Revision.Create(ContentKeys
            .Of(content.Kind.Key, hash => hash.Integer(at.ToUnixTimeTicks()).Integer(version.IfNone(-1)).Bytes(content.Bytes.Span))
            .ToString("x32", CultureInfo.InvariantCulture));

    [GeneratedRegex(@"[*?\[\]\\]")]
    private static partial Regex Glob { get; }

    private IO<Seq<string>> Scanned(Func<string, Cell> cell, Page page) {
        string root = address.KeyPrefix + cell("").Stored;
        return from found in toSeq(connection.Multiplexer.GetServers())
                   .Filter(static server => !server.IsReplica)
                   .Traverse(server => IO.liftVAsync(env => server
                       .KeysAsync(pattern: $"{Glob.Replace(page.Prefix.Fold(root, string.Concat), @"\$0")}*")
                       .ToArrayAsync(env.Token)))
                   .As()
               from cells in IO.lift(() => commands is CommandScope.Transaction open ? open.Cells.Value : HashMap<Cell, RedisValue[]>())
               select page.Over(
                   (found.Bind(static keys => toSeq(keys)).Map(held => held.ToString()[root.Length..])
                           + toSeq(cells.Keys).Filter(own => own == cell(own.Key)).Map(static own => own.Key))
                       .Distinct()
                       .Filter(key => cells.Find(cell(key)).ForAll(static held => !held[0].IsNull)),
                   identity);
    }

    // --- [VALUES]

    protected override Fin<IO<IO<Option<(EncodedBytes Value, Revision Revision)>>>> GetValue(string keyspace, string key)
        => Read(new Cell.Value(keyspace, key), static held => Cell.Unsealed(held[0]));

    protected override Fin<IO<IO<Revision>>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => Put(
            new Cell.Value(keyspace, key),
            value,
            None,
            expiry.Map(static span => new Expiration(span.ToTimeSpan())).IfNone(Expiration.Default),
            when,
            (revision, _) => [Cell.Sealed(revision, value)]);

    protected override Fin<IO<IO<bool>>> RemoveValue(string keyspace, string key, Option<Precondition> when)
        => Writable(when).Map(_ => Written(new Cell.Value(keyspace, key), None, when));

    protected override Fin<IO<IO<Seq<string>>>> ScanValues(string keyspace, Page page)
        => Serving<ValkeyMode.DurableKeyValue>().Map(_ => Scanned(key => new Cell.Value(keyspace, key), page).MapFail(Faulted).Map(static keys => IO.pure(keys)));

    // --- [DOCUMENTS]

    protected override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key)
        => Read(new Cell.Document(collection, key), fields => Opened<EncodedBytes>(
            key,
            fields,
            fields is [.., var codec, var content] && (string?)codec is { } name && CodecKind.TryGet(name, out CodecKind? kind)
                ? new EncodedBytes(kind, content)
                : Fault.Of(DataReason.Corrupt, (Collection: collection, Key: key))));

    protected override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => Put(
            new Cell.Document(collection, key),
            content,
            version,
            Expiration.Default,
            when,
            (revision, ticks) => [
                revision.To(), ticks, content.Bytes.Length, version.Map(static held => (RedisValue)held).IfNone(RedisValue.EmptyString), content.Kind.Key, content.Bytes,
            ]);

    protected override Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when)
        => Writable(when).Map(_ => Written(new Cell.Document(collection, key), None, when));

    protected override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Page page)
        => Serving<ValkeyMode.DurableKeyValue>().Map(_ => (
                from keys in Scanned(key => new Cell.Document(collection, key), page)
                from found in commands is CommandScope.Transaction open
                    ? keys.MapM(key => Held(open, new Cell.Document(collection, key), DataReason.Contended))
                    : keys.Traverse(key => IO.liftAsync(() => database.HashGetAsync(KeyFamily.Document.Of(collection, key), Cell.s_stamp))).As()
                from listed in IO.lift(keys.Zip(found).Traverse(static row => Opened(row.First, row.Second, Fin.Succ(unit))).As())
                select listed.Somes())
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
            IO.lift(() => commands.Target.KeyDeleteAsync(KeyFamily.Entry.Of(region, key))),
            static _ => IO.pure(unit)));

    protected override Fin<IO<IO<Unit>>> EvictTag(string region, string tag)
        => Serving<ValkeyMode.Cache>().Map(_ => Staged(
            IO.liftVAsync(env => database.HashScanNoValuesAsync(KeyFamily.Tag.Of(region, tag)).ToArrayAsync(env.Token))
                .Map(members => Task.WhenAll(members.SelectMany(member => Seq(
                    commands.Target.KeyDeleteAsync(KeyFamily.Entry.Of(region, member.ToString())),
                    commands.Target.HashDeleteAsync(KeyFamily.Tag.Of(region, tag), member))))),
            static _ => IO.pure(unit)));

    private readonly Atom<HashMap<string, Microsoft.VisualStudio.Threading.AsyncLazy<RedisValue>>> _misses = Atom(HashMap<string, Microsoft.VisualStudio.Threading.AsyncLazy<RedisValue>>());

    private IO<TValue> Cached<TValue>(string region, string key, Func<IO<TValue>> factory, StoreCodec<TValue> codec, Option<TimeSpan> duration, Seq<string> tags)
        => Sent(() => database.StringGetAsync(KeyFamily.Entry.Of(region, key))).Bind((RedisValue held) => Decoded(held, codec, (region, key)).Match(
            Succ: static found => IO.pure(found),
            Fail: _ => Filled(
                    KeyFamily.Entry.Of(region, key),
                    from made in factory()
                    from encoded in IO.lift(codec.Encode(made))
                    from at in Now
                    let fresh = Cell.Sealed(Stamped(at, encoded, None), encoded)
                    from tagged in Sent(() => Task.WhenAll(tags.Map(tag => database.HashFieldSetAndSetExpiryAsync(
                        KeyFamily.Tag.Of(region, tag),
                        key,
                        RedisValue.EmptyString,
                        duration.ToNullable()))))
                    from present in Sent(() => database.StringSetAndGetAsync(
                        KeyFamily.Entry.Of(region, key),
                        fresh,
                        duration.ToNullable(),
                        when: held.IsNull ? When.NotExists : When.Always))
                    select held.IsNull && !present.IsNull ? present : fresh)
                .Bind(filled => IO.lift(Decoded(filled, codec, (region, key))))));

    private static Fin<TValue> Decoded<TValue>(RedisValue held, StoreCodec<TValue> codec, (string Region, string Key) entry)
        => from found in Cell.Unsealed(held)
           from row in found.ToFin(Fault.Of(DataReason.Corrupt, entry))
           from value in codec.Decode(row.Value)
           select value;

    private IO<RedisValue> Filled(string entry, IO<RedisValue> fill)
        => IO.lift((EnvIO env) => _misses.Swap((HashMap<string, Microsoft.VisualStudio.Threading.AsyncLazy<RedisValue>> held) => held.ContainsKey(entry)
                ? held
                : held.Add(entry, new Microsoft.VisualStudio.Threading.AsyncLazy<RedisValue>(() => fill.RunAsync(env).AsTask(), joinableTaskFactory: null)))[entry])
            .Bind(pending => IO.liftAsync((EnvIO env) => pending.GetValueAsync(env.Token))
                .Ensuring(IO.lift(() => _misses.Swap((HashMap<string, Microsoft.VisualStudio.Threading.AsyncLazy<RedisValue>> held) => held.Find(entry).Exists(current => ReferenceEquals(current, pending)) ? held.Remove(entry) : held))));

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
        => commands switch {
            CommandScope.Transaction open => IO.lift(() => open.Pending.PublishAsync(RedisChannel.Literal(channel), message))
                .Bind(sent => open.Queued.SwapIO(tasks => tasks.Add(sent)))
                .Map(static _ => IO.pure(Option<long>.None)),
            CommandScope.Direct or CommandScope.Batch => Staged(
                IO.lift(() => commands.Target.PublishAsync(RedisChannel.Literal(channel), message)),
                static count => IO.pure(Some(count))),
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
