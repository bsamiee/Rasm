using System.Text.Json;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using NodaTime;
using Rasm.Data.Records;

namespace Rasm.Data.Sqlite;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record EventRow(long Sequence, StreamKey Stream, long Version, string Type, ReadOnlyMemory<byte> Data, Instant At);

internal sealed record EventTagRow(string Kind, string Value, long Sequence);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SqliteEvents {
    internal static StoreSchema Owned(StoreSchema schema)
        => schema
            .Entity<EventRow>(
                static map => map.HasTableName("_events").HasPrimaryKey(static row => row.Sequence).HasIdentity(static row => row.Sequence),
                [
                    new SchemaSpec<EventRow>.Index("_events_stream", IndexKind.Unique, [ColumnRef.Of(static (EventRow row) => row.Stream), ColumnRef.Of(static (EventRow row) => row.Version)]),
                    new SchemaSpec<EventRow>.Index("_events_type", IndexKind.BTree, [ColumnRef.Of(static (EventRow row) => row.Type), ColumnRef.Of(static (EventRow row) => row.Sequence)]),
                ])
            .Entity<EventTagRow>(
                static map => map
                    .HasTableName("_event_tags")
                    .HasPrimaryKey(static row => row.Kind, 0)
                    .HasPrimaryKey(static row => row.Value, 1)
                    .HasPrimaryKey(static row => row.Sequence, 2),
                [SchemaSpec.ForeignKey("_event_tags_sequence", [(ColumnRef.Of(static (EventTagRow row) => row.Sequence), ColumnRef.Of(static (EventRow row) => row.Sequence))], DeleteAction.Cascade)]);

    internal static Fin<Func<DataConnection, Instant, IO<StreamReceipt>>> Append<TEvent>(JsonSerializerOptions options, StreamKey stream, Seq<TEvent> events, Option<Precondition> when,
        Seq<(string Kind, string Value)> tags) where TEvent : class
        => (
                Fault.Unless(!events.IsEmpty, DataReason.Invalid, (Stream: stream, Events: typeof(TEvent))),
                Fault.Unless(!when.Exists(static rule => rule is Precondition.Matching), DataReason.Unsupported, (Engine: typeof(SqliteInterpreter), When: when)),
                tags.Distinct().Traverse(tag => Fault.Unless(!tag.Kind.Contains('\u001F', StringComparison.Ordinal), DataReason.Invalid, (Stream: stream, Tag: tag)).Map(_ => tag)).As(),
                Codec<TEvent>(options).Bind(codec => events.Traverse(codec.Encode).As()))
            .Apply(Func<DataConnection, Instant, IO<StreamReceipt>> (_, _, kept, encoded) => (db, at) =>
                from held in IO
                    .liftAsync(env => db.GetTable<EventRow>().Where(row => row.Stream == stream).MaxAsync(static row => (long?)row.Version, env.Token))
                    .Map(static version => Optional(version))
                from admitted in IO.lift(Admitted(stream, when, held))
                let start = held.IfNone(0L)
                from written in IO.liftAsync(env => db.BulkCopyAsync(
                    new BulkCopyOptions { UseParameters = true },
                    encoded.Map((data, offset) => new EventRow(Sequence: 0L, stream, start + offset + 1L, Named<TEvent>(), data.Bytes, at)),
                    env.Token))
                from sequences in IO
                    .liftAsync(env => db.GetTable<EventRow>().Where(row => row.Stream == stream && row.Version > start).Select(static row => row.Sequence).ToArrayAsync(env.Token))
                    .Map(static found => toSeq(found))
                from tagged in IO.liftAsync(env => db.BulkCopyAsync(sequences.Bind(sequence => kept.Map(tag => new EventTagRow(tag.Kind, tag.Value, sequence))), env.Token))
                select new StreamReceipt(stream, start + sequences.Count, sequences.Max(0L)))
            .As();

    internal static Fin<Func<DataConnection, IO<Seq<RecordedEvent<TEvent>>>>> Read<TEvent>(JsonSerializerOptions options, Option<StreamKey> stream, Seq<(string Kind, string Value)> tags,
        long fromSequence, Option<int> limit) where TEvent : class
        => Codec<TEvent>(options).Map(Func<DataConnection, IO<Seq<RecordedEvent<TEvent>>>> (codec) => db => IO
            .liftAsync(env => limit
                .Fold(
                    tags
                        .Fold(
                            stream.Fold(
                                db.GetTable<EventRow>().Where(row => row.Sequence > fromSequence && row.Type == Named<TEvent>()),
                                static (rows, key) => rows.Where(row => row.Stream == key)),
                            (rows, tag) => rows.Where(row => db.GetTable<EventTagRow>().Any(held => held.Sequence == row.Sequence && held.Kind == tag.Kind && held.Value == tag.Value)))
                        .OrderBy(static row => row.Sequence),
                    static (IQueryable<EventRow> rows, int count) => rows.Take(count))
                .Select(row => new { Row = row, Tags = db.GetTable<EventTagRow>().Where(tag => tag.Sequence == row.Sequence).ToArray() })
                .ToArrayAsync(env.Token))
            .Bind(found => IO.lift(toSeq(found)
                .Traverse(held => codec
                    .Decode(new EncodedBytes(CodecKind.Json, held.Row.Data))
                    .Map(data => new RecordedEvent<TEvent>(held.Row.Stream, held.Row.Version, held.Row.Sequence, held.Row.At, data, toSeq(held.Tags).Map(static tag => (tag.Kind, tag.Value)))))
                .As())));

    private static Fin<Unit> Admitted(StreamKey stream, Option<Precondition> when, Option<long> held)
        => when
            .Traverse(rule => rule switch {
                Precondition.Absent => Fault.Unless(held.IsNone, DataReason.Taken, (Stream: stream, When: rule)),
                Precondition.Exists => Fault.Unless(held.IsSome, DataReason.NotFound, (Stream: stream, When: rule)),
                Precondition.AtVersion { Version: var version } => Fault.Unless(held.IfNone(0L) == version, DataReason.Conflict, (Stream: stream, When: rule, Held: held)),
                Precondition.Matching => Fault.Of(DataReason.Unsupported, (Stream: stream, When: rule)),
            })
            .As()
            .Map(static _ => unit);

    private static string Named<TEvent>() => typeof(TEvent).ToString();

    private static Fin<StoreCodec<TEvent>> Codec<TEvent>(JsonSerializerOptions options)
        => Try.lift(() => StoreCodec.Json<TEvent>(options)).Run().MapFail(static error => Fault.Of(DataReason.Invalid, typeof(TEvent), inner: error));
}
