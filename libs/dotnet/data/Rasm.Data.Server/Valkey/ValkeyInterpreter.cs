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

    internal const string MutationSource = """
        if #KEYS ~= 2 or #ARGV < 9 then
            return redis.error_reply('ERR invalid mutation script arguments')
        end
        local stored, index = KEYS[1], KEYS[2]
        local member, channel, notice, pubCmd, condition, expectedRev, form, expectedType, expiry = unpack(ARGV, 1, 9)

        if pubCmd ~= 'PUBLISH' and pubCmd ~= 'SPUBLISH' then
            return redis.error_reply('ERR invalid mutation publish command')
        end
        if condition ~= '' and condition ~= 'NX' and condition ~= 'XX' and condition ~= 'REV' then
            return redis.error_reply('ERR invalid mutation condition')
        end
        if form ~= 'SET' and form ~= 'HSET' and form ~= 'DEL' then
            return redis.error_reply('ERR invalid mutation form')
        end
        if expectedType ~= 'string' and expectedType ~= 'hash' then
            return redis.error_reply('ERR invalid mutation expected type')
        end
        if condition == 'REV' and (expectedType ~= 'hash' or expectedRev == '') then
            return redis.error_reply('ERR invalid mutation revision condition')
        end
        if form == 'SET' and #ARGV ~= 10 then
            return redis.error_reply('ERR invalid mutation value arguments')
        end
        if form == 'HSET' and (#ARGV < 11 or (#ARGV - 9) % 2 ~= 0) then
            return redis.error_reply('ERR invalid mutation hash arguments')
        end
        if expiry ~= '' then
            local ttl = tonumber(expiry)
            if ttl == nil or ttl < 1 then
                return redis.error_reply('ERR invalid mutation expiry')
            end
        end

        local storedType = redis.call('TYPE', stored).ok
        if storedType ~= 'none' and storedType ~= expectedType then
            return redis.error_reply('WRONGTYPE storage entry has unexpected type ' .. storedType)
        end
        local indexType = redis.call('TYPE', index).ok
        if indexType ~= 'none' and indexType ~= 'zset' then
            return redis.error_reply('WRONGTYPE storage index must be a sorted set')
        end

        local present = storedType ~= 'none'
        if condition == 'NX' then
            if present then return -1 end
        elseif condition == 'XX' then
            if not present then return -2 end
        elseif condition == 'REV' then
            if not present then return -2 end
            local currentRev = redis.call('HGET', stored, 'revision')
            if not currentRev or currentRev == '' then return -4 end
            if currentRev ~= expectedRev then return -3 end
        elseif form == 'DEL' and not present then
            return 0
        end

        if not redis.acl_check_cmd(pubCmd, channel, notice) then
            return redis.error_reply('NOPERM storage notification channel')
        end

        if form == 'DEL' then
            if not redis.acl_check_cmd('DEL', stored) then
                return redis.error_reply('NOPERM storage entry deletion')
            end
            if not redis.acl_check_cmd('ZREM', index, member) then
                return redis.error_reply('NOPERM storage index removal')
            end
            if redis.call('DEL', stored) == 0 then return 0 end
            local removed = redis.pcall('ZREM', index, member)
            if type(removed) == 'table' and removed.err then
                return redis.error_reply('ERR partial mutation after DEL at ZREM: ' .. removed.err)
            end
        else
            if form == 'HSET' then
                if not redis.acl_check_cmd('HSET', stored, unpack(ARGV, 10)) then
                    return redis.error_reply('NOPERM storage document write')
                end
            elseif expiry == '' then
                if not redis.acl_check_cmd('SET', stored, ARGV[10]) then
                    return redis.error_reply('NOPERM storage value write')
                end
            else
                if not redis.acl_check_cmd('SET', stored, ARGV[10], 'PX', expiry) then
                    return redis.error_reply('NOPERM storage value write')
                end
            end
            if not redis.acl_check_cmd('ZADD', index, 0, member) then
                return redis.error_reply('NOPERM storage index insertion')
            end
            if form == 'HSET' then
                redis.call('HSET', stored, unpack(ARGV, 10))
            elseif expiry == '' then
                redis.call('SET', stored, ARGV[10])
            else
                redis.call('SET', stored, ARGV[10], 'PX', expiry)
            end
            local indexed = redis.pcall('ZADD', index, 0, member)
            if type(indexed) == 'table' and indexed.err then
                return redis.error_reply('ERR partial mutation after ' .. form .. ' at ZADD: ' .. indexed.err)
            end
        end

        local published = redis.pcall(pubCmd, channel, notice)
        if type(published) == 'table' and published.err then
            return redis.error_reply('ERR partial mutation after index at ' .. pubCmd .. ': ' .. published.err)
        end
        return 1
        """;

    internal const string PruneSource = """
        if #KEYS ~= #ARGV + 1 or #ARGV == 0 then
            return redis.error_reply('ERR invalid prune script arguments')
        end
        local index = KEYS[1]
        local indexType = redis.call('TYPE', index).ok
        if indexType == 'none' then return 0 end
        if indexType ~= 'zset' then
            return redis.error_reply('WRONGTYPE storage index must be a sorted set')
        end
        local stale = {}
        for i = 1, #ARGV do
            if redis.call('EXISTS', KEYS[i + 1]) == 0 then
                stale[#stale + 1] = ARGV[i]
            end
        end
        if #stale == 0 then return 0 end
        if not redis.acl_check_cmd('ZREM', index, unpack(stale)) then
            return redis.error_reply('NOPERM storage index removal')
        end
        return redis.call('ZREM', index, unpack(stale))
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

    internal static string StreamKey(string channel) => $"stream:{{{Uri.EscapeDataString(channel)}}}";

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

    internal RedisValue[] MutationArgs(
        string channel,
        string publishCommand,
        string key,
        Option<(RedisValue[] Fields, TimeSpan? Lifetime)> content,
        Option<Precondition> when) {
        (RedisValue condition, RedisValue expectedRev) = when.Match<(RedisValue, RedisValue)>(
            Some: static guard => guard switch {
                Precondition.Absent => ("NX", RedisValue.EmptyString),
                Precondition.Exists => ("XX", RedisValue.EmptyString),
                Precondition.Matching { Revision: var revision } => ("REV", revision.To()),
                Precondition.AtVersion => ("INVALID", RedisValue.EmptyString),
            },
            None: static () => (RedisValue.EmptyString, RedisValue.EmptyString));
        RedisValue expectedType = this is Values ? "string" : "hash";
        string notice = NoticePayload.Encoded(key, content.IsSome ? ChangeKind.Upserted : ChangeKind.Deleted);
        return content.Match<RedisValue[]>(
            Some: put => this switch {
                Values => [
                    key, channel, notice, publishCommand, condition, expectedRev, "SET", expectedType,
                    put.Lifetime is { } ttl ? (RedisValue)(ttl.Ticks / TimeSpan.TicksPerMillisecond) : RedisValue.EmptyString,
                    put.Fields[0],
                ],
                Documents => [
                    key, channel, notice, publishCommand, condition, expectedRev, "HSET", expectedType, RedisValue.EmptyString,
                    .. Enumerable.Range(0, s_document.Length * 2).Select(index => index % 2 is 0 ? s_document[index / 2] : put.Fields[index / 2]),
                ],
            },
            None: () => [key, channel, notice, publishCommand, condition, expectedRev, "DEL", expectedType, RedisValue.EmptyString]);
    }

    internal static long ReadMutationCode(RespResult reply) {
        using (reply)
            return reply.ReadScalar().ReadInt64();
    }

    internal Fin<bool> InterpretMutation(long code, string key)
        => code switch {
            1L => true,
            0L => false,
            -1L => Fault.Of(DataReason.Taken, (Space: Name, Key: key)),
            -2L => Fault.Of(DataReason.NotFound, (Space: Name, Key: key)),
            -3L => Fault.Of(DataReason.Conflict, (Space: Name, Key: key)),
            -4L => Fault.Of(DataReason.Corrupt, (Space: Name, Key: key)),
            _ => Fault.Of(DataReason.Corrupt, (Space: Name, Key: key, Code: code)),
        };

    internal Condition Unchanged(string key, RedisValue[] held)
        => held[0].IsNull
            ? Condition.KeyNotExists(Stored(key))
            : this switch {
                Values => Condition.StringEqual(Stored(key), held[0]),
                Documents => Condition.HashEqual(Stored(key), s_stamp[0], held[0]),
            };

    internal Fin<Unit> Met(Precondition when, RedisValue[] held, string key)
        => (this switch {
                Values => Decoded(held[0]).Map(static found => found.Map(static row => row.Revision)),
                Documents => Optional((string?)held[0]).Traverse(ParsedRevision).As(),
            })
            .Bind(revision => when.Met(revision, (Space: Name, Key: key)));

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

        internal Error Refusal
            => (Pending.WasWatchConflict ? Option<(ConditionResult Held, Error Moved)>.None : Guards.Value.Find(static guard => !guard.Held.WasSatisfied))
                .Map(static guard => guard.Moved)
                .IfNone(static () => Fault.Of(DataReason.Contended, typeof(ITransaction)));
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
            DataReason.Unsupported,
            (Engine: typeof(ValkeyInterpreter), Scope: scope));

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

    private IO<RedisValue[]> Snapshot(CommandScope.Transaction open, Keyspace space, string key, DataReason moved) {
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
                await connection.MutationScript.EvaluateDirectAsync(connection, keys, args, env.Token).ConfigureAwait(false)))
            .MapFail(ValkeyConnection.Faulted)
            .Bind(code => IO.lift(space.InterpretMutation(code, key)));
    }

    private IO<IO<bool>> Batched(CommandScope.Batch batch, Keyspace space, string key, Option<(RedisValue[] Fields, TimeSpan? Lifetime)> content, Option<Precondition> when) {
        if (space is Keyspace.Values && when.Exists(static guard => guard is Precondition.Matching))
            return IO.fail<IO<bool>>(Fault.Of(DataReason.Unsupported, (Engine: typeof(ValkeyInterpreter), Space: space.Name, When: when)));

        (string channel, string publishCommand) = connection.ScriptNotice(space.Name);
        RedisKey[] keys = [space.Stored(key), space.Index];
        RedisValue[] args = space.MutationArgs(channel, publishCommand, key, content, when);
        return from resolved in IO.liftAsync(async env => {
                   Task<RespResult> raw = await connection.MutationScript.QueueBatchAsync(connection, batch.Pending, keys, args, env.Token).ConfigureAwait(false);
                   return ResolveAsync(raw);
               }).MapFail(ValkeyConnection.Faulted)
               from kept in batch.Writes.SwapIO(writes => writes.Add(resolved))
               select IO.liftAsync(env => resolved.WaitAsync(env.Token))
                   .MapFail(ValkeyConnection.Faulted)
                   .Bind(code => IO.lift(space.InterpretMutation(code, key)));

        async Task<long> ResolveAsync(Task<RespResult> raw)
            => Keyspace.ReadMutationCode(await connection.MutationScript.ResolveBatchAsync(connection, raw, keys, args, CancellationToken.None).ConfigureAwait(false));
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
                       Precondition.Absent => DataReason.Taken,
                       Precondition.Matching => DataReason.Conflict,
                       Precondition.Exists or Precondition.AtVersion => DataReason.Contended,
                   }).IfNone(DataReason.Contended))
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

    private IO<Unit> Pruned(Keyspace space, Seq<RedisValue> ghosts)
        => IO.liftAsync(async env => {
            for (int offset = 0; offset < ghosts.Count; offset += PruneBatchLimit) {
                int count = Math.Min(PruneBatchLimit, ghosts.Count - offset);
                RedisKey[] keys = new RedisKey[count + 1];
                RedisValue[] args = new RedisValue[count];
                keys[0] = space.Index;
                for (int i = 0; i < count; i++) {
                    RedisValue ghost = ghosts[offset + i];
                    args[i] = ghost;
                    keys[i + 1] = space.Stored(ghost.ToString());
                }

                using RespResult _ = await connection.PruneScript.EvaluateDirectAsync(connection, keys, args, env.Token).ConfigureAwait(false);
            }

            return unit;
        });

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
        => Documents<Unit>(collection, page, Keyspace.s_stamp, static (key, fields) => Opened<Unit>(key, fields, static _ => unit));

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
                ? candidates.MapM(key => Held(open, space, key, DataReason.Contended).Map(fields => (Key: key, Fields: fields)))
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
                : Fault.Of(DataReason.Corrupt, key));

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

    // --- [NOTICES & STREAMS]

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

    internal Fin<IO<IO<StreamCursor>>> AppendStream(
        string channel,
        string key,
        ChangeKind kind,
        Option<string> data,
        Option<long> maxLength,
        bool approximate) {
        if (commands is not CommandScope.Direct)
            return Fault.Of(DataReason.Unsupported, (Engine: typeof(ValkeyInterpreter), Channel: channel));

        string streamKey = Keyspace.StreamKey(channel);
        return (
                from supported in connection.RequireStreams()
                from at in Now
                from id in IO.liftVAsync(env => {
                    NameValueEntry[] fields = data.Match<NameValueEntry[]>(
                        Some: payload => [
                            new("key", key),
                            new("kind", (int)kind),
                            new("at", at.ToUnixTimeTicks()),
                            new("data", payload),
                        ],
                        None: () => [
                            new("key", key),
                            new("kind", (int)kind),
                            new("at", at.ToUnixTimeTicks()),
                        ]);
                    StreamAddOptions options = new() {
                        MaxLength = maxLength.ToNullable(),
                        Approximate = approximate,
                    };
                    return connection.Database.Streams.AddAsync(streamKey, fields, in options, cancellationToken: env.Token);
                }).MapFail(ValkeyConnection.Faulted)
                select new StreamCursor(id.ToString(), Some(connection.ConnectionEpoch)))
            .Map(IO.pure);
    }

    internal Fin<IO<IO<StreamNoticeBatch>>> ReadStream(string channel, Option<StreamCursor> after, int limit) {
        if (commands is not CommandScope.Direct)
            return Fault.Of(DataReason.Unsupported, (Engine: typeof(ValkeyInterpreter), Channel: channel));

        string streamKey = Keyspace.StreamKey(channel);
        return (
                from supported in connection.RequireStreams()
                from batch in IO.liftAsync<Fin<StreamNoticeBatch>>(async env => {
                    long epoch = connection.ConnectionEpoch;
                    StreamInfo? info;
                    try {
                        info = await connection.Database.Streams.InfoAsync(streamKey, cancellationToken: env.Token).ConfigureAwait(false);
                    } catch (RedisServerException thrown) when (thrown.Message.Contains("no such key", StringComparison.OrdinalIgnoreCase)) {
                        info = null;
                    }

                    if (info is not { } heldInfo) {
                        Option<StreamGapKind> missingGap = after.Filter(static cursor => !IsOrigin(cursor.Id)).Map(static _ => StreamGapKind.Trimmed);
                        return new StreamNoticeBatch(Seq<StreamNotice>(), after, missingGap);
                    }

                    Option<StreamGapKind> gap = DetectStreamGap(after, heldInfo, epoch);
                    RedisValue position = after.Map(static cursor => (RedisValue)cursor.Id).IfNone((RedisValue)"0-0");
                    using Streams.RespReadReply reply = await connection.Database.Streams.ReadAsync(streamKey, position, count: limit, cancellationToken: env.Token).ConfigureAwait(false);
                    StreamEntry[] entries = reply.ToArray();
                    return toSeq(entries)
                        .Traverse(entry => DecodeStreamNotice(channel, entry, epoch))
                        .As()
                        .Map(notices => {
                            Option<StreamCursor> next = notices.IsEmpty
                                ? (gap.IsSome && !heldInfo.LastGeneratedId.IsNullOrEmpty
                                    ? Some(new StreamCursor(heldInfo.LastGeneratedId.ToString(), Some(epoch)))
                                    : after)
                                : Some(notices[^1].Cursor);
                            return new StreamNoticeBatch(notices, next, gap);
                        });
                }).MapFail(ValkeyConnection.Faulted).Bind(IO.lift)
                select batch)
            .Map(IO.pure);
    }

    private static bool IsOrigin(string id) => StreamCursor.TryParseId(id, out long ms, out long seq) && ms is 0L && seq is 0L;

    private static Option<StreamGapKind> DetectStreamGap(Option<StreamCursor> after, StreamInfo info, long currentEpoch) {
        if (after.IsNone)
            return None;
        return after.Bind(cursor => {
            if (IsOrigin(cursor.Id))
                return cursor.ConnectionEpoch.Exists(epoch => epoch != currentEpoch) ? Some(StreamGapKind.Disconnected) : None;

            bool trimmed = false;
            if (!info.RecordedFirstEntryId.IsNullOrEmpty && CompareStreamId(cursor.Id, info.RecordedFirstEntryId.ToString()) < 0 && info.EntriesAdded > info.Length)
                trimmed = true;
            else if (!info.FirstEntry.IsNull && CompareStreamId(cursor.Id, info.FirstEntry.Id.ToString()) < 0 && info.EntriesAdded > info.Length)
                trimmed = true;
            else if (info.Length is 0 && !info.MaxDeletedEntryId.IsNullOrEmpty && CompareStreamId(cursor.Id, info.MaxDeletedEntryId.ToString()) < 0)
                trimmed = true;

            if (trimmed)
                return Some(StreamGapKind.Trimmed);
            return cursor.ConnectionEpoch.Exists(epoch => epoch != currentEpoch) ? Some(StreamGapKind.Disconnected) : None;
        });
    }

    private static int CompareStreamId(string left, string right) {
        if (!StreamCursor.TryParseId(left, out long leftMs, out long leftSeq) || !StreamCursor.TryParseId(right, out long rightMs, out long rightSeq))
            return string.CompareOrdinal(left, right);
        int cmp = leftMs.CompareTo(rightMs);
        return cmp is not 0 ? cmp : leftSeq.CompareTo(rightSeq);
    }

    private static Fin<StreamNotice> DecodeStreamNotice(string channel, StreamEntry entry, long epoch) {
        if (entry.IsNull || entry.Id.IsNullOrEmpty)
            return Fault.Of(DataReason.Corrupt, (Channel: channel, Entry: entry.Id.ToString()));
        RedisValue key = entry["key"];
        RedisValue kindValue = entry["kind"];
        RedisValue atValue = entry["at"];
        RedisValue dataValue = entry["data"];
        if (key.IsNull
            || !kindValue.TryParse(out int kindNumber)
            || !Enum.IsDefined((ChangeKind)kindNumber)
            || !atValue.TryParse(out long ticks)
            || ticks < Instant.MinValue.ToUnixTimeTicks()
            || ticks > Instant.MaxValue.ToUnixTimeTicks())
            return Fault.Of(DataReason.Corrupt, (Channel: channel, Entry: entry.Id.ToString()));
        return new StreamNotice(
            new StreamCursor(entry.Id.ToString(), Some(epoch)),
            key.ToString(),
            (ChangeKind)kindNumber,
            dataValue.IsNull ? None : Some(dataValue.ToString()),
            Instant.FromUnixTimeTicks(ticks));
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[GenerateShapeFor<(EncodedBytes, Revision)>]
internal sealed partial class ValkeyValueShapes;
