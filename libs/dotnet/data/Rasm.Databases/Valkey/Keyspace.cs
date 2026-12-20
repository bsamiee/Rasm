using Rasm.Storage.Serialization;
using Rasm.Storage.Watching;
using StackExchange.Redis;

namespace Rasm.Databases.Valkey;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record Keyspace {
    internal static readonly RedisValue[] s_stamp = ["revision", "at", "bytes", "version"];
    internal static readonly RedisValue[] s_document = [.. s_stamp, "codec", "content"];

    internal static readonly StoreCodec<(EncodedBytes Value, Revision Revision)> s_value =
        new StoreCodec<(EncodedBytes Value, Revision Revision)>.MsgPack(Shapes: Some<ITypeShapeProvider>(ValkeyValueShapes.GeneratedTypeShapeProvider));

    internal const string MutationSource = """
        local stored, index = KEYS[1], KEYS[2]
        local member, channel, notice, pubCmd, condition, expectedRev, form, expectedType, expiry = unpack(ARGV, 1, 9)
        local storedType = redis.call('TYPE', stored).ok
        local indexType = redis.call('TYPE', index).ok
        local present = storedType ~= 'none'
        if present and storedType ~= expectedType then
            return redis.error_reply('WRONGTYPE storage entry has unexpected type ' .. storedType)
        end
        if indexType ~= 'none' and indexType ~= 'zset' then
            return redis.error_reply('WRONGTYPE storage index must be a sorted set')
        end
        if condition == 'NX' and present then return -1 end
        if condition == 'XX' and not present then return -2 end
        if condition == 'REV' then
            if not present then return -2 end
            local currentRev = redis.call('HGET', stored, 'revision')
            if not currentRev or currentRev == '' then return -4 end
            if currentRev ~= expectedRev then return -3 end
        end

        local removing = form == 'DEL'
        if removing and not present then return 0 end
        local indexCommand = removing and 'ZREM' or 'ZADD'
        local indexArgs = removing and {member} or {0, member}
        local args = form == 'HSET' and {unpack(ARGV, 10)} or removing and {}
            or expiry == '' and {ARGV[10]} or {ARGV[10], 'PX', expiry}
        if not redis.acl_check_cmd(form, stored, unpack(args))
            or not redis.acl_check_cmd(indexCommand, index, unpack(indexArgs))
            or not redis.acl_check_cmd(pubCmd, channel, notice) then
            return redis.error_reply('NOPERM coupled storage mutation')
        end

        redis.call(form, stored, unpack(args))
        local indexed = redis.pcall(indexCommand, index, unpack(indexArgs))
        if type(indexed) == 'table' and indexed.err then return -5 end
        local published = redis.pcall(pubCmd, channel, notice)
        if type(published) == 'table' and published.err then return -7 end
        return 1
        """;

    internal const string PruneSource = """
        local stale = {}
        for i = 1, #ARGV do
            if redis.call('EXISTS', KEYS[i + 1]) == 0 then
                stale[#stale + 1] = ARGV[i]
            end
        end
        if #stale == 0 then return 0 end
        return redis.call('ZREM', KEYS[1], unpack(stale))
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

    internal RedisValue[] MutationArgs(
        string channel,
        string publishCommand,
        string key,
        Option<(RedisValue[] Fields, TimeSpan? Lifetime)> content,
        Option<Precondition> when) {
        (RedisValue condition, RedisValue expectedRev) = when.Match(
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
            -1L => Fault.Of(StorageReason.Taken, (Space: Name, Key: key)),
            -2L => Fault.Of(StorageReason.NotFound, (Space: Name, Key: key)),
            -3L => Fault.Of(StorageReason.Conflict, (Space: Name, Key: key)),
            -4L => Fault.Of(StorageReason.Corrupt, (Space: Name, Key: key, Code: code)),
            -5L or -7L => new StorageFailure(WriteDisposition.Partial, (Space: Name, Key: key, Code: code),
                Fault.Of(StorageReason.Corrupt, (Space: Name, Key: key, Code: code))),
            _ => new StorageFailure(WriteDisposition.Unknown, (Space: Name, Key: key, Code: code), Fault.Of(StorageReason.Corrupt, Name)),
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

    internal static Fin<Revision> ParsedRevision(string text) => Revision.From(text).MapFail(error => Fault.Of(StorageReason.Corrupt, (Stored: typeof(Revision), text), inner: error));

    internal static Fin<Option<(EncodedBytes Value, Revision Revision)>> Decoded(RedisValue held)
        => held.IsNull ? Option<(EncodedBytes Value, Revision Revision)>.None : Decoded(content: (ReadOnlyMemory<byte>)held);

    internal static Fin<Option<(EncodedBytes Value, Revision Revision)>> Decoded(ReadOnlyMemory<byte>? content)
        => content is { } bytes
            ? from row in s_value.Decode(new EncodedBytes(s_value.Kind, bytes))
                  .MapFail(error => Fault.Of(StorageReason.Corrupt, (Stored: typeof(EncodedBytes), bytes.Length), inner: error))
              from valid in Fault.Unless(row is { Value.Kind: not null, Revision: not null }, StorageReason.Corrupt, (Stored: typeof(EncodedBytes), bytes.Length))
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

// --- [COMPOSITION] ---------------------------------------------------------------------

[GenerateShapeFor<(EncodedBytes, Revision)>]
internal sealed partial class ValkeyValueShapes;
