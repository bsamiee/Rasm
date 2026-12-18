using System.Collections.Generic;
using System.Data;
using System.Text;
using NodaTime;
using Rasm.Data.Server.TieredCache;
using Rasm.Traversals;
using StackExchange.Redis;

namespace Rasm.Data.Server.Valkey;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record Keyspace {
    internal static readonly RedisValue[] s_stamp = ["revision", "at", "bytes", "version"];
    internal static readonly RedisValue[] s_document = [.. s_stamp, "codec", "content"];

    internal static readonly StoreCodec<(EncodedBytes Value, Revision Revision)> s_value =
        new StoreCodec<(EncodedBytes Value, Revision Revision)>.MsgPack(Shapes: Some<ITypeShapeProvider>(ValkeyValueShapes.GeneratedTypeShapeProvider));

    private const string Mutation = """
        local stored, index = KEYS[1], KEYS[2]
        local member, channel, notice, condition, form, expiry = unpack(ARGV, 1, 6)
        if condition ~= '' then
            local present = redis.call('EXISTS', stored) == 1
            if present ~= (condition == 'XX') then return 0 end
        end

        local indexType = redis.call('TYPE', index).ok
        if indexType ~= 'none' and indexType ~= 'zset' then
            return redis.error_reply('WRONGTYPE storage index must be a sorted set')
        end
        if not redis.acl_check_cmd('PUBLISH', channel, notice) then
            return redis.error_reply('NOPERM storage notification channel')
        end

        if form == 'DEL' then
            if not redis.acl_check_cmd('ZREM', index, member) then
                return redis.error_reply('NOPERM storage index removal')
            end
            if redis.call('DEL', stored) == 0 then return 0 end
            redis.call('ZREM', index, member)
        else
            if not redis.acl_check_cmd('ZADD', index, 0, member) then
                return redis.error_reply('NOPERM storage index insertion')
            end
            if form == 'HSET' then
                redis.call('HSET', stored, unpack(ARGV, 7))
            elseif expiry == '' then
                redis.call('SET', stored, ARGV[7])
            else
                redis.call('SET', stored, ARGV[7], 'PX', expiry)
            end
            redis.call('ZADD', index, 0, member)
        end
        redis.call('PUBLISH', channel, notice)
        return 1
        """;

    private Keyspace(string name, string family) {
        Name = name;
        Prefix = $"{family}:{{{(name.Length is 0 ? ":" : Uri.EscapeDataString(name))}}}";
        Index = $"idx:{Prefix}";
    }

    internal string Name { get; }

    private string Prefix { get; }

    internal string Index { get; }

    internal string Stored(string key) => $"{Prefix}:{key}";

    internal sealed record Values : Keyspace {
        internal Values(string name) : base(name, "kv") { }
    }

    internal sealed record Documents : Keyspace {
        internal Documents(string name) : base(name, "doc") { }
    }

    internal Task WriteAsync(ITransaction target, string key, Option<(RedisValue[] Fields, TimeSpan? Lifetime)> content)
        => content.Match(
            Some: put => this switch {
                Values => target.Strings.SetAsync(Stored(key), put.Fields[0], put.Lifetime is { } expiry ? new Expiration(expiry) : Expiration.Default,
                    cancellationToken: CancellationToken.None).AsTask(),
                Documents => target.Hashes.SetAsync(Stored(key), [.. s_document.Zip(put.Fields, static (name, value) => new HashEntry(name, value))],
                    cancellationToken: CancellationToken.None).AsTask(),
            },
            None: Task () => target.Keys.DeleteAsync(Stored(key), cancellationToken: CancellationToken.None).AsTask());

    internal async Task<bool> MutateAsync(IBatch target, string channel, string key, Option<(RedisValue[] Fields, TimeSpan? Lifetime)> content,
        Option<Precondition> when) {
        RedisValue condition = when.Map(RedisValue (guard) => guard is Precondition.Absent ? "NX" : "XX").IfNone(RedisValue.EmptyString);
        string notice = NoticePayload.Encoded(key, content.IsSome ? ChangeKind.Upserted : ChangeKind.Deleted);
        RedisValue[] arguments = content.Match<RedisValue[]>(
            Some: put => this switch {
                Values => [key, channel, notice, condition, "SET", put.Lifetime is { } ttl ? (RedisValue)(ttl.Ticks / TimeSpan.TicksPerMillisecond) : RedisValue.EmptyString, put.Fields[0]],
                Documents => [key, channel, notice, condition, "HSET", RedisValue.EmptyString,
                    .. Enumerable.Range(0, s_document.Length * 2).Select(index => index % 2 is 0 ? s_document[index / 2] : put.Fields[index / 2])],
            },
            None: () => [key, channel, notice, condition, "DEL", RedisValue.EmptyString]);
        using RespResult reply = await target.Scripts.EvaluateAsync(Mutation, [Stored(key), Index], arguments, cancellationToken: CancellationToken.None).ConfigureAwait(false);
        return reply.ReadScalar().ReadBoolean();
    }

    internal Condition Unchanged(string key, RedisValue[] held)
        => held[0].IsNull
            ? Condition.KeyNotExists(Stored(key))
            : this switch {
                Values => Condition.StringEqual(Stored(key), held[0]),
                Documents => Condition.HashEqual(Stored(key), s_stamp[0], held[0]),
            };

    private Fin<Option<Revision>> Revised(RedisValue[] held)
        => this switch {
            Values => Decoded(held[0]).Map(static found => found.Map(static row => row.Revision)),
            Documents => Optional((string?)held[0]).Traverse(ParsedRevision).As(),
        };

    internal Fin<Unit> Met(Precondition when, RedisValue[] held, string key) => Revised(held).Bind(revision => when.Met(revision, (Space: Name, Key: key)));

    internal static Fin<Revision> ParsedRevision(string text) => Revision.From(text).MapFail(error => Fault.Of(DataReason.Corrupt, (Stored: typeof(Revision), text), inner: error));

    internal static Fin<Option<(EncodedBytes Value, Revision Revision)>> Decoded(RedisValue held)
        => held.IsNull ? Option<(EncodedBytes Value, Revision Revision)>.None : Decoded(content: (ReadOnlyMemory<byte>)held);

    internal static Fin<Option<(EncodedBytes Value, Revision Revision)>> Decoded(ReadOnlyMemory<byte>? content)
        => content is { } bytes
            ? from row in s_value.Decode(new EncodedBytes(s_value.Kind, bytes))
                  .MapFail(error => Fault.Of(DataReason.Corrupt, (Stored: typeof(EncodedBytes), bytes.Length), inner: error))
              from valid in Fault.Unless(row is { Value.Kind: not null, Revision: not null }, DataReason.Corrupt, (Stored: typeof(EncodedBytes), bytes.Length))
              select Some(row)
            : Option<(EncodedBytes Value, Revision Revision)>.None;

    internal Task<RedisValue[]> ReadAsync(IRespKeyspaceTarget target, string key, RedisValue[] fields, CancellationToken token)
        => LeasedAsync(
            target.Hashes.GetAsync(Stored(key), fields, cancellationToken: token),
            static lease => Enumerable.Range(0, lease.Length).Select(i => lease.Span[i].AsRedisValue()).ToArray());

    internal static async Task<TResult> LeasedAsync<TLease, TResult>(ValueTask<TLease> request, Func<TLease, TResult> read) where TLease : class?, IDisposable? {
        using TLease lease = await request.ConfigureAwait(false);
        return read(lease);
    }
}

internal closed record CommandScope(IDatabaseAsync Target) {
    internal sealed record Direct(IDatabase Database) : CommandScope(Database);

    internal sealed record Batch(IBatch Pending) : CommandScope(Pending) {
        internal Atom<Seq<Task>> Writes { get; } = Atom(Seq<Task>());
    }

    internal sealed record Transaction(ITransaction Pending) : CommandScope(Pending) {
        internal Atom<HashMap<(Keyspace Space, string Key), RedisValue[]>> Cells { get; } = Atom(HashMap<(Keyspace Space, string Key), RedisValue[]>());

        internal Atom<Seq<(ConditionResult Held, Error Moved)>> Guards { get; } = Atom(Seq<(ConditionResult Held, Error Moved)>());

        internal Atom<Seq<Task>> Queued { get; } = Atom(Seq<Task>());

        internal IO<Unit> Guard(Condition condition, Error moved)
            => from held in IO.lift(() => Pending.AddCondition(condition))
               from added in Guards.SwapIO(guards => guards.Add((held, moved)))
               select unit;

        internal Error Refusal
            => (Pending.WasWatchConflict ? Option<(ConditionResult Held, Error Moved)>.None : Guards.Value.Find(static guard => !guard.Held.WasSatisfied))
                .Map(static guard => guard.Moved)
                .IfNone(static () => Fault.Of(DataReason.Contended, typeof(ITransaction)));
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ValkeyInterpreter(IO<Instant> now, ValkeyConnection connection, int pageSize, CommandScope commands) : StoreInterpreter(now) {

    // --- [LIFECYCLE]

    internal const StoreCapabilities Supported = StoreCapabilities.WriteTransaction | StoreCapabilities.InteractiveTransaction
        | StoreCapabilities.Batch | StoreCapabilities.Documents | StoreCapabilities.DeleteDocument
        | StoreCapabilities.Values | StoreCapabilities.Watch | StoreCapabilities.ReadyWatch | StoreCapabilities.Publish;

    protected override StoreCapabilities Capabilities => Supported;

    public override async ValueTask DisposeAsync() {
        await (commands is CommandScope.Direct ? connection.DisposeAsync().ConfigureAwait(false) : ValueTask.CompletedTask.ConfigureAwait(false));
        await base.DisposeAsync().ConfigureAwait(false);
    }

    // --- [SCOPES]

    protected override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => commands is not CommandScope.Direct
            ? IO.fail<TResult>(Fault.Of(DataReason.Invalid, (Engine: typeof(ValkeyInterpreter), Scope: scope)))
            : scope switch {
                Scope.Batch => connection.RunBatch(batch => plan(new ValkeyInterpreter(Now, connection, pageSize, batch))),
                Scope.WriteTransaction { Isolation: IsolationLevel.ReadCommitted } => Transacted(open => plan(new ValkeyInterpreter(Now, connection, pageSize, open))),
                Scope.WriteTransaction or Scope.ReadTransaction => IO.fail<TResult>(Fault.Of(DataReason.Unsupported, (Scope: scope, Capabilities))),
            };

    protected override Fin<IO<IO<TResult>>> RunInteractiveTransaction<TResult>(IsolationLevel isolation, Func<StoreInterpreter, IO<TResult>> work)
        => Fault
            .Unless(commands is CommandScope.Direct, DataReason.Invalid, (Engine: typeof(ValkeyInterpreter), Isolation: isolation))
            .Bind(_ => Fault.Unless(isolation is IsolationLevel.ReadCommitted, DataReason.Unsupported, (Engine: typeof(ValkeyInterpreter), Isolation: isolation)))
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

    private IO<RedisValue[]> Held(CommandScope.Transaction open, Keyspace space, string key, DataReason moved)
        => open.Cells.ValueIO.Bind(cells => cells.Find((space, key)).Match(Some: IO.pure, None: () => Snapshot(open, space, key, moved)));

    private IO<RedisValue[]> Snapshot(CommandScope.Transaction open, Keyspace space, string key, DataReason moved)
        => from held in (space switch {
            Keyspace.Values => IO.liftVAsync(env => connection.Database.Strings.GetAsync(space.Stored(key), cancellationToken: env.Token))
                .Map(static value => (RedisValue[])[value]),
            Keyspace.Documents => IO.liftAsync(env => space.ReadAsync(connection.Database, key, Keyspace.s_document, env.Token)),
        }).MapFail(ValkeyConnection.Faulted)
           from guarded in open.Guard(space.Unchanged(key, held), Fault.Of(moved, (Space: space.Name, Key: key)))
           from kept in open.Cells.SwapIO(cells => cells.AddOrUpdate((space, key), held))
           select held;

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
            CommandScope.Direct => Transacted<bool>(open => (content.IsSome && when.ForAll(static stated => stated is Precondition.Absent or Precondition.Exists)
                    ? Inserted(open, space, key, content, when)
                    : Queued(open, space, key, content, when))
                .Map(IO.pure)).Map(IO.pure),
        };

    private static IO<bool> Inserted(CommandScope.Transaction open, Keyspace space, string key, Option<(RedisValue[] Fields, TimeSpan? Lifetime)> content,
        Option<Precondition> when)
        => from guarded in when.Traverse(stated => stated is Precondition.Absent
                   ? open.Guard(Condition.KeyNotExists(space.Stored(key)), Fault.Of(DataReason.Taken, (Space: space.Name, Key: key)))
                   : open.Guard(Condition.KeyExists(space.Stored(key)), Fault.Of(DataReason.NotFound, (Space: space.Name, Key: key))))
               .As()
           from sent in Enqueued(open, space, key, content)
           select true;

    private IO<bool> Queued(CommandScope.Transaction open, Keyspace space, string key, Option<(RedisValue[] Fields, TimeSpan? Lifetime)> content, Option<Precondition> when)
        => from held in when.IsNone && content.IsSome
               ? IO.pure<RedisValue[]>([RedisValue.Null])
               : Held(open, space, key, when.Map(static stated => stated switch {
                   Precondition.Absent => DataReason.Taken,
                   Precondition.Matching => DataReason.Conflict,
                   Precondition.Exists or Precondition.AtVersion => DataReason.Contended,
               }).IfNone(DataReason.Contended))
           from met in IO.lift(when.Traverse(stated => space.Met(stated, held, key)).As())
           let wrote = content.IsSome || !held[0].IsNull
           from sent in iff(wrote, Enqueued(open, space, key, content), IO.pure(unit))
           from kept in open.Cells.SwapIO(cells => cells.AddOrUpdate((space, key), content.Map(static put => put.Fields).IfNone([RedisValue.Null])))
           select wrote;

    private static IO<Unit> Enqueued(CommandScope.Transaction open, Keyspace space, string key, Option<(RedisValue[] Fields, TimeSpan? Lifetime)> content)
        => from data in IO.lift(() => space.WriteAsync(open.Pending, key, content))
           from indexed in Indexed(open.Pending, space, key, content.IsSome ? ChangeKind.Upserted : ChangeKind.Deleted)
           from queued in open.Queued.SwapIO(tasks => tasks.Add(data).Add(indexed))
           select unit;

    private static IO<Task> Indexed(ITransaction pending, Keyspace space, string key, ChangeKind kind)
        => from index in IO.lift(() => kind is ChangeKind.Upserted
               ? pending.SortedSets.AddAsync(space.Index, key, 0d, cancellationToken: CancellationToken.None).AsTask()
               : pending.SortedSets.RemoveAsync(space.Index, key, cancellationToken: CancellationToken.None).AsTask())
           from notice in IO.lift(() => pending.PubSub.PublishAsync(
               RedisChannel.Literal(space.Name), NoticePayload.Encoded(key, kind), cancellationToken: CancellationToken.None).AsTask())
           select Task.WhenAll(index, notice);

    private IO<IO<bool>> Batched(CommandScope.Batch batch, Keyspace space, string key, Option<(RedisValue[] Fields, TimeSpan? Lifetime)> content,
        Option<Precondition> when) {
        Option<Error> refusal = when.Map(Error (stated) => Fault.Of(stated is Precondition.Absent ? DataReason.Taken : DataReason.NotFound, (Space: space.Name, Key: key)));
        return from sent in IO.lift(() => space.MutateAsync(batch.Pending, connection.WireChannel(space.Name), key, content, when))
               from kept in batch.Writes.SwapIO(writes => writes.Add(sent))
               select from wrote in IO.liftAsync(env => sent.WaitAsync(env.Token)).MapFail(ValkeyConnection.Faulted)
                      from met in refusal.Filter(_ => !wrote).Traverse(static moved => IO.fail<Unit>(moved)).As()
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
        int chunk = page.Limit.Map(limit => Math.Min(limit, pageSize)).IfNone(pageSize);
        IO<Seq<TRow>> read =
            from cells in IO.lift(() => commands is CommandScope.Transaction open ? open.Cells.Value : HashMap<(Keyspace Space, string Key), RedisValue[]>())
            from pending in IO.lift(toSeq(cells.AsIterable())
                .Filter(entry => entry.Key.Space == space && !entry.Value[0].IsNull)
                .Traverse(entry => pendingOf(entry.Key.Key, entry.Value))
                .As())
            from live in +Monad.recur(
                (Cursor: start, Exclude: after.IsSome ? Exclude.Start | stop : stop, Found: Seq<TRow>()),
                state => NextPage(state, cells))
            let rows = (live + pending.Somes())
                .Map(row => (Row: row, Key: Encoding.UTF8.GetBytes(keyOf(row))))
                .Filter(row => encoded.ForAll(bytes => row.Key.AsSpan().StartsWith(bytes)) && bound.ForAll(bytes => row.Key.AsSpan().SequenceCompareTo(bytes) > 0))
                .OrderBy(static row => row.Key, Comparer<byte[]>.Create(static (left, right) => left.AsSpan().SequenceCompareTo(right)))
                .Select(static row => row.Row)
            select toSeq(page.Limit.Fold(rows, static (found, count) => found.Take(count))).Strict();
        IO<Seq<TRow>> result = read.MapFail(ValkeyConnection.Faulted);
        return commands is CommandScope.Batch ? IO.pure(result) : result.Map(IO.pure);

        IO<Next<(RedisValue Cursor, Exclude Exclude, Seq<TRow> Found), Seq<TRow>>> NextPage(
            (RedisValue Cursor, Exclude Exclude, Seq<TRow> Found) state,
            HashMap<(Keyspace Space, string Key), RedisValue[]> cells)
            => from keys in use(IO.liftVAsync(env => connection.Database.SortedSets.RangeAsync(
                       space.Index,
                       SortedSetRange.ByValue(state.Cursor, upper, state.Exclude),
                       take: chunk,
                       cancellationToken: env.Token)))
                   .Map(static lease => Enumerable.Range(0, lease.Length).Select(i => lease.Span[i].AsRedisValue().ToString()).ToArray())
                   .Bracket()
               let candidates = toSeq(keys).Filter(key => !cells.ContainsKey((space, key))).Strict()
               from rows in candidates.IsEmpty ? IO.pure((Live: Seq<TRow>(), Ghosts: Seq<RedisValue>())) : verify(candidates)
               from pruned in iff(!rows.Ghosts.IsEmpty, Pruned(space, rows.Ghosts), IO.pure(unit))
               let found = state.Found + rows.Live
               select keys.Length < chunk || page.Limit.Exists(limit => found.Count >= limit)
                   ? Next.Done<(RedisValue Cursor, Exclude Exclude, Seq<TRow> Found), Seq<TRow>>(found)
                   : Next.Loop<(RedisValue Cursor, Exclude Exclude, Seq<TRow> Found), Seq<TRow>>((keys[^1], Exclude.Start | stop, found));
    }

    private IO<Unit> Pruned(Keyspace space, Seq<RedisValue> ghosts)
        => from pending in IO.lift(() => connection.Database.CreateTransaction())
           from guards in IO.lift(() => ghosts.Iter(key => ignore(pending.AddCondition(Condition.KeyNotExists(space.Stored(key.ToString()))))))
           from removed in IO.lift(() => pending.SortedSets.RemoveAsync(space.Index, [.. ghosts], cancellationToken: CancellationToken.None).AsTask())
           from committed in IO.liftAsync(() => pending.ExecuteAsync())
           from observed in iff(committed, IO.liftAsync(removed.ToUnit), IO.pure(unit))
           select unit;

    // --- [VALUES]

    protected override Fin<IO<IO<Option<(EncodedBytes Value, Revision Revision)>>>> GetValue(string keyspace, string key) {
        Keyspace space = new Keyspace.Values(keyspace);
        return commands switch {
            CommandScope.Transaction open => Held(open, space, key, DataReason.Contended)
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
                    ? candidates.MapM(key => Held(open, space, key, DataReason.Contended).Map(fields => (Key: key, Found: !fields[0].IsNull)))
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
            CommandScope.Transaction open => Held(open, space, key, DataReason.Contended)
                .Bind(fields => IO.lift(OpenedDocument(collection, key, fields)))
                .Map(IO.pure),
            CommandScope.Direct or CommandScope.Batch => IO
                .lift(env => space.ReadAsync(commands.Target, key, Keyspace.s_document, commands is CommandScope.Direct ? env.Token : default))
                .MapFail(ValkeyConnection.Faulted)
                .Map(sent => IO.liftAsync(env => sent.WaitAsync(env.Token))
                    .Bind(fields => IO.lift(OpenedDocument(collection, key, fields)))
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

    protected override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Page page) {
        Keyspace space = new Keyspace.Documents(collection);
        IO<(string Key, RedisValue[] Fields)> Read(string key, CommandScope.Transaction open) => Held(open, space, key, DataReason.Contended).Map(fields => (Key: key, Fields: fields));

        static IO<(string Key, RedisValue[] Fields)> Received((string Key, Task<RedisValue[]> Read) row) => IO.liftAsync(env => row.Read.WaitAsync(env.Token)).Map(fields => (row.Key, Fields: fields));

        IO<(Seq<Stored<Unit>> Live, Seq<RedisValue> Ghosts)> Listed(Seq<string> candidates)
            => commands is CommandScope.Transaction open
                ? candidates.MapM(key => Read(key, open)).Bind(static rows => IO.lift(DocumentsOf(rows)))
                : from batch in IO.lift(() => connection.Database.CreateBatch())
                  let queued = candidates.Map(key => (Key: key, Read: space.ReadAsync(batch, key, Keyspace.s_stamp, CancellationToken.None))).Strict()
                  from sent in IO.lift(batch.Execute)
                  from rows in queued.Traverse(Received).As()
                  from listed in IO.lift(DocumentsOf(rows))
                  select listed;

        return Paged(
                space,
                page,
                Listed,
                static (key, fields) => Opened<Unit>(key, fields, static _ => unit),
                static row => row.Key);
    }

    private static Fin<(Seq<Stored<Unit>> Live, Seq<RedisValue> Ghosts)> DocumentsOf(Seq<(string Key, RedisValue[] Fields)> rows) {
        static Fin<(string Key, Option<Stored<Unit>> Row)> Parsed((string Key, RedisValue[] Fields) row) => Opened<Unit>(row.Key, row.Fields, static _ => unit).Map(held => (row.Key, Row: held));

        return rows.Traverse(Parsed)
            .As()
            .Map(static parsed => (
                parsed.Choose(static entry => entry.Row),
                parsed.Filter(static entry => entry.Row.IsNone).Map(static entry => (RedisValue)entry.Key)));
    }

    private static Fin<Option<Stored<EncodedBytes>>> OpenedDocument(string collection, string key, RedisValue[] fields)
        => Opened<EncodedBytes>(
            key,
            fields,
            count => fields is [_, _, _, _, var codec, var content]
                && !content.IsNull && ((ReadOnlyMemory<byte>)content).Length == count
                && (string?)codec is { } name && CodecKind.TryGet(name, out CodecKind? kind)
                ? new EncodedBytes(kind, content)
                : Fault.Of(DataReason.Corrupt, (Collection: collection, Key: key)));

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
            _ => Fault.Of(DataReason.Corrupt, (Key: key, Fields: fields.Length)),
        };

    // --- [NOTICES]

    protected override Fin<IO<IO<WatchSubscription>>> OpenWatch(string channel, Option<string> prefix) => connection.OpenWatch(Now, channel, prefix);

    protected override Fin<IO<IO<Option<long>>>> Publish(string channel, string message)
        => commands switch {
            CommandScope.Transaction open => IO.lift(() => open.Pending.PubSub.PublishAsync(
                    RedisChannel.Literal(channel), NoticePayload.Encoded(message, ChangeKind.Channel), cancellationToken: CancellationToken.None).AsTask())
                .MapFail(ValkeyConnection.Faulted)
                .Bind(sent => open.Queued.SwapIO(tasks => tasks.Add(sent)))
                .Map(static _ => IO.pure(Option<long>.None)),
            CommandScope.Direct or CommandScope.Batch => ValkeyConnection.Publish(commands.Target, channel, message),
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[GenerateShapeFor<(EncodedBytes, Revision)>]
internal sealed partial class ValkeyValueShapes;
