using System.Globalization;
using NodaTime;
using Rasm.Storage.Watching;
using StackExchange.Redis;
using StackExchange.Redis.Availability;

namespace Rasm.Databases.Valkey;

// --- [MODELS] --------------------------------------------------------------------------

public enum StreamGapKind {
    Trimmed,
    Disconnected,
}

public sealed record StreamCursor(string Id, Option<long> ConnectionEpoch = default) {
    public static StreamCursor Start { get; } = new("0-0");

    public Fin<StreamCursor> Validated() => Fault.Unless(Position(Id).IsSome, StorageReason.Invalid, this).Map(_ => this);

    internal static Option<(ulong Milliseconds, ulong Sequence)> Position(string text)
        => text switch {
            "0" => Some((0UL, 0UL)),
            _ when text.IndexOf('-', StringComparison.Ordinal) is > 0 and var dash
                && ulong.TryParse(text.AsSpan(0, dash), NumberStyles.None, CultureInfo.InvariantCulture, out ulong milliseconds)
                && ulong.TryParse(text.AsSpan(dash + 1), NumberStyles.None, CultureInfo.InvariantCulture, out ulong sequence)
                => Some((milliseconds, sequence)),
            _ => None,
        };
}

public sealed record StreamNotice(StreamCursor Cursor, string Key, ChangeKind Kind, Option<string> Data, Instant At);

public sealed record StreamNoticeBatch(Seq<StreamNotice> Notices, Option<StreamCursor> Next, Option<StreamGapKind> Gap);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ValkeyStreams {
    public static Operation<StreamCursor> Append(
        string channel,
        string key,
        ChangeKind kind,
        Option<string> data = default,
        Option<long> maxLength = default,
        bool approximate = true)
        => Operation.For<ValkeyInterpreter, StreamCursor>(
            Replay.Once,
            (engine, scope) => (
                    Fault.Unless(scope.IsNone, StorageReason.Unsupported, (Channel: channel, Scope: scope)),
                    Fault.Unless(
                        !string.IsNullOrWhiteSpace(channel) && Enum.IsDefined(kind) && maxLength.ForAll(static limit => limit >= 1L),
                        StorageReason.Invalid,
                        (Channel: channel, Kind: kind, MaxLength: maxLength)))
                .Apply(static (_, _) => unit)
                .As()
                .Bind(_ => engine.Stream(channel, (connection, now) => Appended(connection, now, channel, key, kind, data, maxLength, approximate))));

    public static Operation<StreamNoticeBatch> Read(string channel, Option<StreamCursor> after = default, int limit = 256)
        => Operation.For<ValkeyInterpreter, StreamNoticeBatch>(
            Replay.Idempotent,
            (engine, scope) => (
                    Fault.Unless(scope.IsNone, StorageReason.Unsupported, (Channel: channel, Scope: scope)),
                    Fault.Unless(!string.IsNullOrWhiteSpace(channel) && limit >= 1, StorageReason.Invalid, (Channel: channel, Limit: limit)),
                    after.Traverse(static cursor => cursor.Validated()).As())
                .Apply(static (_, _, _) => unit)
                .As()
                .Bind(_ => engine.Stream(channel, (connection, _) => Read(connection, channel, after, limit))));

    private static IO<StreamCursor> Appended(ValkeyConnection connection, IO<Instant> now, string channel, string key,
        ChangeKind kind, Option<string> data, Option<long> maxLength, bool approximate)
        => from at in now
           from id in IO.liftVAsync(env => {
               ReadOnlySpan<NameValueEntry> fields = [
                   new("key", key), new("kind", (int)kind), new("at", at.ToUnixTimeTicks()),
                   .. data.Map(static payload => new NameValueEntry("data", payload)).ToSeq(),
               ];
               StreamAddOptions options = new() { MaxLength = maxLength.ToNullable(), Approximate = approximate };
               return connection.Database.Streams.AddAsync(Keyspace.StreamKey(channel), fields, in options, cancellationToken: env.Token);
           }).MapFail(ValkeyConnection.Faulted)
           select new StreamCursor(id.ToString(), Some(connection.ConnectionEpoch));

    private static IO<StreamNoticeBatch> Read(ValkeyConnection connection, string channel, Option<StreamCursor> after, int limit) {
        return IO.lift(() => connection.ConnectionEpoch).Bind(Read);

        IO<StreamNoticeBatch> Read(long epoch) {
            string stream = Keyspace.StreamKey(channel);
            IO<Option<StreamInfo>> info = IO.liftVAsync(env => connection.Database.Streams.InfoAsync(stream, cancellationToken: env.Token))
                .Map(Some)
                .IfFail(error => error.Exception.Exists(static thrown => new FaultContext(thrown).ErrorKind is RedisErrorKind.UnknownError)
                    ? IO.liftVAsync(env => connection.Database.Keys.ExistsAsync(stream, cancellationToken: env.Token))
                        .Bind(exists => exists ? IO.fail<Option<StreamInfo>>(error) : IO.pure(Option<StreamInfo>.None))
                    : IO.fail<Option<StreamInfo>>(error))
                .MapFail(ValkeyConnection.Faulted);

            return info.Bind(found => found.Match(
                Some: ReadEntries,
                None: () => IO.pure(new StreamNoticeBatch([], after, after.Filter(static cursor => !IsOrigin(cursor.Id)).Map(static _ => StreamGapKind.Trimmed)))));

            IO<StreamNoticeBatch> ReadEntries(StreamInfo held) {
                Option<StreamGapKind> gap = DetectStreamGap(after, held, epoch);
                RedisValue position = after.Map(static cursor => (RedisValue)cursor.Id).IfNone((RedisValue)StreamCursor.Start.Id);
                return from found in IO.liftAsync(async env => {
                    using Streams.RespReadReply reply = await connection.Database.Streams.ReadAsync(
                        stream, position, count: limit, cancellationToken: env.Token).ConfigureAwait(false);
                    return reply.ToArray();
                }).MapFail(ValkeyConnection.Faulted)
                       from notices in IO.lift(toSeq(found).Traverse(entry => DecodeStreamNotice(channel, entry, epoch)).As())
                       let next = notices.Last.Map(static notice => notice.Cursor)
                           || (gap.IsSome && !held.LastGeneratedId.IsNullOrEmpty
                               ? Some(new StreamCursor(held.LastGeneratedId.ToString(), Some(epoch)))
                               : after)
                       select new StreamNoticeBatch(notices, next, gap);
            }
        }
    }

    private static bool IsOrigin(string id) => StreamCursor.Position(id).Exists(static position => position is (0UL, 0UL));

    private static Option<StreamGapKind> DetectStreamGap(Option<StreamCursor> after, StreamInfo info, long currentEpoch)
        => after.Bind(cursor => {
            bool passedFirst = info.EntriesAdded > info.Length
                && ((!info.RecordedFirstEntryId.IsNullOrEmpty && Before(info.RecordedFirstEntryId))
                    || (!info.FirstEntry.IsNull && Before(info.FirstEntry.Id)));
            bool trimmed = !IsOrigin(cursor.Id)
                && (passedFirst || (info.Length is 0 && !info.MaxDeletedEntryId.IsNullOrEmpty && Before(info.MaxDeletedEntryId)));
            return trimmed
                ? Some(StreamGapKind.Trimmed)
                : cursor.ConnectionEpoch.Filter(epoch => epoch != currentEpoch).Map(static _ => StreamGapKind.Disconnected);

            bool Before(RedisValue stop)
                => StreamCursor.Position(cursor.Id)
                    .Bind(left => StreamCursor.Position(stop.ToString()).Map(right => left.CompareTo(right) < 0))
                    .IfNone(() => string.CompareOrdinal(cursor.Id, stop.ToString()) < 0);
        });

    private static Fin<StreamNotice> DecodeStreamNotice(string channel, StreamEntry entry, long epoch)
        => !entry.IsNull && !entry.Id.IsNullOrEmpty && entry["key"] is { IsNull: false } key
            && entry["kind"].TryParse(out int kind) && Enum.IsDefined((ChangeKind)kind)
            && entry["at"].TryParse(out long ticks) && ticks >= Instant.MinValue.ToUnixTimeTicks() && ticks <= Instant.MaxValue.ToUnixTimeTicks()
            ? new StreamNotice(new StreamCursor(entry.Id.ToString(), Some(epoch)), key.ToString(), (ChangeKind)kind,
                entry["data"] is { IsNull: false } data ? Some(data.ToString()) : None, Instant.FromUnixTimeTicks(ticks))
            : Fault.Of(StorageReason.Corrupt, (Channel: channel, Entry: entry.Id.ToString()));
}
