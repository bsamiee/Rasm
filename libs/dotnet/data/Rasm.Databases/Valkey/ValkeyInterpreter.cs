using System.Collections.Generic;
using System.Data;
using System.Text;
using NodaTime;
using Rasm.Databases.TieredCache;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;
using Rasm.Storage.Watching;
using Rasm.Traversals;
using StackExchange.Redis;

namespace Rasm.Databases.Valkey;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record CommandScope(IDatabaseAsync Target) {
    internal sealed record Direct(IDatabase Database) : CommandScope(Database);

    internal sealed record Batch(IBatch Pending) : CommandScope(Pending) {
        internal Atom<Seq<Task>> Writes { get; } = Atom(Seq<Task>());
    }

    internal sealed record Transaction(ITransaction Pending) : CommandScope(Pending) {
        internal Atom<HashMap<(Keyspace Space, string Key), RedisValue[]>> Cells { get; } = Atom(HashMap<(Keyspace Space, string Key), RedisValue[]>());

        internal Atom<Seq<(ConditionResult Held, Error Moved)>> Guards { get; } = Atom(Seq<(ConditionResult Held, Error Moved)>());

        internal Atom<Seq<Task>> Queued { get; } = Atom(Seq<Task>());

        internal Error Refusal
            => (Pending.WasWatchConflict ? Option<(ConditionResult Held, Error Moved)>.None : Guards.Value.Find(static guard => !guard.Held.WasSatisfied))
                .Map(static guard => guard.Moved)
                .IfNone(static () => Fault.Of(StorageReason.Contended, typeof(ITransaction)));
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ValkeyInterpreter(IO<Instant> now, ValkeyConnection connection, int pageSize, CommandScope commands) : StoreInterpreter(now) {

    // --- [LIFECYCLE]

    private const int PruneBatchLimit = 512;

    internal const StoreCapabilities Supported = StoreCapabilities.WriteTransaction | StoreCapabilities.InteractiveTransaction
        | StoreCapabilities.Batch | StoreCapabilities.Documents | StoreCapabilities.DeleteDocument
        | StoreCapabilities.Values | StoreCapabilities.Watch | StoreCapabilities.ReadyWatch | StoreCapabilities.Publish;

    protected override StoreCapabilities Capabilities => Supported;

    protected override bool AcceptsDocumentBatchMatching => true;

    public override async ValueTask DisposeAsync() {
        await (commands is CommandScope.Direct ? connection.DisposeAsync().ConfigureAwait(false) : ValueTask.CompletedTask.ConfigureAwait(false));
        await base.DisposeAsync().ConfigureAwait(false);
    }

    // --- [SCOPES]

    protected override Fin<Unit> Accepts(Scope scope)
        => Fault.Unless(
            scope switch {
                Scope.Batch => true,
                Scope.WriteTransaction { Isolation: IsolationLevel.ReadCommitted } => true,
                Scope.WriteTransaction or Scope.ReadTransaction => false,
            },
            StorageReason.Unsupported,
            (Engine: typeof(ValkeyInterpreter), Scope: scope));

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => commands is not CommandScope.Direct
            ? IO.fail<TResult>(Fault.Of(StorageReason.Invalid, (Engine: typeof(ValkeyInterpreter), Scope: scope)))
            : scope switch {
                Scope.Batch => connection.RunBatch(batch => plan(new ValkeyInterpreter(Now, connection, pageSize, batch))),
                Scope.WriteTransaction { Isolation: IsolationLevel.ReadCommitted } => Transacted(open => plan(new ValkeyInterpreter(Now, connection, pageSize, open))),
                Scope.WriteTransaction or Scope.ReadTransaction => IO.fail<TResult>(Fault.Of(StorageReason.Unsupported, (Scope: scope, Capabilities))),
            };

    protected override Fin<IO<IO<TResult>>> RunInteractiveTransaction<TResult>(IsolationLevel isolation, Func<StoreInterpreter, IO<TResult>> work)
        => Fault
            .Unless(commands is CommandScope.Direct, StorageReason.Invalid, (Engine: typeof(ValkeyInterpreter), Isolation: isolation))
            .Bind(_ => Fault.Unless(isolation is IsolationLevel.ReadCommitted, StorageReason.Unsupported, (Engine: typeof(ValkeyInterpreter), Isolation: isolation)))
            .Map(_ => Transacted<TResult>(open => work(new ValkeyInterpreter(Now, connection, pageSize, open)).Map(IO.pure))
                .Map(IO.pure));

    private IO<TResult> Transacted<TResult>(Func<CommandScope.Transaction, Fin<IO<IO<TResult>>>> plan)
        => from open in IO.lift(() => new CommandScope.Transaction(connection.Database.CreateTransaction()))
           from read in IO.lift(() => plan(open)).Flatten()
           from committed in IO.liftAsync(() => open.Pending.ExecuteAsync()).MapFail(ValkeyConnection.Faulted)
           from settled in committed
               ? IO.liftAsync(env => Task.WhenAll(open.Queued.Value).WaitAsync(env.Token).ToUnit()).MapFail(ValkeyConnection.Faulted)
               : IO.fail<Unit>(open.Refusal)
           from value in read
           select value;

    private IO<RedisValue[]> Held(CommandScope.Transaction open, Keyspace space, string key, StorageReason moved)
        => open.Cells.ValueIO.Bind(cells => cells.Find((space, key)).Match(Some: IO.pure, None: () => Snapshot(open, space, key, moved)));

    private IO<RedisValue[]> Snapshot(CommandScope.Transaction open, Keyspace space, string key, StorageReason moved) {
        IO<RedisValue[]> read = (space switch {
            Keyspace.Values => IO.liftVAsync(env => connection.Database.Strings.GetAsync(space.Stored(key), cancellationToken: env.Token))
                .Map(static value => (RedisValue[])[value]),
            Keyspace.Documents => IO.liftAsync(env => space.ReadAsync(connection.Database, key, Keyspace.s_document, env.Token)),
        }).MapFail(ValkeyConnection.Faulted);
        return from held in read
               from condition in IO.lift(() => open.Pending.AddCondition(space.Unchanged(key, held)))
               from guarded in open.Guards.SwapIO(guards => guards.Add((condition, Fault.Of(moved, (Space: space.Name, Key: key)))))
               from kept in open.Cells.SwapIO(cells => cells.AddOrUpdate((space, key), held))
               select held;
    }

    // --- [WRITES]

    private IO<IO<Revision>> Put(Keyspace space, string key, TimeSpan? lifetime, Option<Precondition> when, Func<Revision, long, Fin<RedisValue[]>> fields)
        => from at in Now
           let revision = Revision.Next(at)
           from stored in IO.lift(fields(revision, at.ToUnixTimeTicks()))
           from read in Written(space, key, Some((Fields: stored, Lifetime: lifetime)), when)
           select read.Map(_ => revision);

    private IO<IO<bool>> Written(Keyspace space, string key, Option<(RedisValue[] Fields, TimeSpan? Lifetime)> content, Option<Precondition> when)
        => commands switch {
            CommandScope.Transaction open => Queued(open, space, key, content, when).Map(IO.pure),
            CommandScope.Batch batch => Batched(batch, space, key, content, when),
            CommandScope.Direct => space is Keyspace.Documents || when.ForAll(static stated => stated is Precondition.Absent or Precondition.Exists)
                ? MutateDirect(space, key, content, when).Map(IO.pure)
                : Transacted<bool>(open => Queued(open, space, key, content, when).Map(IO.pure)).Map(IO.pure),
        };

    private IO<bool> MutateDirect(Keyspace space, string key, Option<(RedisValue[] Fields, TimeSpan? Lifetime)> content, Option<Precondition> when) {
        (string channel, string publishCommand) = connection.ScriptNotice(space.Name);
        RedisKey[] keys = [space.Stored(key), space.Index];
        RedisValue[] args = space.MutationArgs(channel, publishCommand, key, content, when);
        return IO.liftAsync(async env => Keyspace.ReadMutationCode(
                await connection.EvaluateAsync(Keyspace.MutationSource, keys, args, env.Token).ConfigureAwait(false)))
            .MapFail(ValkeyConnection.Faulted)
            .Bind(code => IO.lift(space.InterpretMutation(code, key)));
    }

    private IO<IO<bool>> Batched(CommandScope.Batch batch, Keyspace space, string key, Option<(RedisValue[] Fields, TimeSpan? Lifetime)> content, Option<Precondition> when) {
        if (space is Keyspace.Values && when.Exists(static guard => guard is Precondition.Matching))
            return IO.fail<IO<bool>>(Fault.Of(StorageReason.Unsupported, (Engine: typeof(ValkeyInterpreter), Space: space.Name, When: when)));

        (string channel, string publishCommand) = connection.ScriptNotice(space.Name);
        RedisKey[] keys = [space.Stored(key), space.Index];
        RedisValue[] args = space.MutationArgs(channel, publishCommand, key, content, when);
        return from resolved in IO.lift(SubmitAsync).MapFail(ValkeyConnection.Faulted)
               from kept in batch.Writes.SwapIO(writes => writes.Add(resolved))
               select IO.liftAsync(env => resolved.WaitAsync(env.Token))
                   .MapFail(ValkeyConnection.Faulted)
                   .Bind(code => IO.lift(space.InterpretMutation(code, key)));

        async Task<long> SubmitAsync()
            => Keyspace.ReadMutationCode(await batch.Pending.Scripts.EvaluateAsync(
                Keyspace.MutationSource, keys, args, CommandFlags.NoScriptCache, CancellationToken.None).ConfigureAwait(false));
    }

    private IO<bool> Queued(CommandScope.Transaction open, Keyspace space, string key, Option<(RedisValue[] Fields, TimeSpan? Lifetime)> content, Option<Precondition> when) {
        ChangeKind kind = content.IsSome ? ChangeKind.Upserted : ChangeKind.Deleted;
        IO<Unit> enqueue =
            from data in IO.lift(() => space.WriteAsync(open.Pending, key, content))
            from index in IO.lift(() => kind is ChangeKind.Upserted
                ? open.Pending.SortedSets.AddAsync(space.Index, key, 0d, cancellationToken: CancellationToken.None).AsTask()
                : open.Pending.SortedSets.RemoveAsync(space.Index, key, cancellationToken: CancellationToken.None).AsTask())
            from notice in IO.lift(() => open.Pending.PubSub.PublishAsync(
                connection.NoticeChannel(space.Name, prefixed: false),
                NoticePayload.Encoded(key, kind),
                cancellationToken: CancellationToken.None).AsTask())
            from queued in open.Queued.SwapIO(tasks => tasks.Add(data).Add(index).Add(notice))
            select unit;
        return from held in when.IsNone && content.IsSome
                   ? IO.pure<RedisValue[]>([RedisValue.Null])
                   : Held(open, space, key, when.Map(static stated => stated switch {
                       Precondition.Absent => StorageReason.Taken,
                       Precondition.Matching => StorageReason.Conflict,
                       Precondition.Exists or Precondition.AtVersion => StorageReason.Contended,
                   }).IfNone(StorageReason.Contended))
               from met in IO.lift(when.Traverse(stated => space.Met(stated, held, key)).As())
               let wrote = content.IsSome || !held[0].IsNull
               from sent in iff(wrote, enqueue, IO.pure(unit))
               from kept in open.Cells.SwapIO(cells => cells.AddOrUpdate((space, key), content.Map(static put => put.Fields).IfNone([RedisValue.Null])))
               select wrote;
    }

    // --- [PAGES]

    private IO<IO<Seq<TRow>>> Paged<TRow>(
        Keyspace space,
        Page page,
        Func<Seq<string>, IO<(Seq<TRow> Live, Seq<RedisValue> Ghosts)>> verify,
        Func<string, RedisValue[], Fin<Option<TRow>>> pendingOf,
        Func<TRow, string> keyOf) {
        Option<byte[]> encoded = page.Prefix.Filter(static text => text.Length > 0).Map(static text => Encoding.UTF8.GetBytes(text));
        RedisValue upper = encoded.Map(static bytes => (RedisValue)(byte[])[.. bytes, byte.MaxValue]).IfNone(RedisValue.Null);
        Exclude stop = upper.IsNull ? Exclude.None : Exclude.Stop;
        Option<byte[]> bound = page.After.Map(static key => Encoding.UTF8.GetBytes(key));
        Option<byte[]> after = bound.Filter(held => encoded.ForAll(bytes => held.AsSpan().SequenceCompareTo(bytes) >= 0));
        RedisValue start = (after || encoded).Map(static bytes => (RedisValue)bytes).IfNone(RedisValue.Null);
        int initialChunk = commands is CommandScope.Transaction
            ? page.Limit.Map(limit => Math.Min(limit, pageSize)).IfNone(pageSize)
            : page.Limit.Map(limit => Math.Min(Math.Max(limit, 16), pageSize)).IfNone(pageSize);
        IO<Seq<TRow>> read =
            from cells in IO.lift(() => commands is CommandScope.Transaction open ? open.Cells.Value : HashMap<(Keyspace Space, string Key), RedisValue[]>())
            from pending in IO.lift(toSeq(cells.AsIterable())
                .Filter(entry => entry.Key.Space == space && !entry.Value[0].IsNull)
                .Traverse(entry => pendingOf(entry.Key.Key, entry.Value))
                .As())
            from live in +Monad.recur(
                (Cursor: start, Exclude: after.IsSome ? Exclude.Start | stop : stop, Found: Seq<TRow>(), Chunk: initialChunk),
                state => NextPage(state, cells))
            let rows = (live + pending.Somes())
                .Map(row => (Row: row, Key: Encoding.UTF8.GetBytes(keyOf(row))))
                .Filter(row => encoded.ForAll(bytes => row.Key.AsSpan().StartsWith(bytes)) && bound.ForAll(bytes => row.Key.AsSpan().SequenceCompareTo(bytes) > 0))
                .OrderBy(static row => row.Key, Comparer<byte[]>.Create(static (left, right) => left.AsSpan().SequenceCompareTo(right)))
                .Select(static row => row.Row)
            select toSeq(page.Limit.Fold(rows, static (found, count) => found.Take(count))).Strict();
        IO<Seq<TRow>> result = read.MapFail(ValkeyConnection.Faulted);
        return commands is CommandScope.Batch ? IO.pure(result) : result.Map(IO.pure);

        IO<Next<(RedisValue Cursor, Exclude Exclude, Seq<TRow> Found, int Chunk), Seq<TRow>>> NextPage(
            (RedisValue Cursor, Exclude Exclude, Seq<TRow> Found, int Chunk) state,
            HashMap<(Keyspace Space, string Key), RedisValue[]> cells)
            => from keys in use(IO.liftVAsync(env => connection.Database.SortedSets.RangeAsync(
                       space.Index,
                       SortedSetRange.ByValue(state.Cursor, upper, state.Exclude),
                       take: state.Chunk,
                       cancellationToken: env.Token)))
                   .Map(static lease => Enumerable.Range(0, lease.Length).Select(i => lease.Span[i].AsRedisValue().ToString()).ToArray())
                   .Bracket()
               let candidates = toSeq(keys).Filter(key => !cells.ContainsKey((space, key))).Strict()
               from rows in candidates.IsEmpty ? IO.pure((Live: Seq<TRow>(), Ghosts: Seq<RedisValue>())) : verify(candidates)
               from pruned in iff(!rows.Ghosts.IsEmpty, Pruned(space, rows.Ghosts), IO.pure(unit))
               let found = state.Found + rows.Live
               let nextChunk = commands is CommandScope.Transaction
                   ? page.Limit.Map(limit => Math.Min(Math.Max(limit - found.Count, 1), pageSize)).IfNone(pageSize)
                   : rows.Live.Count < candidates.Count
                       ? Math.Min(pageSize, Math.Max(state.Chunk * 2, 16))
                       : state.Chunk
               select keys.Length < state.Chunk || page.Limit.Exists(limit => found.Count >= limit)
                   ? Next.Done<(RedisValue Cursor, Exclude Exclude, Seq<TRow> Found, int Chunk), Seq<TRow>>(found)
                   : Next.Loop<(RedisValue Cursor, Exclude Exclude, Seq<TRow> Found, int Chunk), Seq<TRow>>((keys[^1], Exclude.Start | stop, found, nextChunk));
    }

    private IO<Unit> Pruned(Keyspace space, Seq<RedisValue> ghosts) {
        return toSeq(ghosts.AsEnumerable().Chunk(PruneBatchLimit))
            .IterM(chunk => IO.liftVAsync(env => DiscardAsync(chunk, env.Token)));

        async ValueTask<Unit> DiscardAsync(RedisValue[] chunk, CancellationToken token) {
            RedisKey[] keys = [space.Index, .. chunk.Select(ghost => (RedisKey)space.Stored(ghost.ToString()))];
            using RespResult result = await connection.EvaluateAsync(Keyspace.PruneSource, keys, chunk, token).ConfigureAwait(false);
            return unit;
        }
    }

    // --- [VALUES]

    protected override Fin<IO<IO<Option<(EncodedBytes Value, Revision Revision)>>>> GetValue(string keyspace, string key) {
        Keyspace space = new Keyspace.Values(keyspace);
        return commands switch {
            CommandScope.Transaction open => Held(open, space, key, StorageReason.Contended)
                .Bind(static held => IO.lift(Keyspace.Decoded(held[0])))
                .Map(IO.pure),
            CommandScope.Direct or CommandScope.Batch => IO.lift(env => Keyspace.LeasedAsync(
                    commands.Target.Strings.GetLeaseAsync(space.Stored(key), cancellationToken: commands is CommandScope.Direct ? env.Token : default),
                    static held => Keyspace.Decoded(held?.Memory)))
                .MapFail(ValkeyConnection.Faulted)
                .Map(static sent => IO.liftAsync(env => sent.WaitAsync(env.Token)).Bind(static found => IO.lift(found)).MapFail(ValkeyConnection.Faulted)),
        };
    }

    protected override Fin<IO<IO<Revision>>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry) {
        TimeSpan? lifetime = expiry.Map(static span => TimeSpan.FromTicks(Math.Max(TimeSpan.TicksPerMillisecond, CacheTiers.Clamped(span).Ticks))).ToNullable();
        return Put(new Keyspace.Values(keyspace), key, lifetime, when,
            (revision, _) => Keyspace.s_value.Encode((Value: value, Revision: revision)).Map(static encoded => (RedisValue[])[encoded.Bytes]));
    }

    protected override Fin<IO<IO<bool>>> RemoveValue(string keyspace, string key, Option<Precondition> when) => Written(new Keyspace.Values(keyspace), key, None, when);

    protected override Fin<IO<IO<Seq<string>>>> ScanValues(string keyspace, Page page) {
        Keyspace space = new Keyspace.Values(keyspace);
        return Paged(
                space,
                page,
                candidates => commands is CommandScope.Transaction open
                    ? candidates.MapM(key => Held(open, space, key, StorageReason.Contended).Map(fields => (Key: key, Found: !fields[0].IsNull)))
                        .Map(static found => (
                            Live: found.Filter(static row => row.Found).Map(static row => row.Key),
                            Ghosts: found.Filter(static row => !row.Found).Map(static row => (RedisValue)row.Key)))
                    : use(IO.liftVAsync(env => connection.Database.Strings.GetAsync(
                            [.. candidates.Map(key => (RedisKey)space.Stored(key))],
                            cancellationToken: env.Token)))
                        .Map(values => Enumerable.Range(0, candidates.Count)
                            .Aggregate(
                                (Live: Seq<string>(), Ghosts: Seq<RedisValue>()),
                                (held, i) => values.Span[i].AsRedisValue().IsNull
                                    ? (held.Live, held.Ghosts.Add(candidates[i]))
                                    : (held.Live.Add(candidates[i]), held.Ghosts)))
                        .Bracket(),
                static (key, _) => Some(key),
                identity);
    }

    // --- [DOCUMENTS]

    protected override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key) {
        Keyspace space = new Keyspace.Documents(collection);
        return commands switch {
            CommandScope.Transaction open => Held(open, space, key, StorageReason.Contended)
                .Bind(fields => IO.lift(OpenedDocument(key, fields)))
                .Map(IO.pure),
            CommandScope.Direct or CommandScope.Batch => IO
                .lift(env => space.ReadAsync(commands.Target, key, Keyspace.s_document, commands is CommandScope.Direct ? env.Token : default))
                .MapFail(ValkeyConnection.Faulted)
                .Map(sent => IO.liftAsync(env => sent.WaitAsync(env.Token))
                    .Bind(fields => IO.lift(OpenedDocument(key, fields)))
                    .MapFail(ValkeyConnection.Faulted)),
        };
    }

    protected override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => Put(
            new Keyspace.Documents(collection),
            key,
            lifetime: null,
            when,
            (revision, ticks) => (RedisValue[])[
                revision.To(), ticks, content.Bytes.Length, version.Map(static held => (RedisValue)held).IfNone(RedisValue.EmptyString), content.Kind.Key, content.Bytes,
            ]);

    protected override Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when) => Written(new Keyspace.Documents(collection), key, None, when);

    protected override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Page page)
        => Documents(collection, page, Keyspace.s_stamp, static (key, fields) => Opened<Unit>(key, fields, static _ => unit));

    protected override Fin<IO<IO<Seq<Stored<EncodedBytes>>>>> ListDocumentValues(string collection, Page page)
        => Documents(collection, page, Keyspace.s_document, OpenedDocument);

    private IO<IO<Seq<Stored<T>>>> Documents<T>(string collection, Page page, RedisValue[] names, Func<string, RedisValue[], Fin<Option<Stored<T>>>> decode) {
        Keyspace space = new Keyspace.Documents(collection);
        return Paged(space, page,
            candidates => Read(candidates).Bind(rows => IO.lift(rows.Traverse(row => decode(row.Key, row.Fields).Map(found => (row.Key, Found: found))).As()))
                .Map(static rows => (Live: rows.Choose(static row => row.Found), Ghosts: rows.Filter(static row => row.Found.IsNone).Map(static row => (RedisValue)row.Key))),
            decode,
            static row => row.Key);

        IO<Seq<(string Key, RedisValue[] Fields)>> Read(Seq<string> candidates)
            => commands is CommandScope.Transaction open
                ? candidates.MapM(key => Held(open, space, key, StorageReason.Contended).Map(fields => (Key: key, Fields: fields)))
                : from batch in IO.lift(() => connection.Database.CreateBatch())
                  let queued = candidates.Map(key => (Key: key, Reply: space.ReadAsync(batch, key, names, CancellationToken.None))).Strict()
                  from sent in IO.lift(batch.Execute)
                  from rows in queued.MapM(static row => IO.liftAsync(env => row.Reply.WaitAsync(env.Token)).Map(fields => (row.Key, Fields: fields)))
                  select rows;
    }

    private static Fin<Option<Stored<EncodedBytes>>> OpenedDocument(string key, RedisValue[] fields)
        => Opened<EncodedBytes>(
            key,
            fields,
            count => fields is [_, _, _, _, var codec, var content]
                && !content.IsNull && ((ReadOnlyMemory<byte>)content).Length == count
                && (string?)codec is { } name && CodecKind.TryGet(name, out CodecKind? kind)
                ? new EncodedBytes(kind, content)
                : Fault.Of(StorageReason.Corrupt, key));

    private static Fin<Option<Stored<TValue>>> Opened<TValue>(string key, RedisValue[] fields, Func<long, Fin<TValue>> value)
        => fields switch {
            [{ IsNull: true }, ..] when fields.All(static field => field.IsNull) => Option<Stored<TValue>>.None,
            [var revision, var at, var bytes, var version, ..]
                when (string?)revision is { } text
                && at.TryParse(out long ticks)
                && ticks >= Instant.MinValue.ToUnixTimeTicks()
                && ticks <= Instant.MaxValue.ToUnixTimeTicks()
                && bytes.TryParse(out long count)
                && count >= 0
                && !version.IsNull
                && (version.TryParse(out int number) || !version.HasValue)
                => (Keyspace.ParsedRevision(text), value(count))
                .Apply((stamp, held) => Some(new Stored<TValue>(
                    key,
                    held,
                    stamp,
                    Instant.FromUnixTimeTicks(ticks),
                    count,
                    version.HasValue ? Some(number) : None)))
                .As(),
            _ => Fault.Of(StorageReason.Corrupt, (Key: key, Fields: fields.Length)),
        };

    // --- [NOTICES_STREAMS]

    protected override Fin<IO<IO<WatchSubscription>>> OpenWatch(string channel, Option<string> prefix) => connection.OpenWatch(Now, channel, prefix);

    protected override Fin<IO<IO<Option<long>>>> Publish(string channel, string message)
        => commands switch {
            CommandScope.Transaction open => IO.lift(() => open.Pending.PubSub.PublishAsync(
                    connection.NoticeChannel(channel, prefixed: false), NoticePayload.Encoded(message, ChangeKind.Channel), cancellationToken: CancellationToken.None).AsTask())
                .MapFail(ValkeyConnection.Faulted)
                .Bind(sent => open.Queued.SwapIO(tasks => tasks.Add(sent)))
                .Map(static _ => IO.pure(Option<long>.None)),
            CommandScope.Direct or CommandScope.Batch => connection.Publish(commands.Target, channel, message),
        };

    internal Fin<IO<IO<T>>> Stream<T>(string channel, Func<ValkeyConnection, IO<Instant>, IO<T>> run)
        => Fault.Unless(commands is CommandScope.Direct, StorageReason.Unsupported, (Engine: typeof(ValkeyInterpreter), Channel: channel))
            .Map(_ => (connection.RequireStreams() >> run(connection, Now)).Map(IO.pure));
}
